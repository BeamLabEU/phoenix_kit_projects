defmodule PhoenixKitProjects.Web.ProjectsSettingsLive do
  @moduledoc """
  Projects module settings (global, under the core Settings area).

  Two workflow-status defaults:

    * **Default status list** — the entity a project's "Shared default"
      resolves to (`projects_default_status_entity_uuid`). Nothing is
      auto-created; the admin picks it here (or generates a starter list).
    * **Show translated status titles** — the global default for displaying
      status titles in the viewer's locale (each project can override on its
      form; translations are always captured regardless).
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext
  use PhoenixKitProjects.Web.Components

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.Authz
  alias PhoenixKitProjects.CalendarDisplay
  alias PhoenixKitProjects.CheckCatalog
  alias PhoenixKitProjects.GanttDisplay
  alias PhoenixKitProjects.ListControls
  alias PhoenixKitProjects.Statuses
  alias PhoenixKitProjects.Web.Components.{CheckList, ConfirmAction}
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers

  require Logger

  @default_wrapper_class "flex flex-col w-full px-4 py-6 gap-4"

  @impl true
  # Quiet window before a queued slider-change audit row flushes. A range
  # drag emits a debounced phx-change per step; auditing each step is noise —
  # ONE row with the settled value is the record of intent (AI-panel
  # consensus, 2026-07-17). Compile-time so the test config can shrink it.
  @display_log_flush_ms Application.compile_env(
                          :phoenix_kit_projects,
                          :display_log_flush_ms,
                          1_000
                        )

  def mount(params, session, socket) do
    WebHelpers.maybe_put_locale(session)
    wrapper_class = Map.get(session, "wrapper_class", @default_wrapper_class)
    available? = Statuses.available?()

    {:ok,
     socket
     |> assign(
       # Trail: Admin Panel / Settings / Projects — matches the sidebar
       # label (settings_tabs/0's :admin_settings_projects).
       page_title: gettext("Projects"),
       page_subtitle: gettext("Defaults for the projects module."),
       page_section: gettext("Settings"),
       page_section_path: Routes.path("/admin/settings"),
       active_tab: initial_tab(params),
       wrapper_class: wrapper_class,
       statuses_available: available?,
       status_entities: if(available?, do: Statuses.list_status_source_entities(), else: []),
       default_status_entity_uuid: Statuses.global_default_status_entity_uuid(),
       use_status_translations: Statuses.global_use_status_translations?(),
       creation_blocks: PhoenixKitProjects.Features.creation_blocks(),
       creation_top_blocks: PhoenixKitProjects.Features.creation_top_blocks(),
       site_flags: PhoenixKitProjects.Features.site_flags(),
       site_flag_values: PhoenixKitProjects.Features.site_default_values(),
       gantt_display: GanttDisplay.read(),
       calendar_anim: CalendarDisplay.read(),
       list_controls: ListControls.read(),
       checks_view: if(initial_tab(params) == "checks", do: checks_view()),
       # Anchor for the calendar demo grid (real current month, unlike the
       # gantt demo's fixed range — the month grid reads best around today).
       demo_calendar_today: Date.utc_today(),
       # Coalesced audit rows for slider drags: %{{action, field} => %{ref:, opts:}}.
       # Each new tick replaces the pending entry (and its timer token), so
       # only the settled value flushes — see queue_display_log/4.
       pending_display_logs: %{},
       demo_events: demo_events(),
       demo_connectors: demo_connectors(),
       demo_range: demo_range(),
       # A fixed "today" inside the demo range so the Show-today toggle is visible
       # in the preview.
       demo_today: ~D[2026-01-15],
       # Sub-project expanded by default so the preview shows the roll-up + its
       # children + frame; the chevron toggles it (see `toggle_demo_subproject`).
       demo_expanded: MapSet.new(["buildphase"])
     )
     |> WebHelpers.assign_embed_state(session)
     # Reconstruct the acting user across the `live_render` boundary so the
     # status-default activity log records the real actor (not nil) when this
     # settings panel is embedded off-router. No-op on the router path, where
     # core's on_mount hook already set the scope. See `assign_embed_user/2`.
     |> WebHelpers.assign_embed_user(session)
     |> gate_settings()}
  end

  # `projects.settings`, checked after the embed user is known. Refused: the
  # page renders nothing and closes (emit) or navigates away.
  defp gate_settings(socket) do
    if Authz.settings?(socket.assigns[:phoenix_kit_current_scope]) do
      assign(socket, settings_allowed: true)
    else
      socket
      |> assign(settings_allowed: false)
      |> put_flash(:error, no_permission())
      |> WebHelpers.close_or_navigate(PhoenixKitProjects.Paths.projects())
    end
  end

  @settings_tabs ~w(creation features checks statuses list_controls timeline calendar)

  # The tab a link opens (`?tab=`, as core's Settings overview writes it). Read
  # once at mount: the page is embeddable, so it has no `handle_params/3`, and an
  # embed (params `:not_mounted_at_router`) or an unknown id opens the first.
  defp initial_tab(%{"tab" => tab}) when tab in @settings_tabs, do: tab
  defp initial_tab(_params), do: "creation"

  @impl true
  def handle_event("switch_settings_tab", %{"tab" => tab}, socket) when tab in @settings_tabs do
    {:noreply, socket |> assign(:active_tab, tab) |> load_checks_view(tab)}
  end

  # An unknown tab id (a crafted event, or a stale client after a tab was
  # renamed) must not hide every card — every card's visibility keys off
  # `@active_tab != <id>`, so an id matching none of them blanks the page.
  def handle_event("switch_settings_tab", %{"tab" => _tab}, socket), do: {:noreply, socket}

  # Expand/collapse the demo sub-project (preview only — not a persisted setting).
  def handle_event("toggle_demo_subproject", %{"event-id" => id}, socket) do
    {:noreply, update(socket, :demo_expanded, &PhoenixLiveGantt.toggle_expanded(&1, id))}
  end

  # An action that asks first through core's confirm modal
  # (`Components.ConfirmAction`); only these events may be put behind it.
  def handle_event("request_confirm", params, socket),
    do:
      {:noreply,
       ConfirmAction.request(
         socket,
         params,
         ~w(reset_list_controls reset_gantt_display reset_calendar_anim)
       )}

  def handle_event("confirm_action_cancel", _params, socket),
    do: {:noreply, ConfirmAction.clear(socket)}

  def handle_event("confirm_action_ok", _params, socket) do
    case ConfirmAction.take(socket) do
      {nil, socket} -> {:noreply, socket}
      {%{event: event, params: params}, socket} -> handle_event(event, params, socket)
    end
  end

  # Every other event writes a setting: each re-checks `projects.settings`
  # against the live scope (the page is embeddable, so the mount check is not
  # the only door, and an event needs no button).
  def handle_event(event, params, socket) do
    if Authz.settings?(socket.assigns[:phoenix_kit_current_scope]) do
      settings_write(event, params, socket)
    else
      {:noreply, put_flash(socket, :error, no_permission())}
    end
  end

  # The Checks tab's catalog work (a DB read, and the providers when the
  # catalog is degraded) is done when the tab is opened, not for every mount.
  defp load_checks_view(socket, "checks"), do: assign(socket, checks_view: checks_view())
  defp load_checks_view(socket, _tab), do: socket

  # What the Checks tab shows, read once per change: the declared checks with
  # where each stands, the ones switched on that are no longer declared, and
  # the applications whose list could not be had.
  defp checks_view do
    enabled = MapSet.new(CheckCatalog.enabled_keys())

    %{
      checks: for(c <- CheckCatalog.list(), do: Map.put(c, :enabled?, c.key in enabled)),
      orphans: CheckCatalog.orphan_enabled_keys(),
      degraded?: CheckCatalog.degraded?(),
      failed: Enum.map(CheckCatalog.failed_sources(), &inspect/1)
    }
  end

  defp system_check_known?(view, key, true), do: Enum.any?(view.checks, &(&1.key == key))

  defp system_check_known?(view, key, false),
    do: Enum.any?(view.checks, &(&1.key == key)) or key in view.orphans

  defp no_permission, do: gettext("You don't have permission to change the projects settings.")

  defp settings_write("select_default_status_entity", %{"entity_uuid" => uuid}, socket) do
    uuid = if uuid in [nil, ""], do: nil, else: uuid

    # Only a list the page offered: the value is read back into a query, and
    # a malformed one broke the projects list for everyone.
    if is_nil(uuid) or uuid in offered_entity_uuids(socket) do
      save_default_status_entity(uuid, socket)
    else
      {:noreply, put_flash(socket, :error, gettext("Pick one of the offered lists."))}
    end
  end

  defp settings_write("generate_default_status_list", _params, socket) do
    case Statuses.create_default_status_entity(actor_uuid: Activity.actor_uuid(socket)) do
      {:ok, entity} ->
        Statuses.set_default_status_entity(entity.uuid)

        Activity.log("projects.status_entity_provisioned",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "projects_settings",
          metadata: %{"entity_name" => entity.name, "scope" => "global_default"}
        )

        {:noreply,
         socket
         |> assign(
           status_entities: Statuses.list_status_source_entities(),
           default_status_entity_uuid: entity.uuid
         )
         |> put_flash(:info, gettext("Default status list created."))}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, gettext("Could not create the default status list."))}
    end
  end

  # New-project page customizer: which optional blocks render TOP-LEVEL
  # on the creation form instead of inside its Setup options accordion.
  defp settings_write("toggle_creation_block", %{"key" => key}, socket) do
    current = socket.assigns.creation_top_blocks

    updated =
      if key in current,
        do: List.delete(current, key),
        else: current ++ [key]

    case PhoenixKitProjects.Features.set_creation_top_blocks(updated) do
      {:ok, _} ->
        {:noreply, assign(socket, creation_top_blocks: updated)}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("Could not update the new-project page layout."))}
    end
  end

  # A project feature's site default (`Features.site_flags/0`): what every
  # project inherits unless it sets its own on its Modules & Features page.
  #
  # The box sends the value it is switched TO, never "flip": a flip reads the
  # value this page last showed, so with a second tab (or another admin)
  # having changed it since, a press meant to turn it on turned it off.
  defp settings_write("toggle_site_flag", %{"key" => key, "enabled" => enabled}, socket)
       when enabled in ["true", "false"] do
    new_value = enabled == "true"

    case PhoenixKitProjects.Features.set_site_default(key, new_value) do
      {:ok, _} ->
        Activity.log("projects.feature_default_set",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "projects_settings",
          metadata: %{"flag" => key, "enabled" => new_value}
        )

        {:noreply,
         assign(socket, site_flag_values: PhoenixKitProjects.Features.site_default_values())}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Could not save the settings."))}
    end
  end

  defp settings_write("toggle_site_flag", _params, socket), do: {:noreply, socket}

  # A check the applications declare, switched on or off for the site. The
  # box sends the value it is switched TO (as `toggle_site_flag`). Off is
  # allowed for a key the catalog no longer holds but the site still has on
  # (so a check that went away can be switched off); on needs a declared one.
  # Any other key is not a check of this page: nothing is written.
  defp settings_write("toggle_system_check", %{"key" => key, "enabled" => enabled}, socket)
       when is_binary(key) and enabled in ["true", "false"] do
    on? = enabled == "true"
    # Read now, not what the page last showed: the catalog may have changed.
    view = checks_view()

    if system_check_known?(view, key, on?) do
      case CheckCatalog.set_enabled(key, on?) do
        {:ok, _} ->
          Activity.log("projects.system_check_set",
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "projects_settings",
            metadata: %{"check_key" => key, "enabled" => on?}
          )

          {:noreply, assign(socket, checks_view: checks_view())}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not save the settings."))}
      end
    else
      {:noreply, assign(socket, checks_view: view)}
    end
  end

  defp settings_write("toggle_system_check", _params, socket), do: {:noreply, socket}

  defp settings_write("toggle_status_translations", _params, socket) do
    new_value = not socket.assigns.use_status_translations

    PhoenixKit.Settings.update_boolean_setting_with_module(
      "projects_use_status_translations",
      new_value,
      "projects"
    )

    Activity.log("projects.status_translations_toggled",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings",
      metadata: %{"enabled" => new_value}
    )

    {:noreply,
     socket
     |> assign(use_status_translations: new_value)
     |> put_flash(:info, gettext("Settings saved."))}
  end

  # The task list's controls (lens + sort): mode and the task threshold.
  # One form, `_target` names the field; re-read so the form shows the
  # validated (clamped) value.
  defp settings_write(
         "set_list_controls",
         %{"_target" => ["controls_mode"], "controls_mode" => mode},
         socket
       ) do
    ListControls.put_mode(mode)

    Activity.log("projects.list_controls_changed",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings",
      metadata: %{"field" => "mode", "value" => mode}
    )

    {:noreply, assign(socket, list_controls: ListControls.read())}
  end

  defp settings_write(
         "set_list_controls",
         %{"_target" => ["controls_threshold"], "controls_threshold" => threshold},
         socket
       ) do
    ListControls.put_threshold(threshold)

    socket =
      queue_display_log(socket, "projects.list_controls_changed", "threshold",
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "projects_settings",
        metadata: %{"field" => "threshold", "value" => threshold}
      )

    {:noreply, assign(socket, list_controls: ListControls.read())}
  end

  defp settings_write("set_list_controls", _params, socket), do: {:noreply, socket}

  defp settings_write("reset_list_controls", _params, socket) do
    ListControls.reset()

    Activity.log("projects.list_controls_reset",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings"
    )

    {:noreply,
     socket
     |> drop_pending_display_logs("projects.list_controls_changed")
     |> assign(list_controls: ListControls.read())}
  end

  # One change to a Gantt-label setting. `_target` names the field that fired, so
  # a slider drag only writes its own key. No flash — the live demo below is the
  # feedback. Re-read so the form + demo reflect the validated/clamped value.
  defp settings_write("set_gantt_label", %{"_target" => [field]} = params, socket) do
    GanttDisplay.put(field, params[field])

    socket =
      queue_display_log(socket, "projects.gantt_display_changed", field,
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "projects_settings",
        metadata: %{"field" => field, "value" => params[field]}
      )

    {:noreply, assign(socket, gantt_display: GanttDisplay.read())}
  end

  defp settings_write("set_gantt_label", _params, socket), do: {:noreply, socket}

  # Flip one boolean display toggle (progress / arrows / today / tiny markers).
  defp settings_write("toggle_gantt_flag", %{"field" => field}, socket) do
    new_value = not current_flag(socket.assigns.gantt_display, field)
    GanttDisplay.put_flag(field, new_value)

    Activity.log("projects.gantt_display_changed",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings",
      metadata: %{"field" => field, "value" => new_value}
    )

    {:noreply, assign(socket, gantt_display: GanttDisplay.read())}
  end

  # Restore every Timeline-chart setting to its default.
  defp settings_write("reset_gantt_display", _params, socket) do
    GanttDisplay.reset()

    Activity.log("projects.gantt_display_reset",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings"
    )

    {:noreply,
     socket
     |> drop_pending_display_logs("projects.gantt_display_changed")
     |> assign(gantt_display: GanttDisplay.read())}
  end

  # One calendar boolean flag flipped (weekends / week numbers / fixed weeks).
  defp settings_write("toggle_calendar_flag", %{"field" => field}, socket) do
    new_value = not calendar_flag(socket.assigns.calendar_anim, field)
    CalendarDisplay.put_flag(field, new_value)

    Activity.log("projects.calendar_display_changed",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings",
      metadata: %{"field" => field, "value" => new_value}
    )

    {:noreply, assign(socket, calendar_anim: CalendarDisplay.read())}
  end

  # One calendar-display control changed (marker / motion / caps sliders).
  # `_target` names the field, matching CalendarDisplay.put/2.
  defp settings_write("set_calendar_anim", %{"_target" => [field]} = params, socket) do
    CalendarDisplay.put(field, params[field])

    socket =
      queue_display_log(socket, "projects.calendar_display_changed", field,
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "projects_settings",
        metadata: %{"field" => field}
      )

    {:noreply, assign(socket, calendar_anim: CalendarDisplay.read())}
  end

  defp settings_write("set_calendar_anim", _params, socket), do: {:noreply, socket}

  # Restore every overdue-animation setting to its default.
  defp settings_write("reset_calendar_anim", _params, socket) do
    CalendarDisplay.reset()

    Activity.log("projects.calendar_display_reset",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings"
    )

    {:noreply,
     socket
     |> drop_pending_display_logs("projects.calendar_display_changed")
     |> assign(calendar_anim: CalendarDisplay.read())}
  end

  defp settings_write(_event, _params, socket), do: {:noreply, socket}

  # ── Coalesced slider audit logs ─────────────────────────────────
  # A drag = one audit row. Each tick replaces the pending entry and mints a
  # fresh timer token; only the timer whose token still matches flushes, so
  # stale timers from earlier ticks fall through silently.

  defp queue_display_log(socket, action, field, opts) do
    key = {action, field}
    ref = make_ref()
    Process.send_after(self(), {:flush_display_log, key, ref}, @display_log_flush_ms)

    pending = Map.put(socket.assigns.pending_display_logs, key, %{ref: ref, opts: opts})
    assign(socket, pending_display_logs: pending)
  end

  # A reset supersedes any queued change rows for that card — flushing a
  # pre-reset value AFTER the reset row would read backwards in the trail.
  defp drop_pending_display_logs(socket, action) do
    pending =
      socket.assigns.pending_display_logs
      |> Enum.reject(fn {{a, _field}, _} -> a == action end)
      |> Map.new()

    assign(socket, pending_display_logs: pending)
  end

  @impl true
  def handle_info({:flush_display_log, key, ref}, socket) do
    case socket.assigns.pending_display_logs do
      %{^key => %{ref: ^ref, opts: opts}} = pending ->
        {action, _field} = key
        Activity.log(action, opts)
        {:noreply, assign(socket, pending_display_logs: Map.delete(pending, key))}

      _stale_or_gone ->
        {:noreply, socket}
    end
  end

  # Catch-all: this LV subscribes to nothing, but stray messages (a
  # misdirected send, a future subscription) must not crash it — same
  # debug-logged contract as every other LV in the module.
  def handle_info(msg, socket) do
    Logger.debug("[ProjectsSettingsLive] unexpected handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  # Best effort: don't lose the settled value when the admin navigates away
  # inside the quiet window. (A crash skips this — acceptable for UI-tuning
  # audit rows.)
  @impl true
  def terminate(_reason, socket) do
    Enum.each(socket.assigns[:pending_display_logs] || %{}, fn {{action, _field}, %{opts: opts}} ->
      Activity.log(action, opts)
    end)

    :ok
  end

  defp calendar_flag(cfg, "show_weekends"), do: cfg.show_weekends
  defp calendar_flag(cfg, "show_week_numbers"), do: cfg.show_week_numbers
  defp calendar_flag(cfg, "fixed_weeks"), do: cfg.fixed_weeks
  defp calendar_flag(_cfg, _field), do: false

  defp current_flag(display, "show_progress"), do: display.show_progress
  defp current_flag(display, "show_connectors"), do: display.show_connectors
  defp current_flag(display, "show_today"), do: display.show_today
  defp current_flag(display, "tiny_markers"), do: display.tiny_markers
  defp current_flag(display, "avoid_collisions"), do: display.avoid_collisions
  defp current_flag(_display, _field), do: false

  # ── Gantt demo data — deliberately exercises the chart's range of pieces so
  # the preview shows how every setting lands: a sub-project (roll-up + children
  # + frame), a too-small-to-see task (the triangle marker), a milestone diamond,
  # a corner badge, varied progress, and normal / critical / labeled / backward-
  # invalid dependency arrows. ─────────────────────────────────────────────
  defp demo_events do
    [
      %PhoenixLiveGantt.Task{
        id: "discovery",
        title: gettext("Discovery"),
        start: ~D[2026-01-05],
        end: ~D[2026-01-09],
        color: "bg-primary",
        progress_pct: 100
      },
      # Sub-project parent: nil dates → rolls up to span its children.
      %PhoenixLiveGantt.Task{
        id: "buildphase",
        title: gettext("Build phase"),
        start: nil,
        end: nil,
        color: "bg-warning"
      },
      %PhoenixLiveGantt.Task{
        id: "frontend",
        title: gettext("Frontend"),
        start: ~D[2026-01-09],
        end: ~D[2026-01-13],
        color: "bg-warning",
        progress_pct: 70,
        extra: %{parent_id: "buildphase"}
      },
      %PhoenixLiveGantt.Task{
        id: "backend",
        title: gettext("Backend"),
        start: ~D[2026-01-13],
        end: ~D[2026-01-18],
        color: "bg-warning",
        progress_pct: 40,
        extra: %{parent_id: "buildphase"}
      },
      %PhoenixLiveGantt.Task{
        id: "review",
        title: gettext("Review"),
        start: ~D[2026-01-18],
        end: ~D[2026-01-21],
        color: "bg-info",
        progress_pct: 0,
        extra: %{badges: [%{content: "2", corner: :top_right, color: "bg-error"}]}
      },
      # Two-hour task → renders ~sub-pixel at week zoom → the too-small marker.
      %PhoenixLiveGantt.Task{
        id: "standup",
        title: gettext("Standup"),
        start: ~N[2026-01-21 09:00:00],
        end: ~N[2026-01-21 11:00:00],
        color: "bg-accent"
      },
      %PhoenixLiveGantt.Task{
        id: "launch",
        title: gettext("Launch"),
        start: ~D[2026-01-26],
        end: ~D[2026-01-26],
        color: "bg-success"
      }
    ]
  end

  defp demo_connectors do
    [
      %{from: "discovery", to: "buildphase"},
      %{from: "frontend", to: "backend"},
      %{from: "buildphase", to: "review", critical: true},
      %{from: "review", to: "launch", label: gettext("2d")},
      # Finish-to-finish into review's RIGHT side, which already has two outgoing
      # arrows — so that side carries both incoming and outgoing traffic, the case
      # the "Arrow attachment" setting actually reshapes.
      %{from: "backend", to: "review", type: :ff},
      # Backward / impossible: review → discovery, but discovery is far earlier →
      # drawn dashed in the invalid style.
      %{from: "review", to: "discovery"}
    ]
  end

  defp demo_range, do: Date.range(~D[2026-01-03], ~D[2026-01-28])

  # Fixture events for the calendar demo: an on-time project bar, a late one
  # with its overdue tail highlighted (exactly the shape CalendarDisplay.events
  # builds), one late task chip carrying the configured marker, and a burst of
  # same-day chips so the per-day caps + "+N more" are visible.
  defp calendar_demo_events(today, cfg) do
    marker = CalendarDisplay.late_marker_class(cfg)

    [
      PhoenixLiveCalendar.event("demo-ontime", Date.add(today, -9),
        title: gettext("Website relaunch"),
        end: Date.add(today, 6),
        all_day: true,
        color: "bg-blue-600",
        text_color: "text-white",
        extra: %{slot_priority: 1}
      ),
      PhoenixLiveCalendar.event("demo-late-project", Date.add(today, -12),
        title: gettext("Brand refresh"),
        end: Date.add(today, 1),
        all_day: true,
        color: "bg-emerald-600",
        text_color: "text-white",
        class: if(cfg.late_marker == "ring", do: marker),
        extra:
          if cfg.late_marker == "pattern" do
            %{
              slot_priority: 0,
              highlight: %{from: Date.add(today, -4), to: Date.add(today, 1), class: "pk-overdue"}
            }
          else
            %{slot_priority: 0}
          end
      ),
      PhoenixLiveCalendar.event("demo-late-task", Date.add(today, -1),
        title: gettext("Late task"),
        end: today,
        all_day: true,
        color: "bg-fuchsia-600",
        text_color: "text-white",
        class: marker
      )
      | for i <- 1..5 do
          PhoenixLiveCalendar.event("demo-chip-#{i}", today,
            title: gettext("Task %{n}", n: i),
            end: Date.add(today, 1),
            all_day: true,
            color: "bg-amber-400",
            text_color: "text-neutral-900"
          )
        end
    ]
  end

  # ── Form option lists ───────────────────────────────────────────
  defp position_options do
    [
      {gettext("None — clean bars"), "none"},
      {gettext("Inside the bar"), "inside"},
      {gettext("Beside the bar"), "outside"},
      {gettext("Inside, only where it fits"), "fit"},
      {gettext("Watermark (big italic beside)"), "watermark"}
    ]
  end

  defp side_options do
    [
      {gettext("Auto"), "auto"},
      {gettext("Left / start"), "left"},
      {gettext("Right / end"), "right"}
    ]
  end

  defp overflow_options do
    [
      {gettext("Truncate (…)"), "truncate"},
      {gettext("Clip"), "clip"},
      {gettext("Let it overflow"), "visible"}
    ]
  end

  defp row_height_options do
    [
      {gettext("Compact"), "compact"},
      {gettext("Normal"), "normal"},
      {gettext("Comfortable"), "comfortable"}
    ]
  end

  defp attach_mode_options do
    [
      {gettext("Smart"), "smart"},
      {gettext("Split (in / out)"), "type_zoned"},
      {gettext("Centered"), "center"}
    ]
  end

  defp calendar_pattern_options do
    [
      {gettext("Stripes — diagonal inverse-colour stripes"), "stripes"},
      {gettext("Solid — fill with the inverse colour"), "solid"}
    ]
  end

  defp calendar_mode_options do
    [
      {gettext("Wave — stripes slide across the bar (solid: a band travels)"), "wave"},
      {gettext("Flash — all pulse together"), "flash"},
      {gettext("Off — static, no motion"), "off"}
    ]
  end

  defp late_marker_options do
    [
      {gettext("Overdue pattern — stripes or solid fill"), "pattern"},
      {gettext("Red ring"), "ring"},
      {gettext("Off — no late marking"), "none"}
    ]
  end

  # Min/max bounds for a numeric overdue-animation field (from CalendarDisplay),
  # used to bound the matching range slider.
  defp anim_min(field), do: CalendarDisplay.anim_range(field) |> elem(0)
  defp anim_max(field), do: CalendarDisplay.anim_range(field) |> elem(1)

  # One boolean display toggle (a checkbox that flips its global setting).
  attr(:field, :string, required: true)
  attr(:label, :string, required: true)
  attr(:on, :boolean, required: true)
  attr(:event, :string, default: "toggle_gantt_flag")

  # Core's checkbox, outside any form: its hidden "false" fallback is never
  # submitted, and the phx-click carries the flip.
  defp gantt_toggle(assigns) do
    ~H"""
    <.checkbox
      id={"setting-#{@field}"}
      name={@field}
      checked={@on}
      label={@label}
      class="checkbox-primary checkbox-sm"
      wrapper_class="gap-2"
      phx-click={@event}
      phx-value-field={@field}
    />
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div :if={@settings_allowed} class={@wrapper_class}>
      <.nav_tabs
        active_tab={@active_tab}
        on_change="switch_settings_tab"
        variant={:border}
        tabs={[
          %{id: "creation", label: gettext("New Project Page"), icon: "hero-document-plus"},
          %{id: "features", label: gettext("Project Features"), icon: "hero-adjustments-horizontal"},
          %{id: "checks", label: gettext("Checks"), icon: "hero-shield-check"},
          %{id: "statuses", label: gettext("Workflow Statuses"), icon: "hero-flag"},
          %{id: "list_controls", label: gettext("Task List Controls"), icon: "hero-list-bullet"},
          %{id: "timeline", label: gettext("Timeline Chart"), icon: "hero-chart-bar"},
          %{id: "calendar", label: gettext("Calendar"), icon: "hero-calendar"}
        ]}
      />

      <%!-- New-project page customizer: the creation form defaults to
           name + description + kind; promote the blocks this site uses
           constantly to top level. --%>
      <.form_section
        title={gettext("New project page")}
        class={if @active_tab != "creation", do: "hidden"}
        body_class="gap-3"
      >
          <p class="text-xs text-base-content/60">
            {gettext(
              "By default the creation page shows only the essentials — everything else folds into \"Setup options\". Promote the blocks your team uses on every project to top level."
            )}
          </p>
          <%!-- One column, each toggle right before its label (the boss,
               2026-11-02). --%>
          <div class="flex flex-col gap-1">
            <label
              :for={block <- @creation_blocks}
              class="flex cursor-pointer items-center gap-3 py-1"
            >
              <input
                type="checkbox"
                class="toggle toggle-primary toggle-sm shrink-0"
                checked={block.key in @creation_top_blocks}
                phx-click="toggle_creation_block"
                phx-value-key={block.key}
              />
              <span class="text-sm">{WebHelpers.translate_catalog(block.label)}</span>
            </label>
          </div>
      </.form_section>

      <%!-- What every project starts with for the features a site sets
           (time on the project, billable time, sub-project status, the
           comment tabs). A project overrides any of them on its own
           Modules & Features page. --%>
      <.form_section
        title={gettext("Project features")}
        class={if @active_tab != "features", do: "hidden"}
        body_class="gap-3"
      >
        <p class="text-xs text-base-content/60">
          {gettext("What every project has unless it sets its own on its Modules & Features page.")}
        </p>
        <div class="flex flex-col gap-1">
          <label
            :for={flag <- @site_flags}
            class="flex cursor-pointer items-center gap-3 py-1"
          >
            <input
              type="checkbox"
              id={"site-flag-#{flag.key}"}
              class="toggle toggle-primary toggle-sm shrink-0"
              checked={Map.get(@site_flag_values, flag.key, false)}
              phx-click="toggle_site_flag"
              phx-value-key={flag.key}
              phx-value-enabled={to_string(not Map.get(@site_flag_values, flag.key, false))}
            />
            <span class="text-sm">{WebHelpers.translate_catalog(flag.label)}</span>
          </label>
        </div>
      </.form_section>

      <%!-- The checks the connected applications declare: each is off until
           the site switches it on, and a task's condition can use only an
           enabled one. --%>
      <.form_section
        :if={@checks_view}
        title={gettext("Checks")}
        class={if @active_tab != "checks", do: "hidden"}
        body_class="gap-3"
      >
        <p class="text-xs text-base-content/60">
          {gettext(
            "A check lets a condition of a task be ticked by the system. A check is off until you switch it on here."
          )}
        </p>
        <p
          :if={@checks_view.degraded?}
          id="system-checks-degraded"
          role="alert"
          class="text-sm text-warning"
        >
          {gettext("Could not get the list of checks from: %{apps}. Try again in a moment.",
            apps: Enum.join(@checks_view.failed, ", ")
          )}
        </p>
        <p
          :if={@checks_view.checks == [] and @checks_view.orphans == [] and not @checks_view.degraded?}
          id="system-checks-empty"
          class="text-sm text-base-content/60"
        >
          {gettext("The connected applications have not declared any checks.")}
        </p>
        <div class="flex flex-col gap-1">
          <label
            :for={c <- @checks_view.checks}
            id={"system-check-row-#{CheckList.slug(c.key)}"}
            class="flex cursor-pointer items-start gap-3 py-2 min-h-11"
          >
            <input
              type="checkbox"
              id={"system-check-#{CheckList.slug(c.key)}"}
              class="toggle toggle-primary toggle-sm mt-0.5 shrink-0"
              checked={c.enabled?}
              phx-click="toggle_system_check"
              phx-value-key={c.key}
              phx-value-enabled={to_string(not c.enabled?)}
            />
            <span class="min-w-0 flex-1">
              <span class="block text-sm font-medium break-words">{c.name}</span>
              <span
                :if={c.description}
                id={"system-check-description-#{CheckList.slug(c.key)}"}
                class="block text-xs text-base-content/60 break-words"
              >
                {c.description}
              </span>
              <span
                id={"system-check-provider-#{CheckList.slug(c.key)}"}
                class="block text-xs text-base-content/50 break-words"
              >
                {gettext("From: %{app}", app: inspect(c.source))}
              </span>
            </span>
          </label>
          <%!-- Switched on, no longer declared (or its application fails): the
               box can only be switched off. --%>
          <label
            :for={key <- @checks_view.orphans}
            id={"system-check-row-#{CheckList.slug(key)}"}
            class="flex cursor-pointer items-start gap-3 py-2 min-h-11"
          >
            <input
              type="checkbox"
              id={"system-check-#{CheckList.slug(key)}"}
              class="toggle toggle-warning toggle-sm mt-0.5 shrink-0"
              checked
              phx-click="toggle_system_check"
              phx-value-key={key}
              phx-value-enabled="false"
            />
            <span class="min-w-0 flex-1">
              <span class="block text-sm font-medium break-words">
                {gettext("Check “%{key}”", key: key)}
              </span>
              <span id={"system-check-orphan-#{CheckList.slug(key)}"} class="block text-xs text-warning">
                <%= if @checks_view.degraded? do %>
                  {gettext("The check is not available just now")}
                <% else %>
                  {gettext("Not offered by any application now.")}
                <% end %>
              </span>
            </span>
          </label>
        </div>
      </.form_section>

      <.form_section
        title={gettext("Workflow statuses")}
        class={if @active_tab != "statuses", do: "hidden"}
        body_class="gap-4"
      >

          <p :if={not @statuses_available} class="text-xs text-base-content/50">
            {gettext("The entities module is not enabled, so workflow statuses are currently unavailable.")}
          </p>

          <%!-- Default status list: the entity a project's "Shared default"
               draws from. Pick any entity, or generate a starter list. --%>
          <form id="default-status-entity-form"
            :if={@statuses_available}
            phx-change="select_default_status_entity"
            class="flex flex-col gap-2"
          >
            <.select
              name="entity_uuid"
              label={gettext("Default status list")}
              value={@default_status_entity_uuid}
              options={@status_entities}
              prompt={gettext("None")}
            />
            <button
              type="button"
              phx-click="generate_default_status_list"
              phx-disable-with={gettext("Generating…")}
              class="btn btn-ghost btn-sm gap-1 self-start"
            >
              <.icon name="hero-sparkles" class="w-4 h-4" />
              {gettext("Generate default")}
            </button>
          </form>

          <.checkbox
            :if={@statuses_available}
            id="setting-use-status-translations"
            name="use_status_translations"
            checked={@use_status_translations}
            label={gettext("Show translated status titles by default")}
            class="checkbox-primary checkbox-sm"
            phx-click="toggle_status_translations"
          >
            <:description>
              {gettext(
                "When on, status titles display in the viewer's language where a translation exists. Each project can override this on its form. Translations are always saved regardless."
              )}
            </:description>
          </.checkbox>
      </.form_section>

      <%!-- The project page's task-list controls. `ListControls` — the
           lens and sort earn their row only when they can change what is
           on screen. --%>
      <.form_section
        title={gettext("Task list controls")}
        class={if @active_tab != "list_controls", do: "hidden"}
        body_class="gap-4"
      >
        <:actions>
          <.button
            type="button"
            variant="ghost"
            size="xs"
            {ConfirmAction.ask("reset_list_controls",
              title: gettext("Reset the task list controls to their defaults?"),
              confirm: gettext("Reset")
            )}
          >
            {gettext("Reset to defaults")}
          </.button>
        </:actions>
          <p class="text-xs text-base-content/60">
            {gettext(
              "The Active / Done / All filter and the sort dropdown above a project's task list. Automatic shows them only when they can change what is on screen — the project has both active and finished tasks, and at least the number of tasks below. Without them the list shows every task in manual order, so small projects can be reordered by hand straight away."
            )}
          </p>

          <form id="list-controls-form" phx-change="set_list_controls" class="grid gap-3 sm:grid-cols-2">
            <.select
              name="controls_mode"
              label={gettext("Show the controls")}
              value={to_string(@list_controls.mode)}
              options={[
                {gettext("Automatically, when they can change the view"), "auto"},
                {gettext("Always"), "always"},
                {gettext("Never"), "never"}
              ]}
            />
            <label class="flex flex-col gap-1">
              <span class="text-sm font-medium">
                {gettext("From this many tasks")}: {@list_controls.threshold}
              </span>
              <input
                type="range"
                name="controls_threshold"
                min={elem(ListControls.threshold_range(), 0)}
                max="50"
                step="1"
                value={@list_controls.threshold}
                phx-debounce="150"
                disabled={@list_controls.mode != :auto}
                class="range range-sm"
              />
            </label>
          </form>
      </.form_section>

      <%!-- Whole Gantt/Timeline appearance + a live preview. Each control writes
           one global setting (via GanttDisplay); the demo re-renders from the same
           settings so the admin sees the effect immediately. --%>
      <.form_section
        title={gettext("Timeline chart")}
        class={if @active_tab != "timeline", do: "hidden"}
        body_class="gap-5"
      >
        <:actions>
          <.button
            type="button"
            variant="ghost"
            size="xs"
            {ConfirmAction.ask("reset_gantt_display",
              title: gettext("Reset all Timeline chart settings to their defaults?"),
              confirm: gettext("Reset")
            )}
          >
            {gettext("Reset to defaults")}
          </.button>
        </:actions>
          <p class="text-xs text-base-content/60">
            {gettext(
              "How the Gantt/Timeline view looks across every project. The preview below updates as you change these."
            )}
          </p>

          <%!-- Labels. A select per concern; the conditional knobs (alignment /
               overflow / fit / opacity) appear for the chosen style. --%>
          <section class="flex flex-col gap-2">
            <.section_header icon="hero-tag" title={gettext("Labels")} />
            <form
              id="gantt-labels-form"
              phx-change="set_gantt_label"
              class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3"
            >
              <.select
                name="label_position"
                label={gettext("Label style")}
                value={to_string(@gantt_display.label_position)}
                options={position_options()}
              />
              <.select
                :if={@gantt_display.label_position in [:inside, :outside, :fit, :watermark]}
                name="label_side"
                label={gettext("Side / alignment")}
                value={to_string(@gantt_display.label_side)}
                options={side_options()}
              />
              <.select
                :if={@gantt_display.label_position == :inside}
                name="label_overflow"
                label={gettext("Overflow")}
                value={to_string(@gantt_display.label_overflow)}
                options={overflow_options()}
              />
              <label :if={@gantt_display.label_position == :fit} class="flex flex-col gap-1">
                <span class="text-sm font-medium">
                  {gettext("Fit threshold")}: {round(@gantt_display.label_fit_ratio * 100)}%
                </span>
                <input
                  type="range"
                  name="label_fit_ratio"
                  min="0"
                  max="1"
                  step="0.05"
                  value={@gantt_display.label_fit_ratio}
                  phx-debounce="150"
                  class="range range-sm"
                />
              </label>
              <label :if={@gantt_display.label_position == :watermark} class="flex flex-col gap-1">
                <span class="text-sm font-medium">
                  {gettext("Opacity")}: {round(@gantt_display.label_watermark_opacity * 100)}%
                </span>
                <input
                  type="range"
                  name="label_watermark_opacity"
                  min="0"
                  max="1"
                  step="0.05"
                  value={@gantt_display.label_watermark_opacity}
                  phx-debounce="150"
                  class="range range-sm"
                />
              </label>
            </form>
          </section>

          <%!-- Bars --%>
          <section class="flex flex-col gap-2">
            <.section_header icon="hero-bars-3-bottom-left" title={gettext("Bars")} />
            <form
              id="gantt-bars-form"
              phx-change="set_gantt_label"
              class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3"
            >
              <.select
                name="row_height"
                label={gettext("Row height")}
                value={to_string(@gantt_display.row_height_choice)}
                options={row_height_options()}
              />
              <label class="flex flex-col gap-1">
                <span class="text-sm font-medium">
                  {gettext("Minimum bar width")}: {@gantt_display.min_bar_px}px
                </span>
                <input
                  type="range"
                  name="min_bar_px"
                  min="0"
                  max={GanttDisplay.min_bar_max()}
                  step="1"
                  value={@gantt_display.min_bar_px}
                  phx-debounce="150"
                  class="range range-sm"
                />
                <span class="text-xs text-base-content/60">
                  {gettext("Floor short bars so they stay visible (0 = true duration).")}
                </span>
              </label>
            </form>
          </section>

          <%!-- Show. Checkboxes (separate `phx-click` — an unchecked box isn't
               submitted in a phx-change form). --%>
          <section class="flex flex-col gap-2">
            <.section_header icon="hero-eye" title={gettext("Show")} />
            <div class="flex flex-wrap gap-x-6 gap-y-2">
              <.gantt_toggle
                field="show_progress"
                label={gettext("Progress fill")}
                on={@gantt_display.show_progress}
              />
              <.gantt_toggle
                field="show_connectors"
                label={gettext("Dependency arrows")}
                on={@gantt_display.show_connectors}
              />
              <.gantt_toggle
                field="show_today"
                label={gettext("Today line")}
                on={@gantt_display.show_today}
              />
              <.gantt_toggle
                field="tiny_markers"
                label={gettext("Too-small-task markers")}
                on={@gantt_display.tiny_markers}
              />
            </div>
          </section>

          <%!-- Dependency arrows — only relevant when arrows are shown. --%>
          <section :if={@gantt_display.show_connectors} class="flex flex-col gap-2">
            <.section_header icon="hero-arrow-long-right" title={gettext("Dependency arrows")} />
            <div class="flex flex-wrap items-end gap-x-6 gap-y-3">
              <.gantt_toggle
                field="avoid_collisions"
                label={gettext("Route around bars")}
                on={@gantt_display.avoid_collisions}
              />
              <form id="gantt-deps-form" phx-change="set_gantt_label" class="min-w-48">
                <.select
                  name="bus_attach_mode"
                  label={gettext("Arrow attachment")}
                  value={to_string(@gantt_display.bus_attach_mode)}
                  options={attach_mode_options()}
                />
              </form>
            </div>
          </section>

          <%!-- Full-width live preview (sample tasks + a milestone). `enable_hooks`
               makes the bars/diamonds interactive — click one to open its popover,
               same as a real timeline. --%>
          <div class="border border-base-200 rounded-lg overflow-hidden">
            <PhoenixLiveGantt.gantt
              id="gantt-settings-demo"
              style_nonce={PhoenixKitProjects.Web.CSP.nonce(:style)}
              events={@demo_events}
              connectors={@demo_connectors}
              date_range={@demo_range}
              zoom={:week}
              today={@demo_today}
              expanded={@demo_expanded}
              on_toggle_expand="toggle_demo_subproject"
              enable_hooks={true}
              show_today={@gantt_display.show_today}
              show_today_edge={false}
              show_edge_indicators={false}
              show_progress={@gantt_display.show_progress}
              show_connectors={@gantt_display.show_connectors}
              tiny_bar_px={@gantt_display.tiny_bar_px}
              min_bar_px={@gantt_display.min_bar_px}
              row_height={@gantt_display.row_height}
              avoid_collisions={@gantt_display.avoid_collisions}
              bus_attach_mode={@gantt_display.bus_attach_mode}
              label_position={@gantt_display.label_position}
              label_side={@gantt_display.label_side}
              label_overflow={@gantt_display.label_overflow}
              label_fit_ratio={@gantt_display.label_fit_ratio}
              label_watermark_opacity={@gantt_display.label_watermark_opacity}
              class="max-h-80"
            />
          </div>
      </.form_section>

      <%!-- Overdue-animation appearance for the Overview calendar + a live preview.
           Each control writes one global setting (via CalendarDisplay); the preview
           re-renders from the same settings so the effect is immediate. --%>
      <.form_section
        title={gettext("Calendar")}
        class={if @active_tab != "calendar", do: "hidden"}
        body_class="gap-5"
      >
        <:actions>
          <.button
            type="button"
            variant="ghost"
            size="xs"
            {ConfirmAction.ask("reset_calendar_anim",
              title: gettext("Reset the calendar overdue animation to its defaults?"),
              confirm: gettext("Reset")
            )}
          >
            {gettext("Reset to defaults")}
          </.button>
        </:actions>
          <p class="text-xs text-base-content/60">
            {gettext(
              "How the project calendars look across the module — the month grid itself, and how overdue projects and late tasks are marked. The live preview below updates as you change these. The first day of the week follows the site-wide setting."
            )}
          </p>

          <%!-- ── Grid appearance ── --%>
          <div class="flex flex-wrap items-center gap-x-6 gap-y-2">
            <.gantt_toggle
              field="show_weekends"
              label={gettext("Show weekends")}
              on={@calendar_anim.show_weekends}
              event="toggle_calendar_flag"
            />
            <.gantt_toggle
              field="show_week_numbers"
              label={gettext("Week numbers")}
              on={@calendar_anim.show_week_numbers}
              event="toggle_calendar_flag"
            />
            <.gantt_toggle
              field="fixed_weeks"
              label={gettext("Always six weeks (fixed height)")}
              on={@calendar_anim.fixed_weeks}
              event="toggle_calendar_flag"
            />
          </div>

          <form id="calendar-anim-form" phx-change="set_calendar_anim" class="flex flex-col gap-3">
            <div class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
              <label class="flex flex-col gap-1">
                <span class="text-sm font-medium">
                  {gettext("Single-day tasks per day")}: {@calendar_anim.max_events}
                </span>
                <input
                  type="range"
                  name="max_events"
                  min={anim_min("max_events")}
                  max={anim_max("max_events")}
                  step="1"
                  value={@calendar_anim.max_events}
                  phx-debounce="150"
                  class="range range-sm"
                />
              </label>
              <label class="flex flex-col gap-1">
                <span class="text-sm font-medium">
                  {gettext("Multi-day bars per day")}: {@calendar_anim.max_multiday}
                </span>
                <input
                  type="range"
                  name="max_multiday"
                  min={anim_min("max_multiday")}
                  max={anim_max("max_multiday")}
                  step="1"
                  value={@calendar_anim.max_multiday}
                  phx-debounce="150"
                  class="range range-sm"
                />
              </label>
            </div>

            <%!-- The late-marking cascade: the marker TYPE leads, and only the
                 controls relevant to the chosen type follow — the whole
                 pattern/animation group applies solely to the "pattern"
                 marker (ring and off have nothing to tune). --%>
            <div class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
            <.select
              name="late_marker"
              label={gettext("Late marker")}
              value={@calendar_anim.late_marker}
              options={late_marker_options()}
            />
            <.select
              :if={@calendar_anim.late_marker == "pattern"}
              name="pattern"
              label={gettext("Marker")}
              value={@calendar_anim.pattern}
              options={calendar_pattern_options()}
            />
            <.select
              :if={@calendar_anim.late_marker == "pattern"}
              name="mode"
              label={gettext("Animation")}
              value={@calendar_anim.mode}
              options={calendar_mode_options()}
            />
            <label
              :if={@calendar_anim.late_marker == "pattern" and @calendar_anim.mode != "off"}
              class="flex flex-col gap-1"
            >
              <span class="text-sm font-medium">
                {gettext("Speed (cycle)")}: {@calendar_anim.speed}s
              </span>
              <input
                type="range"
                name="speed"
                min={anim_min("speed")}
                max={anim_max("speed")}
                step="0.5"
                value={@calendar_anim.speed}
                phx-debounce="150"
                class="range range-sm"
              />
            </label>
            <label
              :if={
                @calendar_anim.late_marker == "pattern" and @calendar_anim.pattern == "solid" and
                  @calendar_anim.mode == "wave"
              }
              class="flex flex-col gap-1"
            >
              <span class="text-sm font-medium">
                {gettext("Wave spread (per day)")}: {@calendar_anim.wave_step}s
              </span>
              <input
                type="range"
                name="wave_step"
                min={anim_min("wave_step")}
                max={anim_max("wave_step")}
                step="0.02"
                value={@calendar_anim.wave_step}
                phx-debounce="150"
                class="range range-sm"
              />
            </label>
            <label
              :if={@calendar_anim.late_marker == "pattern" and @calendar_anim.pattern == "stripes"}
              class="flex flex-col gap-1"
            >
              <span class="text-sm font-medium">
                {gettext("Stripe opacity")}: {@calendar_anim.opacity}
              </span>
              <input
                type="range"
                name="opacity"
                min={anim_min("opacity")}
                max={anim_max("opacity")}
                step="0.05"
                value={@calendar_anim.opacity}
                phx-debounce="150"
                class="range range-sm"
              />
            </label>
            <label :if={@calendar_anim.late_marker == "pattern"} class="flex flex-col gap-1">
              <span class="text-sm font-medium">
                {gettext("Dim (min brightness)")}: {@calendar_anim.brightness_min}
              </span>
              <input
                type="range"
                name="brightness_min"
                min={anim_min("brightness_min")}
                max={anim_max("brightness_min")}
                step="0.02"
                value={@calendar_anim.brightness_min}
                phx-debounce="150"
                class="range range-sm"
              />
            </label>
            <label
              :if={@calendar_anim.late_marker == "pattern" and @calendar_anim.mode != "off"}
              class="flex flex-col gap-1"
            >
              <span class="text-sm font-medium">
                {gettext("Peak brightness")}: {@calendar_anim.brightness_max}
              </span>
              <input
                type="range"
                name="brightness_max"
                min={anim_min("brightness_max")}
                max={anim_max("brightness_max")}
                step="0.02"
                value={@calendar_anim.brightness_max}
                phx-debounce="150"
                class="range range-sm"
              />
            </label>
            </div>
          </form>

          <%!-- Live preview: a REAL month grid (the same component the
               calendars render) fed by fixture events — an on-time and a late
               project bar (the late one carries its overdue tail), plus a
               burst of task chips (one late) that exercises the per-day caps.
               The SyncAnimations hook aligns/syncs the stripes exactly as on
               the real calendars. raw/1 is safe — the CSS is built only from
               validated/clamped numbers + enums. --%>
          <style nonce={PhoenixKitProjects.Web.CSP.nonce(:style)}>
            <%= Phoenix.HTML.raw(CalendarDisplay.animation_css(@calendar_anim)) %>
          </style>
          <div class="flex flex-col gap-1">
            <span class="text-xs text-base-content/60">{gettext("Preview")}</span>
            <div
              id="calendar-settings-demo"
              phx-hook="SyncAnimations"
              class="border border-base-200 rounded-lg"
            >
              <.live_component
                module={PhoenixLiveCalendar.CalendarComponent}
                translations={CalendarDisplay.translations()}
                id="calendar-settings-demo-grid"
                events={calendar_demo_events(@demo_calendar_today, @calendar_anim)}
                views={[:month]}
                date={@demo_calendar_today}
                today={@demo_calendar_today}
                week_start={@calendar_anim.week_start}
                show_weekends={@calendar_anim.show_weekends}
                show_week_numbers={@calendar_anim.show_week_numbers}
                fixed_weeks={@calendar_anim.fixed_weeks}
                expand_cells={true}
                max_events={@calendar_anim.max_events}
                max_multiday={@calendar_anim.max_multiday}
                show_header={false}
              />
            </div>
          </div>
      </.form_section>
      <.confirm_action_modal confirm={assigns[:confirm_action]} />
    </div>
    """
  end

  defp save_default_status_entity(uuid, socket) do
    Statuses.set_default_status_entity(uuid)

    Activity.log("projects.default_status_entity_set",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "projects_settings",
      metadata: %{"entity_uuid" => uuid}
    )

    {:noreply,
     socket
     |> assign(default_status_entity_uuid: uuid)
     |> put_flash(:info, gettext("Default status list updated."))}
  end

  defp offered_entity_uuids(socket) do
    for {_group, items} <- socket.assigns[:status_entities] || [],
        {_label, uuid} <- items,
        do: uuid
  end
end
