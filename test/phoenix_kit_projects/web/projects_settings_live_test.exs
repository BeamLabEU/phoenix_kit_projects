defmodule PhoenixKitProjects.Web.ProjectsSettingsLiveTest do
  @moduledoc """
  Coverage for the global Projects settings page (`/admin/settings/projects`).

  Pins the three global-config mutations and their activity logging:
  set-default-status-entity, generate-default-list, and toggle-translations.
  `async: false` — `enable_entities!/0` flips a process-wide Settings/ETS cache.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.StatusFixtures

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.Extensions.Registry
  alias PhoenixKitProjects.GanttDisplay
  alias PhoenixKitProjects.Statuses

  @path "/en/admin/settings/projects"

  defmodule NotedFlags do
    @moduledoc false
    def phoenix_kit_project_extensions do
      [
        %{
          key: "noted",
          name: "Noted",
          feature_flags: [
            %{key: "noted_flag", label: "Noted", note: "What it also does.", site_default: true},
            %{key: "plain_flag", label: "Plain", site_default: true}
          ]
        }
      ]
    end
  end

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "settings-actor-#{System.unique_integer([:positive])}@example.com",
        "password" => "ActorPass123!"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    {:ok, conn: conn, actor_uuid: user.uuid}
  end

  describe "the tab a link opens (core's Settings overview writes ?tab=)" do
    test "?tab= opens that tab; an unknown or missing one opens the first", %{conn: conn} do
      {:ok, _view, html} = live(conn, @path <> "?tab=timeline")
      assert hidden_text(html) =~ "New project page"
      refute hidden_text(html) =~ "Timeline chart"

      for path <- [@path <> "?tab=bogus", @path] do
        {:ok, _view, html} = live(conn, path)
        refute hidden_text(html) =~ "New project page"
        assert hidden_text(html) =~ "Timeline chart"
      end
    end
  end

  test "a project feature's note stands under its switch, where it has one", %{conn: conn} do
    Application.put_env(:phoenix_kit_projects, :extension_providers, [NotedFlags])
    Registry.refresh()

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_projects, :extension_providers)
      Registry.refresh()
    end)

    {:ok, view, _html} = live(conn, @path <> "?tab=features")

    for key <- ~w(noted_flag plain_flag), do: assert(has_element?(view, "#site-flag-#{key}"))

    assert has_element?(
             view,
             "label:has(#site-flag-noted_flag) [data-flag-note='noted_flag']",
             "What it also does."
           )

    refute has_element?(view, "[data-flag-note='plain_flag']")
  end

  # The text of every section the page keeps hidden (the other tabs).
  defp hidden_text(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(".hidden")
    |> LazyHTML.text()
  end

  describe "with entities enabled" do
    setup do
      entity = seed_shared_status_entity!()
      {:ok, entity: entity}
    end

    test "renders the workflow-statuses card with the default-list picker", %{conn: conn} do
      {:ok, _view, html} = live(conn, @path)
      assert html =~ "Workflow statuses"
      assert html =~ "Default status list"
      # The Generate button carries phx-disable-with (async UX guard).
      assert html =~ ~r/phx-click="generate_default_status_list"[^>]*phx-disable-with/s
    end

    test "select_default_status_entity clears the default + logs", %{
      conn: conn,
      actor_uuid: actor_uuid
    } do
      {:ok, view, _html} = live(conn, @path)

      view
      |> element(~s(form[phx-change="select_default_status_entity"]))
      |> render_change(%{"entity_uuid" => ""})

      assert Statuses.global_default_status_entity_uuid() == nil

      assert_activity_logged("projects.default_status_entity_set",
        actor_uuid: actor_uuid
      )
    end

    test "select_default_status_entity sets a chosen entity + logs", %{
      conn: conn,
      entity: entity,
      actor_uuid: actor_uuid
    } do
      Statuses.set_default_status_entity(nil)
      {:ok, view, _html} = live(conn, @path)

      view
      |> element(~s(form[phx-change="select_default_status_entity"]))
      |> render_change(%{"entity_uuid" => entity.uuid})

      assert Statuses.global_default_status_entity_uuid() == entity.uuid

      assert_activity_logged("projects.default_status_entity_set",
        actor_uuid: actor_uuid
      )
    end

    test "select_default_status_entity refuses a list the page did not offer", %{
      conn: conn,
      entity: entity
    } do
      Statuses.set_default_status_entity(entity.uuid)
      {:ok, view, _html} = live(conn, @path)

      for bad <- ["zzz", Ecto.UUID.generate()] do
        html =
          view
          |> element(~s(form[phx-change="select_default_status_entity"]))
          |> render_change(%{"entity_uuid" => bad})

        assert html =~ "Pick one of the offered lists."
        assert Statuses.global_default_status_entity_uuid() == entity.uuid
      end
    end

    test "generate_default_status_list creates + selects an entity, logs provision", %{
      conn: conn,
      actor_uuid: actor_uuid
    } do
      {:ok, view, _html} = live(conn, @path)

      view |> element("button", "Generate default") |> render_click()

      new_uuid = Statuses.global_default_status_entity_uuid()
      assert new_uuid

      assert_activity_logged("projects.status_entity_provisioned",
        actor_uuid: actor_uuid,
        metadata_has: %{"scope" => "global_default"}
      )
    end

    test "toggle_status_translations flips the global flag + logs", %{
      conn: conn,
      actor_uuid: actor_uuid
    } do
      before = Statuses.global_use_status_translations?()
      {:ok, view, _html} = live(conn, @path)

      view
      |> element("input[phx-click=toggle_status_translations]")
      |> render_click()

      assert Statuses.global_use_status_translations?() == not before

      assert_activity_logged("projects.status_translations_toggled",
        actor_uuid: actor_uuid
      )
    end
  end

  # The settings panel carries the embed-state plumbing (`assign_embed_state`)
  # and logs every mutation by `Activity.actor_uuid/1`, so when a host renders
  # it off-router via `live_render` it must also reconstruct the acting user
  # from `session["current_user_uuid"]` — otherwise the audit row records a nil
  # actor (the embed bug PR #22 fixed for the other LVs but missed here).
  describe "embedded off-router (current_user_uuid contract)" do
    setup do
      entity = seed_shared_status_entity!()
      {:ok, entity: entity}
    end

    test "embedded mutation attributes the activity to current_user_uuid", %{
      conn: conn,
      entity: entity,
      actor_uuid: actor_uuid
    } do
      # `live_isolated` mounts without the router's `:phoenix_kit_ensure_admin`
      # on_mount, so the scope is absent unless the host bridges it. Pre-fix the
      # activity logged actor_uuid: nil; the `assign_embed_user/2` wiring
      # reconstructs the real viewer from the session uuid.
      Statuses.set_default_status_entity(nil)

      {:ok, view, _html} =
        live_isolated(conn, PhoenixKitProjects.Web.ProjectsSettingsLive,
          session: %{"current_user_uuid" => actor_uuid}
        )

      view
      |> element(~s(form[phx-change="select_default_status_entity"]))
      |> render_change(%{"entity_uuid" => entity.uuid})

      assert Statuses.global_default_status_entity_uuid() == entity.uuid

      assert_activity_logged("projects.default_status_entity_set", actor_uuid: actor_uuid)
    end
  end

  describe "with entities disabled" do
    setup do
      disable_entities!()
      :ok
    end

    test "renders the unavailable hint instead of the picker", %{conn: conn} do
      {:ok, _view, html} = live(conn, @path)
      assert html =~ "entities module is not enabled"
      refute html =~ ~r/name="entity_uuid"/
    end
  end

  # The Timeline-labels card is independent of the entities module — it's always
  # present, with a live demo chart driven by the same settings.
  describe "timeline chart settings" do
    test "renders the Timeline chart card + the live demo chart", %{conn: conn} do
      {:ok, _view, html} = live(conn, @path)
      assert html =~ "Timeline chart"
      assert html =~ ~s(name="label_position")
      assert html =~ ~s(name="row_height")
      assert html =~ ~s(id="gantt-settings-demo")
    end

    test "changing the label style persists the setting + logs it", %{
      conn: conn,
      actor_uuid: actor_uuid
    } do
      GanttDisplay.put("label_position", "fit")
      {:ok, view, _html} = live(conn, @path)

      view
      |> element("#gantt-labels-form")
      |> render_change(%{"_target" => ["label_position"], "label_position" => "watermark"})

      assert GanttDisplay.read().label_position == :watermark

      await_display_log_flush(view)

      assert_activity_logged("projects.gantt_display_changed",
        actor_uuid: actor_uuid,
        metadata_has: %{"field" => "label_position"}
      )
    end

    test "the new chart controls persist + log (row height select + smart-routing toggle)", %{
      conn: conn,
      actor_uuid: actor_uuid
    } do
      # ensure the dependency-arrows section (and its toggle) renders
      GanttDisplay.put_flag("show_connectors", true)
      {:ok, view, _html} = live(conn, @path)

      view
      |> element("#gantt-bars-form")
      |> render_change(%{"_target" => ["row_height"], "row_height" => "comfortable"})

      assert GanttDisplay.read().row_height == "3rem"

      await_display_log_flush(view)

      assert_activity_logged("projects.gantt_display_changed",
        actor_uuid: actor_uuid,
        metadata_has: %{"field" => "row_height"}
      )

      view
      |> element(~s(input[phx-value-field="avoid_collisions"]))
      |> render_click()

      refute GanttDisplay.read().avoid_collisions

      assert_activity_logged("projects.gantt_display_changed",
        actor_uuid: actor_uuid,
        metadata_has: %{"field" => "avoid_collisions"}
      )
    end

    test "reset to defaults restores settings + logs it", %{conn: conn, actor_uuid: actor_uuid} do
      GanttDisplay.put("label_position", "watermark")
      GanttDisplay.put("row_height", "comfortable")
      {:ok, view, _html} = live(conn, @path)

      view |> element(~s(button[phx-value-event="reset_gantt_display"])) |> render_click()
      render_click(view, "confirm_action_ok", %{})

      d = GanttDisplay.read()
      assert d.label_position == :fit
      assert d.row_height_choice == :normal

      assert_activity_logged("projects.gantt_display_reset", actor_uuid: actor_uuid)
    end
  end

  describe "calendar customizer" do
    alias PhoenixKitProjects.CalendarDisplay

    test "the live demo grid renders; marker + opacity persist (clamped/validated)", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, "/en/admin/settings/projects")

      # One real month-grid demo (the same component the calendars render),
      # with the late project bar's overdue tail and a late task chip.
      assert html =~ "calendar-settings-demo"
      assert has_element?(view, "#calendar-settings-demo .cal-month-grid")
      # Default marker: the late chip carries the overdue pattern — synced
      # with the Projects-mode look out of the box.
      assert has_element?(view, "#calendar-settings-demo .cal-event.pk-overdue")

      render_change(view, "set_calendar_anim", %{
        "_target" => ["late_marker"],
        "late_marker" => "ring"
      })

      assert CalendarDisplay.read().late_marker == "ring"
      assert has_element?(view, "#calendar-settings-demo .ring-error")
      # The ring governs EVERYTHING late: the late project bar wears it too
      # and its striped tail is gone.
      assert has_element?(view, "#calendar-settings-demo .cal-multiday-bar.ring-error")
      refute has_element?(view, "#calendar-settings-demo .pk-overdue")

      # Off: nothing late is visually marked at all.
      render_change(view, "set_calendar_anim", %{
        "_target" => ["late_marker"],
        "late_marker" => "none"
      })

      assert CalendarDisplay.read().late_marker == "none"
      refute has_element?(view, "#calendar-settings-demo .ring-error")
      refute has_element?(view, "#calendar-settings-demo .pk-overdue")

      render_change(view, "set_calendar_anim", %{
        "_target" => ["late_marker"],
        "late_marker" => "ring"
      })

      # An unknown marker value is ignored, not persisted.
      render_change(view, "set_calendar_anim", %{
        "_target" => ["late_marker"],
        "late_marker" => "sparkles"
      })

      assert CalendarDisplay.read().late_marker == "ring"

      # Opacity persists and clamps into its range.
      render_change(view, "set_calendar_anim", %{"_target" => ["opacity"], "opacity" => "0.3"})
      assert CalendarDisplay.read().opacity == 0.3

      render_change(view, "set_calendar_anim", %{"_target" => ["opacity"], "opacity" => "9"})
      assert CalendarDisplay.read().opacity == 1.0
    end

    test "grid flags + per-day caps persist and reach the demo grid", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/settings/projects")

      # Week numbers off by default; the flag toggle flips it + the demo shows.
      refute has_element?(view, "#calendar-settings-demo .cal-week-number")

      view
      |> element(~s(input[phx-click=toggle_calendar_flag][phx-value-field=show_week_numbers]))
      |> render_click()

      assert CalendarDisplay.read().show_week_numbers == true
      assert has_element?(view, "#calendar-settings-demo .cal-week-number")

      # Caps clamp into range.
      render_change(view, "set_calendar_anim", %{"_target" => ["max_events"], "max_events" => "9"})

      assert CalendarDisplay.read().max_events == 6

      render_change(view, "set_calendar_anim", %{
        "_target" => ["max_multiday"],
        "max_multiday" => "0"
      })

      assert CalendarDisplay.read().max_multiday == 1
    end

    test "the task list controls section persists and clamps its settings", %{conn: conn} do
      {:ok, view, html} = live(conn, "/en/admin/settings/projects")
      assert html =~ "Task list controls"
      assert has_element?(view, ~s(select[name="controls_mode"] option[value="auto"][selected]))

      render_change(view, "set_list_controls", %{
        "_target" => ["controls_mode"],
        "controls_mode" => "never"
      })

      assert PhoenixKitProjects.ListControls.read().mode == :never
      # The threshold only matters under auto.
      assert has_element?(view, ~s(input[name="controls_threshold"][disabled]))

      render_change(view, "set_list_controls", %{
        "_target" => ["controls_mode"],
        "controls_mode" => "auto"
      })

      render_change(view, "set_list_controls", %{
        "_target" => ["controls_threshold"],
        "controls_threshold" => "25"
      })

      assert PhoenixKitProjects.ListControls.read() == %{mode: :auto, threshold: 25}

      render_click(view, "reset_list_controls", %{})
      assert PhoenixKitProjects.ListControls.read() == %{mode: :auto, threshold: 10}
    end

    test "the late-marking controls cascade from the marker type", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/settings/projects")

      # Default (pattern): the whole pattern group renders.
      assert has_element?(view, ~s(select[name="late_marker"]))
      assert has_element?(view, ~s(select[name="pattern"]))
      assert has_element?(view, ~s(select[name="mode"]))
      assert has_element?(view, ~s(input[name="brightness_min"]))

      # Ring: nothing to tune — only the marker select remains.
      render_change(view, "set_calendar_anim", %{
        "_target" => ["late_marker"],
        "late_marker" => "ring"
      })

      assert has_element?(view, ~s(select[name="late_marker"]))
      refute has_element?(view, ~s(select[name="pattern"]))
      refute has_element?(view, ~s(select[name="mode"]))
      refute has_element?(view, ~s(input[name="brightness_min"]))
      refute has_element?(view, ~s(input[name="opacity"]))

      # Off: same — no pattern knobs.
      render_change(view, "set_calendar_anim", %{
        "_target" => ["late_marker"],
        "late_marker" => "none"
      })

      refute has_element?(view, ~s(select[name="pattern"]))

      # Back to pattern: the group returns.
      render_change(view, "set_calendar_anim", %{
        "_target" => ["late_marker"],
        "late_marker" => "pattern"
      })

      assert has_element?(view, ~s(select[name="pattern"]))
      assert has_element?(view, ~s(input[name="opacity"]))
    end

    test "the calendars honor core's site-wide week_start_day", %{conn: conn} do
      PhoenixKit.Settings.update_setting("week_start_day", "7")
      assert CalendarDisplay.read().week_start == 7

      # An out-of-range core value falls back to Monday.
      PhoenixKit.Settings.update_setting("week_start_day", "banana")
      assert CalendarDisplay.read().week_start == 1
      _ = conn
    end
  end

  describe "coalesced slider audit logs" do
    test "a slider burst settles into ONE row carrying the final value", %{
      conn: conn,
      actor_uuid: actor_uuid
    } do
      {:ok, view, _html} = live(conn, @path)

      for v <- ~w(0.2 0.3 0.5) do
        view
        |> element("#gantt-labels-form")
        |> render_change(%{"_target" => ["label_fit_ratio"], "label_fit_ratio" => v})
      end

      await_display_log_flush(view)

      # assert_activity_logged flunks on MORE than one matching row, so this
      # also pins that the three ticks didn't each write their own.
      assert_activity_logged("projects.gantt_display_changed",
        actor_uuid: actor_uuid,
        metadata_has: %{"field" => "label_fit_ratio", "value" => "0.5"}
      )
    end

    test "a reset supersedes queued change rows", %{conn: conn, actor_uuid: actor_uuid} do
      {:ok, view, _html} = live(conn, @path)

      view
      |> element("#gantt-labels-form")
      |> render_change(%{"_target" => ["label_fit_ratio"], "label_fit_ratio" => "0.9"})

      # Reset lands INSIDE the quiet window — the queued change row must not
      # flush after it (a pre-reset value after the reset reads backwards).
      view |> element(~s(button[phx-value-event="reset_gantt_display"])) |> render_click()
      render_click(view, "confirm_action_ok", %{})

      await_display_log_flush(view)

      assert_activity_logged("projects.gantt_display_reset", actor_uuid: actor_uuid)

      refute_activity_logged("projects.gantt_display_changed",
        metadata_has: %{"field" => "label_fit_ratio"}
      )
    end

    test "calendar animation sliders coalesce the same way", %{
      conn: conn,
      actor_uuid: actor_uuid
    } do
      {:ok, view, _html} = live(conn, @path)

      for v <- ~w(3 9 12) do
        view
        |> element("#calendar-anim-form")
        |> render_change(%{"_target" => ["speed"], "speed" => v})
      end

      await_display_log_flush(view)

      assert_activity_logged("projects.calendar_display_changed",
        actor_uuid: actor_uuid,
        metadata_has: %{"field" => "speed"}
      )
    end
  end

  # Outwait the (test-shortened, 30ms) coalescing window, then sync with the
  # LV so the flush handle_info has been processed before asserting.
  defp await_display_log_flush(view) do
    Process.sleep(80)
    render(view)
  end
end
