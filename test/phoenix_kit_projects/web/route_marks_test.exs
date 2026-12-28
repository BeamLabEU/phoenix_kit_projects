defmodule PhoenixKitProjects.Web.RouteMarksTest do
  @moduledoc "The mark in the header and the colour of the forecast, as the project page draws them."

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Projects, QueryCounter}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    {:ok, conn: put_test_scope(conn, fake_scope(user_uuid: user!("reader").uuid))}
  end

  defp project!(strict, started_at, steps \\ 1) do
    project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => "true"})
    {:ok, project} = Features.set_flags(project, %{"strict_order" => strict})
    {:ok, project} = Projects.start_project(project, started_at)

    {:ok, %{child_project: block}} =
      Projects.create_subproject(project.uuid, %{"name" => "Block", "counts_weekends" => "true"})

    for n <- 1..steps do
      task!(block, "step #{n}", [], %{
        "estimated_duration" => 2,
        "estimated_duration_unit" => "days"
      })
    end

    project
  end

  defp ago(hours),
    do: DateTime.utc_now() |> DateTime.add(round(-hours * 3600)) |> DateTime.truncate(:second)

  defp page(conn, project) do
    {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}")
    view
  end

  defp strip(project), do: "#project-summary-#{project.uuid}"

  test "a strict project just made has no mark and no red forecast", %{conn: conn} do
    project = project!(true, ago(1))
    view = page(conn, project)

    refute has_element?(view, "[data-schedule-mark]")
    assert has_element?(view, strip(project), "ETA:")
    refute has_element?(view, strip(project) <> " .text-error")
    refute has_element?(view, strip(project) <> " .text-success")
  end

  test "a late step marks it, and the forecast is red with it", %{conn: conn} do
    # Two steps of two days: the first was to end a day and a half ago, so that
    # day is over at any hour.
    project = project!(true, ago(3.5 * 24), 2)
    view = page(conn, project)

    assert has_element?(view, "[data-schedule-mark].badge-error", "behind")
    assert has_element?(view, strip(project) <> " .text-error")
  end

  test "the page of a block started with the project speaks by the project's plan", %{conn: conn} do
    # A first block of two steps of two days, then this one.
    project = project!(true, ago(3 * 24), 2)

    {:ok, %{child_project: block}} =
      Projects.create_subproject(project.uuid, %{"name" => "Later", "counts_weekends" => "true"})

    days = %{"estimated_duration" => 1, "estimated_duration_unit" => "days"}
    for title <- ["first", "second"], do: task!(block, title, [], days)
    {:ok, block} = Projects.start_project(block, ago(3 * 24))
    view = page(conn, block)

    refute has_element?(view, "[data-schedule-mark]")
    assert has_element?(view, strip(block), "2 days")
    refute has_element?(view, strip(block) <> " .text-error")

    # Begun earlier: the first step here was to end a day and a half ago.
    {:ok, _} = Projects.update_project(project, %{started_at: ago(6.5 * 24)})
    view = page(conn, block)
    assert has_element?(view, "[data-schedule-mark].badge-error", "behind")
    assert has_element?(view, strip(block) <> " .text-error")
  end

  test "without the strict order the page is as it was", %{conn: conn} do
    project = project!(false, ago(1))
    view = page(conn, project)

    assert has_element?(view, "[data-schedule-mark].badge-error", "1 hour behind")
    assert has_element?(view, strip(project) <> " .text-error")
  end

  test "an archived project has no mark and no red forecast", %{conn: conn} do
    project = project!(false, ago(24))
    {:ok, _} = Projects.archive_project(project)
    view = page(conn, project)

    refute has_element?(view, "[data-schedule-mark]")
    refute has_element?(view, strip(project) <> " .text-error")
  end

  test "opening the page reads no more for more steps", %{conn: conn} do
    for strict <- [true, false] do
      [few, many] =
        for steps <- [2, 12] do
          project = project!(strict, ago(1), steps)
          # The settings are cached where the app runs, not in this suite: every
          # link on the page reads them here.
          fn -> page(conn, project) end
          |> QueryCounter.statements()
          |> Enum.count(&(not String.contains?(&1, "phoenix_kit_settings")))
        end

      assert few == many
    end
  end
end
