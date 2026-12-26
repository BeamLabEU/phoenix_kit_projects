defmodule PhoenixKitProjects.Web.ReleaseFirstLiveTest do
  @moduledoc "The page's Start releases the first steps: no dialog, nobody told."

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.Projects

  test "Start releases the first step", %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    project = passing_flag!(fixture_project(%{"start_mode" => "immediate"}))
    step = task!(project, "First", [], %{"status" => "waiting"})

    conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
    {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}")

    render_submit(view, "confirm_start_project", %{"start_at" => "2026-12-01T10:00"})

    assert Projects.get_project(project.uuid).started_at
    assert Projects.get_assignment(step.uuid).status == "todo"
    refute has_element?(view, "[phx-submit='next_up_confirm']")
  end
end
