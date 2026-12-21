defmodule PhoenixKitProjects.Web.SystemChecksUiTest do
  @moduledoc """
  What a person sees and presses of the conditions the system answers: the
  badge, the box that cannot be pressed, who and when, the hint, the button
  that takes the system's tick back, the editor with and without the settings
  right, and the settings tab that switches the checks on and off.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{CheckCatalog, Checks, Projects, SystemChecks}
  alias PhoenixKitProjects.Schemas.AssignmentCheck
  alias PhoenixKitProjects.Test.FakeCheckProvider
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.AssignmentViewLive

  @settings_path "/en/admin/settings/projects"
  @plain ["projects", "projects.admin_all", "projects.manage_library"]

  setup %{conn: conn} do
    FakeCheckProvider.install(FakeCheckProvider.no("awaiting"))

    {:ok, user} =
      Auth.register_user(%{
        "email" => "sys-ui-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    %{conn: conn, user: user, project: project}
  end

  defp item(phase, mode, title \\ "Paid"),
    do: %{
      "phase" => phase,
      "title" => title,
      "mode" => mode,
      "check_key" => "host.paid",
      "params" => %{"percent" => 50}
    }

  defp task!(project, checks, title \\ "Measure") do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => "todo"},
        checks: checks,
        system_rights?: true
      )

    a
  end

  defp as(ctx, permissions) do
    put_test_scope(ctx.conn, fake_scope(user_uuid: ctx.user.uuid, permissions: permissions))
  end

  defp admin(ctx), do: put_test_scope(ctx.conn, fake_scope(user_uuid: ctx.user.uuid))

  defp checks(a), do: Checks.list(a.uuid)
  defp reload(check), do: Repo.get!(AssignmentCheck, check.uuid)

  defp show(conn, ctx), do: live(conn, "/en/admin/projects/#{ctx.project.uuid}")

  defp window(conn, ctx, a),
    do: live(conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}")

  defp edit(conn, ctx, a),
    do: live(conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}/edit")

  # The system ticked the condition at once (the page asks first, so the
  # answer is written before the list is read).
  defp system_ticks!(ctx) do
    FakeCheckProvider.set_fun(&FakeCheckProvider.yes/1)
    assert {:ok, %{ticks: [_ | _]}} = SystemChecks.refresh([ctx.project.uuid])
  end

  defp open_list(view, a) do
    render_click(view, "toggle_checks", %{"uuid" => a.uuid})
  end

  defp save(view), do: view |> form("#assignment-form", assignment: %{}) |> render_submit()

  defp shape(a),
    do: Enum.map(checks(a), &{&1.title, &1.mode, &1.check_key, &1.params})

  describe "the list on the project page" do
    test "a system condition has the badge, a box that cannot be pressed, and says why", ctx do
      a = task!(ctx.project, [item("start", "system")])
      [c] = checks(a)

      c |> Ecto.Changeset.change(system_hint: "awaiting") |> Repo.update!()

      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, a)
      id = "checks-#{a.uuid}"

      assert has_element?(view, "##{id}-system-#{c.uuid}")
      assert has_element?(view, "##{id}-tick-#{c.uuid}[aria-disabled=true][title]")
      refute has_element?(view, "##{id}-tick-#{c.uuid}[phx-click]")
      assert has_element?(view, "##{id}-hint-#{c.uuid}", "Awaiting payment")
      # A phone shows no `title`: the reason is a line of its own.
      assert has_element?(view, "##{id}-locked-#{c.uuid}", "The system ticks this")
    end

    test "a manual condition has none of that, and its box is pressed", ctx do
      a = task!(ctx.project, [%{"phase" => "start", "title" => "Keys"}])
      [c] = checks(a)

      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, a)
      id = "checks-#{a.uuid}"

      refute has_element?(view, "##{id}-system-#{c.uuid}")
      refute has_element?(view, "##{id}-hint-#{c.uuid}")
      refute has_element?(view, "##{id}-tick-#{c.uuid}[aria-disabled]")
      assert has_element?(view, "##{id}-tick-#{c.uuid}[phx-click=tick_check]")
    end

    test "a `system_or_manual` condition can be ticked by a person while it is open", ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      [c] = checks(a)

      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, a)

      assert has_element?(view, "#checks-#{a.uuid}-system-#{c.uuid}")
      assert has_element?(view, "#checks-#{a.uuid}-tick-#{c.uuid}[phx-click=tick_check]")
      refute has_element?(view, "#checks-#{a.uuid}-tick-#{c.uuid}[aria-disabled]")
    end

    test "the system's tick says «System, <time>» and cannot be taken back by a person", ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      system_ticks!(ctx)
      [c] = checks(a)

      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, a)

      assert has_element?(view, "#checks-#{a.uuid}-who-#{c.uuid}", "System,")
      assert has_element?(view, "#checks-#{a.uuid}-tick-#{c.uuid}[aria-disabled=true]")
      refute has_element?(view, "#checks-#{a.uuid}-hint-#{c.uuid}")
      assert has_element?(view, "#checks-#{a.uuid}-locked-#{c.uuid}")
    end

    test "a pressable box has no such line", ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      [c] = checks(a)
      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, a)
      refute has_element?(view, "#checks-#{a.uuid}-locked-#{c.uuid}")
    end
  end

  describe "taking the system's tick back (page and window)" do
    setup ctx do
      a = task!(ctx.project, [item("start", "system_or_manual")])
      system_ticks!(ctx)
      [c] = checks(a)
      %{a: a, c: c}
    end

    test "the button is there only when the check is off or no longer offered", ctx do
      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, ctx.a)
      refute has_element?(view, "#checks-#{ctx.a.uuid}-clear-#{ctx.c.uuid}")

      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, ctx.a)
      assert has_element?(view, "#checks-#{ctx.a.uuid}-clear-#{ctx.c.uuid}")
    end

    test "not for someone without the settings right", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      {:ok, view, _} = show(as(ctx, ["projects", "projects.admin_all"]), ctx)
      open_list(view, ctx.a)

      assert has_element?(view, "#checks-#{ctx.a.uuid}-system-#{ctx.c.uuid}")
      refute has_element?(view, "#checks-#{ctx.a.uuid}-clear-#{ctx.c.uuid}")
    end

    test "pressed on the page, it clears the tick", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      {:ok, view, _} = show(admin(ctx), ctx)
      open_list(view, ctx.a)

      view |> element("#checks-#{ctx.a.uuid}-clear-#{ctx.c.uuid}") |> render_click()

      assert %{checked_at: nil, checked_by_system: false} = reload(ctx.c)
      refute has_element?(view, "#checks-#{ctx.a.uuid}-clear-#{ctx.c.uuid}")
    end

    test "pressed in the task window, it clears the tick", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      {:ok, view, _} = window(admin(ctx), ctx, ctx.a)
      id = "task-view-check-lists-#{ctx.a.uuid}"

      assert has_element?(view, "##{id}-system-#{ctx.c.uuid}")
      view |> element("##{id}-clear-#{ctx.c.uuid}") |> render_click()

      assert %{checked_at: nil, checked_by_system: false} = reload(ctx.c)
    end

    test "in the window a refusal is shown in the window, not in a flash", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      {:ok, view, _} = window(admin(ctx), ctx, ctx.a)

      # The settings right is lost after the window was drawn.
      :sys.replace_state(view.pid, fn %{socket: socket} = state ->
        scope = fake_scope(user_uuid: ctx.user.uuid, permissions: @plain)
        %{state | socket: Phoenix.Component.assign(socket, :phoenix_kit_current_scope, scope)}
      end)

      render_click(view, "clear_system_tick", %{"check_uuid" => ctx.c.uuid})

      assert has_element?(view, "#view-check-error-#{ctx.a.uuid}", "Only someone who may change")
      assert reload(ctx.c).checked_by_system
    end

    test "a check that is still on is refused in the window and the tick stays", ctx do
      {:ok, view, _} = window(admin(ctx), ctx, ctx.a)
      render_click(view, "clear_system_tick", %{"check_uuid" => ctx.c.uuid})

      assert has_element?(view, "#view-check-error-#{ctx.a.uuid}")
      assert reload(ctx.c).checked_by_system
    end

    test "the embedded window without the right says it in the window", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)

      {:ok, owner} =
        Auth.register_user(%{
          "email" => "w-o-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, member} =
        Auth.register_user(%{
          "email" => "w-m-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      _ = owner
      {:ok, _} = PhoenixKitProjects.Members.add_member(ctx.project, member.uuid, role: "member")

      session = %{
        "project_id" => ctx.project.uuid,
        "id" => ctx.a.uuid,
        "current_user_uuid" => member.uuid,
        "mode" => "emit",
        "pubsub_topic" => "ui-#{System.unique_integer([:positive])}",
        "frame_ref" => 1,
        "step_intents" => "1"
      }

      {:ok, view, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
      render_click(view, "clear_system_tick", %{"check_uuid" => ctx.c.uuid})

      assert has_element?(view, "#view-check-error-#{ctx.a.uuid}")
      assert reload(ctx.c).checked_by_system
    end
  end

  describe "the editor with the settings right" do
    setup ctx do
      a =
        task!(ctx.project, [
          %{"phase" => "start", "title" => "Keys"},
          item("finish", "system")
        ])

      %{a: a}
    end

    test "a system row is text with the badge, its mode, check and params to change", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      [_keys, paid] = checks(ctx.a)
      dom = ctx.a.uuid

      assert has_element?(view, "#check-system-text-#{dom}-#{paid.uuid}", "Paid at least 50 %")
      assert has_element?(view, "#check-system-badge-#{dom}-#{paid.uuid}")
      refute has_element?(view, "#check-title-#{dom}-#{paid.uuid}")
      assert has_element?(view, "#check-mode-#{dom}-#{paid.uuid}")
      assert has_element?(view, "#check-pick-#{dom}-#{paid.uuid}")
      assert has_element?(view, "#check-remove-#{dom}-#{paid.uuid}")
    end

    test "«+ Add a system check» offers the checks that are switched on, only", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.kind", false)
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      dom = ctx.a.uuid

      assert has_element?(view, "#check-add-system-button-#{dom}-start")
      assert has_element?(view, "#check-add-system-pick-#{dom}-start option[value='host.paid']")
      refute has_element?(view, "#check-add-system-pick-#{dom}-start option[value='host.kind']")
    end

    test "adding one shows the title as assembled; a param changes it; Save writes it", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      dom = ctx.a.uuid

      view
      |> element("#check-add-system-form-#{dom}-start")
      |> render_submit(%{"check_key" => "host.paid"})

      assert has_element?(view, "#check-system-text-#{dom}-n1", "Paid at least 100 %")
      assert has_element?(view, "#check-param-#{dom}-n1-percent")

      view
      |> element("#check-param-form-#{dom}-n1-percent")
      |> render_change(%{"value" => "70"})

      assert has_element?(view, "#check-system-text-#{dom}-n1", "Paid at least 70 %")

      save(view)

      assert {"Paid at least 70 %", "system", "host.paid", %{"percent" => 70}} in shape(ctx.a)
    end

    test "the mode goes back to manual, and the text stays to be edited", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      [_keys, paid] = checks(ctx.a)
      dom = ctx.a.uuid
      slug = paid.uuid

      view
      |> element("#check-mode-form-#{dom}-#{slug}")
      |> render_change(%{"mode" => "manual"})

      assert has_element?(view, "#check-title-#{dom}-#{paid.uuid}")
      refute has_element?(view, "#check-system-text-#{dom}-#{paid.uuid}")
    end

    test "handed to the system and back, the typed text is the one that comes back", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      [keys, _paid] = checks(ctx.a)
      dom = ctx.a.uuid
      form = "#check-mode-form-#{dom}-#{keys.uuid}"

      view |> element(form) |> render_change(%{"mode" => "system"})
      refute has_element?(view, "#check-title-#{dom}-#{keys.uuid}")
      view |> element(form) |> render_change(%{"mode" => "manual"})

      assert view |> element("#check-title-#{dom}-#{keys.uuid}") |> render() =~ "Keys"
      refute has_element?(view, "#check-system-text-#{dom}-#{keys.uuid}")
    end

    test "the manual row's mode line and a system row's fields line are not one id", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      [keys, paid] = checks(ctx.a)
      dom = ctx.a.uuid

      assert has_element?(view, "#check-mode-line-#{dom}-#{keys.uuid}")
      refute has_element?(view, "#check-system-fields-#{dom}-#{keys.uuid}")
      assert has_element?(view, "#check-system-fields-#{dom}-#{paid.uuid}")
    end

    test "a manual condition can be handed to the system, and Save writes it", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      [keys, _paid] = checks(ctx.a)
      dom = ctx.a.uuid

      assert has_element?(view, "#check-mode-#{dom}-#{keys.uuid}")
      assert has_element?(view, "#check-title-#{dom}-#{keys.uuid}")

      view
      |> element("#check-mode-form-#{dom}-#{keys.uuid}")
      |> render_change(%{"mode" => "system_or_manual"})

      assert has_element?(view, "#check-system-badge-#{dom}-#{keys.uuid}")
      refute has_element?(view, "#check-title-#{dom}-#{keys.uuid}")

      save(view)

      # It takes the first check switched on (by name: «Kind»), at its starting params.
      assert {"Kind a with ", "system_or_manual", "host.kind", %{"kind" => "a", "note" => ""}} in shape(
               ctx.a
             )
    end

    test "with no check switched on there is nothing to hand a manual one to", ctx do
      for key <- ["host.paid", "host.kind"], do: {:ok, _} = CheckCatalog.set_enabled(key, false)
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      [keys, _paid] = checks(ctx.a)

      refute has_element?(view, "#check-mode-#{ctx.a.uuid}-#{keys.uuid}")
      refute has_element?(view, "#check-add-system-button-#{ctx.a.uuid}-start")
    end

    test "the check can be swapped and the title follows", ctx do
      {:ok, view, _} = edit(admin(ctx), ctx, ctx.a)
      [_keys, paid] = checks(ctx.a)
      dom = ctx.a.uuid
      slug = paid.uuid

      view
      |> element("#check-pick-form-#{dom}-#{slug}")
      |> render_change(%{"check_key" => "host.kind"})

      assert has_element?(view, "#check-system-text-#{dom}-#{paid.uuid}", "Kind a with")
      refute has_element?(view, "#check-system-text-#{dom}-#{paid.uuid}", "Paid at least")
    end
  end

  describe "the editor without the settings right" do
    setup ctx do
      a =
        task!(ctx.project, [
          %{"phase" => "start", "title" => "Keys"},
          item("finish", "system")
        ])

      [keys, paid] = checks(a)
      %{a: a, keys: keys, paid: paid}
    end

    test "the system row is read: badge and title, no fields, no move, no remove", ctx do
      {:ok, view, _} = edit(as(ctx, @plain), ctx, ctx.a)
      dom = ctx.a.uuid

      assert has_element?(
               view,
               "#check-system-text-#{dom}-#{ctx.paid.uuid}",
               "Paid at least 50 %"
             )

      assert has_element?(view, "#check-system-badge-#{dom}-#{ctx.paid.uuid}")
      refute has_element?(view, "#check-system-fields-#{dom}-#{ctx.paid.uuid}")
      refute has_element?(view, "#check-remove-#{dom}-#{ctx.paid.uuid}")
      refute has_element?(view, "#check-up-#{dom}-#{ctx.paid.uuid}")
      refute has_element?(view, "#check-other-#{dom}-#{ctx.paid.uuid}")
    end

    test "the manual row and «Add» stay; «+ Add a system check» is not offered", ctx do
      {:ok, view, _} = edit(as(ctx, @plain), ctx, ctx.a)
      dom = ctx.a.uuid

      refute has_element?(view, "#check-mode-#{dom}-#{ctx.keys.uuid}")

      assert has_element?(view, "#check-title-#{dom}-#{ctx.keys.uuid}")
      assert has_element?(view, "#check-remove-#{dom}-#{ctx.keys.uuid}")
      assert has_element?(view, "#check-add-button-#{dom}-start")
      refute has_element?(view, "#check-add-system-button-#{dom}-start")
      refute has_element?(view, "#check-add-system-form-#{dom}-start")
    end

    test "forged events are refused, said, and change nothing", ctx do
      {:ok, view, _} = edit(as(ctx, @plain), ctx, ctx.a)

      for {event, params} <- [
            {"check_add_system", %{"phase" => "start", "check_key" => "host.paid"}},
            {"check_param", %{"key" => ctx.paid.uuid, "param" => "percent", "value" => "1"}},
            {"check_remove", %{"key" => ctx.paid.uuid}},
            {"check_move", %{"key" => ctx.paid.uuid, "to" => "start"}}
          ] do
        assert render_click(view, event, params) =~ "Only someone who may change the module"
      end

      save(view)

      assert shape(ctx.a) == [
               {"Keys", "manual", nil, %{}},
               {"Paid at least 50 %", "system", "host.paid", %{"percent" => 50}}
             ]
    end
  end

  describe "the library task's editor" do
    test "a holder adds a system default; one without the right is refused", ctx do
      task = fixture_task(%{"title" => "Library #{System.unique_integer([:positive])}"})
      path = "/en/admin/projects/tasks/#{task.uuid}/edit"

      {:ok, view, _} = live(admin(ctx), path)

      assert has_element?(view, "#check-add-system-button-task-start")

      view
      |> element("#check-add-system-form-task-start")
      |> render_submit(%{"check_key" => "host.paid"})

      assert has_element?(view, "#check-system-text-task-n1", "Paid at least 100 %")

      {:ok, view, _} = live(as(ctx, @plain), path)
      refute has_element?(view, "#check-add-system-button-task-start")

      assert render_click(view, "check_add_system", %{
               "phase" => "start",
               "check_key" => "host.paid"
             }) =~
               "Only someone who may change the module"

      refute has_element?(view, "#check-system-text-task-n1")
    end
  end

  describe "the Checks tab of the settings" do
    setup ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.kind", false)
      %{conn: admin(ctx)}
    end

    test "each declared check has its name, description, provider and a switch", ctx do
      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")

      assert has_element?(view, "#system-check-row-host_paid", "Paid at least N %")
      assert has_element?(view, "#system-check-description-host_paid", "The share paid.")
      assert has_element?(view, "#system-check-provider-host_paid")
      assert has_element?(view, "#system-check-host_paid[checked]")
      refute has_element?(view, "#system-check-host_kind[checked]")
      refute has_element?(view, "#system-checks-empty")
      refute has_element?(view, "#system-checks-degraded")
    end

    test "switching on and off is written, and logged", ctx do
      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")

      view |> element("#system-check-host_kind") |> render_click()
      assert CheckCatalog.enabled?("host.kind")
      assert has_element?(view, "#system-check-host_kind[checked]")

      assert_activity_logged("projects.system_check_set",
        metadata_has: %{"check_key" => "host.kind", "enabled" => true}
      )

      view |> element("#system-check-host_kind") |> render_click()
      refute CheckCatalog.enabled?("host.kind")
      refute has_element?(view, "#system-check-host_kind[checked]")
    end

    test "the catalog is read when the tab is opened, not at every mount", ctx do
      {:ok, view, _} = live(ctx.conn, @settings_path)
      assert :sys.get_state(view.pid).socket.assigns.checks_view == nil
      refute has_element?(view, "#system-check-row-host_paid")

      render_click(view, "switch_settings_tab", %{"tab" => "checks"})
      assert has_element?(view, "#system-check-row-host_paid")
    end

    test "a toggle sent before the tab was ever opened still works on the live catalog", ctx do
      {:ok, view, _} = live(ctx.conn, @settings_path)
      render_click(view, "toggle_system_check", %{"key" => "host.kind", "enabled" => "true"})
      assert CheckCatalog.enabled?("host.kind")
    end

    test "a forged toggle without the right writes nothing", ctx do
      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")

      :sys.replace_state(view.pid, fn %{socket: socket} = state ->
        scope = fake_scope(permissions: ["projects"])
        %{state | socket: Phoenix.Component.assign(socket, :phoenix_kit_current_scope, scope)}
      end)

      html =
        render_click(view, "toggle_system_check", %{"key" => "host.kind", "enabled" => "true"})

      assert html =~ "permission to change the projects settings"
      refute CheckCatalog.enabled?("host.kind")
      refute_activity_logged("projects.system_check_set")
    end

    test "a key that is no check of the page is not written", ctx do
      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")

      for enabled <- ["true", "false"] do
        render_click(view, "toggle_system_check", %{"key" => "made.up", "enabled" => enabled})
      end

      refute CheckCatalog.enabled?("made.up")
      assert CheckCatalog.orphan_enabled_keys() == []
      refute_activity_logged("projects.system_check_set")
    end

    test "a degraded catalog says so, and a check that is on can still be switched off", ctx do
      FakeCheckProvider.set_degraded(true)
      CheckCatalog.refresh()

      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")

      assert has_element?(view, "#system-checks-degraded", "FakeCheckProvider")
      refute has_element?(view, "#system-checks-empty")
      assert has_element?(view, "#system-check-row-host_paid")
      assert CheckCatalog.enabled?("host.paid")
      view |> element("#system-check-host_paid") |> render_click()
      refute CheckCatalog.enabled?("host.paid")
    end

    test "degraded and nothing declared: no «declared nothing» line, an enabled key says unavailable",
         ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      FakeCheckProvider.set_degraded(true)
      CheckCatalog.refresh()

      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")
      assert has_element?(view, "#system-checks-degraded")
      refute has_element?(view, "#system-checks-empty")

      {:ok, _} =
        PhoenixKit.Settings.update_boolean_setting_with_module(
          "projects_check_enabled:gone.check",
          true,
          "projects"
        )

      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")
      assert has_element?(view, "#system-check-orphan-gone_check", "not available just now")
    end

    test "an enabled check nobody declares any more is listed, and switched off", ctx do
      {:ok, _} =
        PhoenixKit.Settings.update_boolean_setting_with_module(
          "projects_check_enabled:gone.check",
          true,
          "projects"
        )

      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")

      assert has_element?(view, "#system-check-row-gone_check", "Check “gone.check”")
      view |> element("#system-check-gone_check") |> render_click()
      refute CheckCatalog.enabled?("gone.check")
      refute has_element?(view, "#system-check-row-gone_check")
    end

    test "with no application declaring anything, it says so", ctx do
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      previous = Application.fetch_env(:phoenix_kit_projects, :extension_providers)
      Application.put_env(:phoenix_kit_projects, :extension_providers, [])
      CheckCatalog.refresh()

      on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:phoenix_kit_projects, :extension_providers, v)
          :error -> Application.delete_env(:phoenix_kit_projects, :extension_providers)
        end

        CheckCatalog.refresh()
      end)

      {:ok, view, _} = live(ctx.conn, @settings_path <> "?tab=checks")
      assert has_element?(view, "#system-checks-empty")
    end
  end

  describe "a provider whose `translate` fails" do
    import ExUnit.CaptureLog

    test "the settings tab and the editor show the declared texts and do not crash", ctx do
      a = task!(ctx.project, [item("finish", "system")])
      FakeCheckProvider.set_translate(:raise)

      log =
        capture_log(fn ->
          {:ok, view, _} = live(admin(ctx), @settings_path <> "?tab=checks")
          assert has_element?(view, "#system-check-row-host_paid", "Paid at least N %")
          assert has_element?(view, "#system-check-description-host_paid", "The share paid.")

          {:ok, view, _} = edit(admin(ctx), ctx, a)
          dom = a.uuid
          [paid] = checks(a)

          assert has_element?(
                   view,
                   "#check-system-text-#{dom}-#{paid.uuid}",
                   "Paid at least 50 %"
                 )

          assert has_element?(
                   view,
                   "#check-add-system-pick-#{dom}-start option[value='host.paid']",
                   "Paid at least N %"
                 )

          view
          |> element("#check-add-system-form-#{dom}-start")
          |> render_submit(%{"check_key" => "host.paid"})

          assert has_element?(view, "#check-system-text-#{dom}-n1", "Paid at least 100 %")
        end)

      assert log =~ "translate/1 failed"
    end
  end
end
