defmodule PhoenixKitProjects.Web.CalendarControlsTest do
  @moduledoc """
  What the project's calendar offers follows the project page around it: a
  task opened from the Calendar tab keeps its step controls, as one opened
  from the list does, and an archived project's empty calendar offers no new
  task, as its Timeline offers none.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Projects}

  alias PhoenixKitProjects.Web.{
    AssignmentViewLive,
    PopupHostLive,
    ProjectCalendarLive,
    ProjectGanttLive,
    ProjectShowLive
  }

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    admin = user!("admin")

    {:ok, project} =
      %{"start_mode" => "immediate"}
      |> fixture_project()
      |> Features.set_flags(%{"view_timeline" => true, "view_calendar" => true})

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid)), admin: admin, project: project}
  end

  test "a task opened from the Calendar tab has its step controls", ctx do
    row = task!(ctx.project, "first", [], %{"status" => "todo"})
    {:ok, _} = Projects.start_project(ctx.project)

    {:ok, host, _} =
      live_isolated(ctx.conn, PopupHostLive,
        session: %{
          "pubsub_topic" => "host:calendar:#{System.unique_integer([:positive])}",
          "current_user_uuid" => ctx.admin.uuid,
          "root_view" => %{
            "lv" => to_string(ProjectShowLive),
            "session" => %{"id" => ctx.project.uuid}
          }
        }
      )

    [page] = live_children(host)
    render_click(page, "switch_tab", %{"tab" => "calendar"})
    [calendar] = live_children(page)
    render_click(calendar, "day_popup_item_click", %{"uuid" => row.uuid})
    render(host)

    window = Enum.find(live_children(host), &(&1.module == AssignmentViewLive))
    assert has_element?(window, ~s([phx-click*="step"]))
  end

  for view <- [ProjectCalendarLive, ProjectGanttLive] do
    test "#{inspect(view)}: an empty one offers a new task until the project is archived", ctx do
      assert has_element?(empty(ctx, unquote(view)), ~s(a[href*="assignments/new"]))

      {:ok, _} = Projects.archive_project(ctx.project)

      refute has_element?(empty(ctx, unquote(view)), ~s(a[href*="assignments/new"]))
    end
  end

  defp empty(ctx, view) do
    {:ok, lv, _} =
      live_isolated(ctx.conn, view,
        session: %{"id" => ctx.project.uuid, "current_user_uuid" => ctx.admin.uuid}
      )

    lv
  end
end
