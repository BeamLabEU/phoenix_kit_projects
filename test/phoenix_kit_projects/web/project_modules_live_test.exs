defmodule PhoenixKitProjects.Web.ProjectModulesLiveTest do
  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKitProjects.Extensions
  alias PhoenixKitProjects.Extensions.Registry
  alias PhoenixKitProjects.Features

  setup %{conn: conn} do
    Registry.refresh()
    scope = fake_scope()
    conn = put_test_scope(conn, scope)
    project = fixture_project()
    {:ok, conn: conn, project: project, scope: scope}
  end

  test "renders the panel: built-in tasks toggle, flags, presets", %{conn: conn, project: project} do
    {:ok, _view, html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

    assert html =~ "Modules &amp; features"
    assert html =~ "Tasks"
    assert html =~ "Workflow statuses"
    assert html =~ "Simple task list"
  end

  test "toggle_ext flips the tasks extension off and back", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

    assert Extensions.enabled?(project, "tasks")

    view |> element("input[phx-value-key='tasks'][phx-click='toggle_ext']") |> render_click()
    refute Extensions.enabled?(project, "tasks")

    view |> element("input[phx-value-key='tasks'][phx-click='toggle_ext']") |> render_click()
    assert Extensions.enabled?(project, "tasks")
  end

  test "a switch that also changes the rows says so under its name", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

    for key <- ~w(strict_order quick_done),
        do: assert(has_element?(view, "[data-flag-note='#{key}']", "next step as a button"))

    refute has_element?(view, "[data-flag-note='conditions']")
  end

  test "toggle_flag writes an explicit value", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

    assert Features.on?(project, "assignees")
    view |> element("input[phx-value-key='assignees'][phx-click='toggle_flag']") |> render_click()
    refute Features.on?(project.uuid, "assignees")
  end

  # Who switches it on opens the whole project to everybody on a task in it.
  test "a flag says under its label what the label cannot", %{conn: conn, project: project} do
    {:ok, modules, _html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")
    {:ok, form, _html} = live(conn, "/en/admin/projects/new")

    for view <- [modules, form] do
      note = "[data-flag-note=assignee_access]"
      assert has_element?(view, note, "all tasks, comments, files, hours and history")
      assert has_element?(view, note, "Access stays after the task is done.")
      refute has_element?(view, "[data-flag-note=assignees]")
    end
  end

  test "dependency matrix disables dependents and explains", %{conn: conn, project: project} do
    {:ok, _} = Features.set_flags(project, %{"scheduling" => false})

    {:ok, _view, html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

    # view_timeline's toggle is disabled with the explanation visible.
    assert html =~ "Requires:"

    assert [_ | _] =
             Regex.scan(
               ~r/<input[^>]*phx-value-key="view_timeline"[^>]*disabled[^>]*>|<input[^>]*disabled[^>]*phx-value-key="view_timeline"[^>]*>/,
               html
             )
  end

  test "apply_preset simple flips the feature set", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

    view
    |> element("button[phx-value-key='simple'][phx-value-event='apply_preset']")
    |> render_click()

    # It asks first, in the shared confirm: the question is the title.
    assert render(view) =~ "Apply the “Simple task list” preset?"
    render_click(view, "confirm_action_ok", %{})

    refute Features.on?(project.uuid, "assignees")
    refute Features.on?(project.uuid, "view_calendar")
  end

  describe "API access" do
    alias PhoenixKitProjects.ApiKeys

    test "a read-only list of the keys reaching the project, managed elsewhere", %{
      conn: conn,
      project: project
    } do
      {:ok, _view, html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")
      assert html =~ "No key reaches this project yet"
      assert html =~ "/api/projects/v1/llms.txt"
      assert html =~ "/api/projects/v1/openapi.json"
      assert html =~ "Manage API keys"
      assert html =~ "/admin/projects/api-keys?project=#{project.uuid}"

      {:ok, key, _} = ApiKeys.create(project, %{"name" => "ACME agent"})
      {:ok, gone, _} = ApiKeys.create(project, %{"name" => "Old one"})
      {:ok, _} = ApiKeys.revoke(gone, [])

      {:ok, _view, html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")
      assert html =~ ~s(id="project-api-keys-#{project.uuid}")
      assert html =~ "ACME agent"
      assert html =~ "ID pkp_#{key.key_id}"
      assert html =~ "Shared agent"
      assert html =~ "set on this project"
      assert html =~ "Never used"
      # revoked keys do not reach anything
      refute html =~ "Old one"
      # nothing to mint, rotate or revoke on this page
      refute html =~ "create_api_key"
      refute html =~ "rotate_api_key"
      refute html =~ "revoke_api_key"
      refute html =~ "project-api-key-add-"
    end
  end

  test "a scope without the projects permission is bounced", %{project: project} do
    conn =
      Phoenix.ConnTest.build_conn()
      |> put_test_scope(fake_scope(permissions: []))

    {:error, {:live_redirect, %{to: to}}} =
      live(conn, "/en/admin/projects/#{project.uuid}/modules")

    assert to =~ "/admin/projects"
  end

  test "unknown project bounces with a flash", %{conn: conn} do
    {:error, {:live_redirect, %{to: to}}} =
      live(conn, "/en/admin/projects/#{Ecto.UUID.generate()}/modules")

    assert to =~ "/admin/projects"
  end

  defmodule SelectProvider do
    def phoenix_kit_project_extensions do
      [
        %{
          key: "select_ext",
          name: "Select Ext",
          default_enabled: false,
          config_schema: [
            %{key: "picked", type: :select, label: "Pick one", options: {__MODULE__, :options}},
            %{key: "plain", type: :string, label: "Plain"}
          ]
        }
      ]
    end

    def options do
      [%{value: "uuid-a", label: "Board A"}, %{value: "uuid-b", label: "Board B"}]
    end
  end

  describe ":select config fields" do
    setup %{project: project} do
      Application.put_env(:phoenix_kit_projects, :extension_providers, [SelectProvider])
      Registry.refresh()

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_projects, :extension_providers)
        Registry.refresh()
      end)

      {:ok, _} = Extensions.enable(project, "select_ext")
      :ok
    end

    test "renders a <select> with the provider's lazy options (and text for the rest)",
         %{conn: conn, project: project} do
      {:ok, _view, html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

      assert html =~ ~s(<select)
      assert html =~ "Board A"
      assert html =~ "Board B"
      # The sibling non-select field still renders a text input.
      assert html =~ ~s(name="config[plain]")
    end

    test "save_config round-trips the picked value", %{conn: conn, project: project} do
      {:ok, view, _html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

      view
      |> form("#ext-config-select_ext", %{"config" => %{"picked" => "uuid-b"}})
      |> render_submit()

      assert {_ext, %{config: %{"picked" => "uuid-b"}}} =
               project.uuid
               |> Extensions.enabled_for_project()
               |> Enum.find(fn {ext, _row} -> ext.key == "select_ext" end)
    end

    test "a stored value the provider no longer offers stays visible",
         %{conn: conn, project: project} do
      {:ok, _} = Extensions.update_config(project, "select_ext", %{"picked" => "uuid-gone"})

      {:ok, _view, html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

      assert html =~ "uuid-gone"
      assert html =~ "Current value (unavailable)"
    end
  end

  describe "questions asked first (item 10)" do
    test "deleting a label asks the one question, then deletes", %{conn: conn, project: project} do
      {:ok, _} = Features.set_flags(project, %{"labels" => true})
      {:ok, label} = PhoenixKitProjects.Labels.create(project, %{name: "Urgent"})
      {:ok, view, _html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

      html =
        view
        |> element("[phx-value-event='delete_label'][phx-value-uuid='#{label.uuid}']")
        |> render_click()

      assert html =~ "Delete label “Urgent”?"
      refute html =~ "Remove the"
      render_click(view, "confirm_action_ok", %{})
      assert PhoenixKitProjects.Labels.list_for_project(project.uuid) == []
    end

    test "making the portal board public asks first; Cancel leaves it as it was",
         %{conn: conn, project: project} do
      {:ok, _} = Extensions.enable(project, "portal")
      :ok = PhoenixKitProjects.Portal.ensure_portal(project.uuid)
      {:ok, view, _html} = live(conn, "/en/admin/projects/#{project.uuid}/modules")

      html =
        view
        |> element("input[phx-value-event='set_portal_access_mode'][phx-value-mode='public']")
        |> render_click()

      assert html =~ "Make this board public?"
      render_click(view, "confirm_action_cancel", %{})
      assert PhoenixKitProjects.Portal.get_portal(project.uuid).access_mode != "public"
      # The radio the browser ticked is drawn afresh.
      assert has_element?(view, "#portal-access-public-1")
    end
  end
end
