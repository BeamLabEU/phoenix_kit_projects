defmodule PhoenixKitProjects.Web.ReconnectWritesTest do
  @moduledoc """
  After a dropped connection LiveView sends every `phx-change` form again, with
  the values the browser still shows. A form whose change event writes at once
  then puts an old value over the one another person has saved meanwhile, with
  nobody pressing anything: such a form is left out (`phx-auto-recover="ignore"`).
  """

  # `async: false`: `seed_shared_status_entity!/0` flips a process-wide setting.
  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.StatusFixtures

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiKeys, Extensions, Members, Portal, Projects}

  setup %{conn: conn} do
    Extensions.Registry.refresh()
    seed_shared_status_entity!()
    {:ok, project} = Projects.start_project(fixture_project(%{"start_mode" => "immediate"}))

    {:ok, user} =
      Auth.register_user(%{
        email: "reconnect-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid)), project: project, user: user}
  end

  defp assert_not_sent_again(view, form, event) do
    assert has_element?(view, "form##{form}[phx-change=#{event}]"), "no form ##{form} on the page"

    assert has_element?(view, "form##{form}[phx-auto-recover=ignore]"),
           "##{form} is sent again after a reconnect"
  end

  test "the project page: the status picker and a step's progress", %{conn: conn, project: p} do
    {:ok, a} =
      Projects.create_assignment(%{
        "project_uuid" => p.uuid,
        "task_uuid" => fixture_task().uuid,
        "status" => "in_progress",
        "track_progress" => true,
        "progress_pct" => 20
      })

    {:ok, view, _html} = live(conn, "/en/admin/projects/#{p.uuid}")
    assert_not_sent_again(view, "project-status-#{p.uuid}", "change_workflow_status")

    slider = "form[phx-change=update_progress]:has(input[name=uuid][value='#{a.uuid}'])"
    assert has_element?(view, slider)
    assert has_element?(view, slider <> "[phx-auto-recover=ignore]")
  end

  test "the members page: a member's role", %{conn: conn, project: p, user: user} do
    {:ok, _} = Members.add_member(p, user.uuid, role: "manager")
    {:ok, view, _html} = live(conn, "/en/admin/projects/#{p.uuid}/members")
    assert_not_sent_again(view, "member-role-#{user.uuid}", "change_role")
  end

  test "the modules page: who can take part in the portal", %{conn: conn, project: p} do
    {:ok, _} = Extensions.enable(p, "portal")
    :ok = Portal.ensure_portal(p.uuid)
    {:ok, view, _html} = live(conn, "/en/admin/projects/#{p.uuid}/modules")
    assert_not_sent_again(view, "portal-participation-form-#{p.uuid}", "set_portal_participation")
  end

  test "the API keys page: a key's access, its details and its role", %{conn: conn, project: p} do
    {:ok, key, _} = ApiKeys.create(p, %{"name" => "Shared"})
    {:ok, view, _html} = live(conn, "/en/admin/projects/api-keys")
    render_click(view, "toggle_grid", %{"key" => key.uuid, "project" => p.uuid})

    assert_not_sent_again(view, "preset-#{key.uuid}-#{p.uuid}", "set_preset")
    assert_not_sent_again(view, "role-#{key.uuid}-#{p.uuid}", "set_role")
    assert_not_sent_again(view, "grid-form-#{key.uuid}-#{p.uuid}", "set_grid")
  end

  test "the module's settings: every form there", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/settings/projects")

    for {form, event} <- [
          {"default-status-entity-form", "select_default_status_entity"},
          {"list-controls-form", "set_list_controls"},
          {"gantt-labels-form", "set_gantt_label"},
          {"gantt-bars-form", "set_gantt_label"},
          {"gantt-deps-form", "set_gantt_label"},
          {"calendar-anim-form", "set_calendar_anim"}
        ] do
      assert_not_sent_again(view, form, event)
    end
  end
end
