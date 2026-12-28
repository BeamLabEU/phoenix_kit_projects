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

  # What was typed goes back into a window's form against the version it was
  # typed over; without one an old value came back over somebody's newer save.
  describe "a form that edits a record carries the record's version" do
    defp version(conn, path, form) do
      {:ok, view, html} = live(conn, path)
      assert has_element?(view, "form##{form}[data-pkp-version]"), "##{form} has no version"
      assert has_element?(view, "form##{form} [data-pkp-kept-note][hidden][phx-update=ignore]")
      assert has_element?(view, "form##{form} [data-pkp-kept-note] button[data-pkp-apply-kept]")
      assert has_element?(view, "form##{form} [data-pkp-kept-note] [data-pkp-kept-words]")

      assert has_element?(
               view,
               "form##{form} [data-pkp-not-saved][hidden]",
               "Nothing has been saved"
             )

      [version] = Regex.run(~r/data-pkp-version="([^"]+)"/, html, capture: :all_but_first)
      version
    end

    test "a template", %{conn: conn} do
      template = fixture_project(%{"is_template" => "true"})
      path = "/en/admin/projects/templates/#{template.uuid}/edit"
      before = version(conn, path, "template-form")
      assert version(conn, path, "template-form") == before

      {:ok, _} = Projects.update_project(template, %{"name" => "By another"})
      refute version(conn, path, "template-form") == before
    end

    test "a library task", %{conn: conn} do
      task = fixture_task()
      path = "/en/admin/projects/tasks/#{task.uuid}/edit"
      before = version(conn, path, "task-form")
      assert version(conn, path, "task-form") == before

      {:ok, _} = Projects.update_task(task, %{"title" => "By another"})
      refute version(conn, path, "task-form") == before
    end

    test "a sub-project in its short form (a template's)", %{conn: conn} do
      parent = fixture_project(%{"is_template" => "true"})
      {:ok, %{child_project: child}} = Projects.create_subproject(parent.uuid, %{"name" => "In"})
      link = Projects.subproject_link(child.uuid)
      path = "/en/admin/projects/#{parent.uuid}/assignments/#{link.uuid}/edit"
      before = version(conn, path, "subproject-form")
      assert version(conn, path, "subproject-form") == before

      {:ok, _} = Projects.update_project(child, %{"name" => "By another"})
      refute version(conn, path, "subproject-form") == before
    end

    # The page after the reconnect, saved as it stands by someone who had not
    # touched it.
    test "saved after the return, an untouched form writes no old value", %{conn: conn} do
      template = fixture_project(%{"is_template" => "true"})
      task = fixture_task()
      {:ok, _} = Projects.update_project(template, %{"name" => "By another"})
      {:ok, _} = Projects.update_task(task, %{"title" => "By another"})

      for {path, form} <- [
            {"templates/#{template.uuid}/edit", "template-form"},
            {"tasks/#{task.uuid}/edit", "task-form"}
          ] do
        {:ok, view, _html} = live(conn, "/en/admin/projects/#{path}")
        view |> form("##{form}") |> render_submit()
      end

      assert Projects.get_project(template.uuid).name == "By another"
      assert Projects.get_task(task.uuid).title == "By another"
    end

    test "a new one has none: nothing to write over", %{conn: conn, project: p} do
      for {path, form} <- [
            {"templates/new", "template-form"},
            {"tasks/new", "task-form"},
            {"#{p.uuid}/assignments/new?kind=subproject", "subproject-form"}
          ] do
        {:ok, view, _html} = live(conn, "/en/admin/projects/#{path}")
        assert has_element?(view, "form##{form}")
        refute has_element?(view, "form##{form}[data-pkp-version]")
      end
    end
  end
end
