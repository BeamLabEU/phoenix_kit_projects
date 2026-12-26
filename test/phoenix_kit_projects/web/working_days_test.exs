defmodule PhoenixKitProjects.Web.WorkingDaysTest do
  @moduledoc """
  An amount of work in a project that does not count weekends reads in
  working days, everywhere it is shown: 8 hours are a day there, not 24.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{L10n, Projects}
  alias PhoenixKitProjects.Schemas.Project
  alias PhoenixKitProjects.Web.Widgets.{ProjectScheduleWidget, ProjectStatusWidget}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    {:ok, conn: put_test_scope(conn, fake_scope(user_uuid: user!("reader").uuid))}
  end

  defp started!(attrs \\ %{}) do
    {:ok, project} =
      %{"start_mode" => "immediate", "counts_weekends" => "false"}
      |> Map.merge(attrs)
      |> fixture_project()
      |> Projects.start_project()

    project
  end

  defp days!(project, title, n, attrs \\ %{}) do
    task!(
      project,
      title,
      [],
      Map.merge(%{"estimated_duration" => n, "estimated_duration_unit" => "days"}, attrs)
    )
  end

  defp page(conn, project) do
    {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}")
    view
  end

  defp strip(project), do: "#project-summary-#{project.uuid}"

  test "the remaining work is in working days, and laid out from now it ends on the forecast date",
       %{conn: conn} do
    project = started!()
    days!(project, "Drawings", 40)
    days!(project, "Assembly", 5)

    view = page(conn, project)
    assert has_element?(view, strip(project), "45 working days")

    forecast = Project.eta_from(project, DateTime.utc_now(), 45 * 8)
    day = forecast |> L10n.format_datetime() |> String.split(",") |> hd()
    assert has_element?(view, strip(project), day)
  end

  test "under a day it stays in hours", %{conn: conn} do
    project = started!()
    task!(project, "Call", [], %{"estimated_duration" => 6, "estimated_duration_unit" => "hours"})

    assert conn |> page(project) |> has_element?(strip(project), "6 hours")
  end

  test "a project that counts weekends reads as before", %{conn: conn} do
    project = started!(%{"counts_weekends" => "true"})
    days!(project, "Drying", 14)

    assert conn |> page(project) |> has_element?(strip(project), "2 weeks")
  end

  test "a block says its own working days", %{conn: conn} do
    project = started!()
    {block, _} = subproject!(project, "Contract")
    days!(block, "Offer", 3)
    days!(block, "Signature", 8)

    view = page(conn, project)
    assert has_element?(view, "[data-block-work]", "11 working days")
    assert has_element?(view, strip(project), "11 working days")
  end

  test "a step that counts its weekends adds its own days to the total", %{conn: conn} do
    project = started!()
    days!(project, "Assembly", 3)
    days!(project, "Drying", 2, %{"counts_weekends" => "true"})

    view = page(conn, project)
    assert has_element?(view, strip(project), "5 working days")

    # The forecast is laid out from the same five days.
    day =
      project
      |> Project.eta_from(DateTime.utc_now(), 5 * 8)
      |> L10n.format_datetime()
      |> String.split(",")
      |> hd()

    assert has_element?(view, strip(project), day)
  end

  test "a block that counts weekends is added to the project in its own days", %{conn: conn} do
    project = started!()
    days!(project, "Assembly", 3)

    {:ok, %{child_project: block}} =
      Projects.create_subproject(project.uuid, %{
        "name" => "Drying room",
        "counts_weekends" => "true"
      })

    days!(block, "Drying", 2)

    view = page(conn, project)
    assert has_element?(view, strip(project), "5 working days")
    assert has_element?(view, "[data-block-work]", "2 days")
  end

  test "a summary carries the days beside the hours" do
    project = started!()
    days!(project, "Assembly", 3)
    days!(project, "Drying", 2, %{"counts_weekends" => "true"})

    assert %{total_hours: 72.0, total_days: 5.0} =
             project |> Projects.project_summary() |> Map.update!(:total_hours, &(&1 * 1.0))
  end

  test "the two project widgets say the same estimate; with weekends counted, hours as before" do
    PhoenixKit.Settings.update_setting("projects_enabled", "true")
    scope = fake_scope(user_uuid: user!("widget").uuid)
    weekdays = started!()
    days!(weekdays, "Assembly", 11)
    all_days = started!(%{"counts_weekends" => "true"})
    days!(all_days, "Drying", 2)

    for widget <- [ProjectScheduleWidget, ProjectStatusWidget],
        {project, text} <- [{weekdays, "11 working days"}, {all_days, "48h"}] do
      html =
        render_component(widget,
          id: "w-#{project.uuid}",
          settings: %{"project" => project.uuid},
          view: "detailed",
          scope: scope
        )

      assert html =~ text
    end
  end
end
