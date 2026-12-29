defmodule PhoenixKitProjects.Web.ProjectShowLive do
  @moduledoc """
  Show a project with a vertical timeline of assignments.
  Supports inline status changes, duration editing, dependency
  management, and tracks who completed each task.

  ## List / Timeline / Calendar tabs

  The page has three views — the vertical task list, the embedded
  `ProjectGanttLive` Timeline, and the embedded `ProjectCalendarLive` month
  calendar — toggled by tabs under the shared header. Switching is instant (an
  assign flip) and each nested LV is lazily mounted on first open, then kept
  (so the gantt's zoom/expand and the calendar's month navigation survive
  switching back). **The tabs render in every mount context, embedded
  `live_render` renders included** (only templates stay list-only). Note this
  means the Timeline/Calendar tabs are nested `live_render`s, which are
  themselves nested LVs when the show page is embedded — deliberate,
  server-rendered, so both views show even before any JS loads.

  The page is a set of TOP-LEVEL tabs — Tasks (List / Board / Timeline /
  Calendar behind its own, subordinate strip), one per enabled extension
  that contributes a tab (Events, Whiteboards, …) and Comments (the
  project's own thread, switched by the Discussions extension). Each stands
  alone in an otherwise empty project, so a project can be *only* a
  whiteboard or *only* a discussion. The header stays: it is the project,
  not a tab. Templates keep the Tasks tab alone, without the strip.

  Keeping the URL in sync (`/tasks/board`, `/whiteboards`, `/comments`) is
  **optional and off by default**: it's only on when `@tab_url_sync?` is true,
  which the router-mounted standalone admin page sets (so its deep-linking
  keeps working) and an embed can opt into via `session["tab_url_sync"]`. When
  on, the strip carries the active tab's canonical address in `data-url` and
  the `PkpUrlMirror` hook (core's PkUrlMirror, keeping the `?task=` the
  page's drawer writes — `PopupHostLive`) REPLACES the browser's URL with it
  on every render — deep links / copy / reload land on the right tab, while
  back/forward return to the previous page. Deliberately no per-tab history
  entries: they'd need this LV to export `handle_params/3` (which would block
  `live_render` embedding), and LiveView's popstate handler treats foreign
  pushState entries as live navigation — remounting and crashing on the
  missing callback. With sync off the tabs still switch fully — they just
  never touch the host page's URL.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext
  use PhoenixKitProjects.Web.Components
  # A redacted mention on this page is a button; this is what makes it do
  # something. Without it the chip still explains itself, it just can't ask.
  use PhoenixKit.Mentions.Live

  # Forwards the comment composer's {:leaf_changed, …} process message into
  # CommentsComponent.forward_leaf_event/2 via a :handle_info lifecycle hook
  # (halts only :leaf_changed, passes everything else through); without it
  # "Post Comment" silently submits empty content. comments is a hard dep here.
  use PhoenixKitComments.Embed

  alias Phoenix.LiveView.JS
  alias PhoenixKit.Mentions.Token
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitComments.Web.CommentsComponent

  alias PhoenixKitProjects.{
    Activity,
    AssigneeAccess,
    Assignees,
    Authz,
    Checks,
    Extensions,
    Features,
    Gate,
    Handoffs,
    Health,
    Invoicing,
    L10n,
    Labels,
    Ledger,
    ListControls,
    Members,
    MoveLock,
    Notices,
    Order,
    Paths,
    People,
    Portal,
    Projects,
    QuickDone,
    Statuses,
    SystemChecks
  }

  alias PhoenixKitProjects.AssigneeSet
  alias PhoenixKitProjects.Web.Components.AssigneeField
  alias PhoenixKitWeb.Components.PeoplePicker

  import PhoenixKitProjects.Web.Components.DescriptionEditor, only: [description_editor: 1]
  import PhoenixKitProjects.Web.HeldDone, only: [held_done: 1]

  alias PhoenixKitProjects.Web.Components.{
    AssignmentStatusBadge,
    ConfirmAction,
    DescriptionEditor,
    DurationInput,
    MoveProject,
    TimeInput
  }

  alias PhoenixKitProjects.Web.Crumbs

  alias PhoenixKitProjects.Extensions.Registry, as: ExtRegistry
  alias PhoenixKitProjects.Hours.Format, as: HoursFormat
  alias PhoenixKitProjects.Outline
  alias PhoenixKitProjects.ProjectMove
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Refs
  alias PhoenixKitProjects.Repeats
  alias PhoenixKitProjects.Schedule
  alias PhoenixKitProjects.Schemas.{Assignment, Project}
  alias PhoenixKitProjects.Schemas.Task, as: TaskSchema
  alias PhoenixKitProjects.TaskConversion
  alias PhoenixKitProjects.TaskNotes
  alias PhoenixKitProjects.Web.GateHints
  alias PhoenixKitProjects.Web.HeldDone
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers
  alias PhoenixKitProjects.Web.InsertBlock
  alias PhoenixKitProjects.Web.ListUi
  alias PhoenixKitProjects.Web.OutlineList
  alias PhoenixKitProjects.Web.ViewGuard
  alias PhoenixKitProjects.WorkAmount

  # Schedule/assignee helpers shared with ProjectGanttLive — imported so the
  # template's bare calls resolve. See PhoenixKitProjects.Web.Helpers.
  import PhoenixKitProjects.Web.Helpers,
    only: [task_counts_weekends?: 2]

  import PhoenixKitWeb.Components.Core.TimeDisplay, only: [time_ago: 1]
  import PhoenixKitProjects.Web.Components.TaskTimes, only: [deadline_chip: 1, planned_chip: 1]
  import PhoenixKitProjects.Web.Components.DurationInput, only: [duration_input: 1]
  import PhoenixKitProjects.Web.Components.TimeInput, only: [datetime_input: 1]
  import PhoenixKitProjects.Web.Components.RichText, only: [rich_text: 1]
  import Ecto.Query, only: [from: 2]

  require Logger

  # A set `Authz` returns, read with `MapSet`'s own functions: the opacity
  # Dialyzer loses there (see `PhoenixKitProjects.Projects`) shows up here.
  # `load_blocks/2`: an empty set in one branch, a built one in the other.
  @dialyzer {:no_opaque, [closes_others?: 2, load_blocks: 2]}

  # Default wrapper class for the standalone admin page. Embedders can
  # override via `live_render(... session: %{"wrapper_class" => "..."})`
  # to drop `mx-auto max-w-4xl` and fill a wider host layout.
  # Tight vertical rhythm for short client screens (matches the list pages).
  @default_wrapper_class "flex flex-col w-full px-4 pt-2 pb-4 gap-4"

  # A router-mounted page hosts its OWN drawer for forms: `:popup` embed
  # mode keeps page semantics everywhere (save/cancel navigate, the URL is
  # ours) but routes "open a form" to `PopupHostLive` rendered at the foot
  # of this page (see `render/1`), which shows it as a right-hand sheet
  # over the plan. The topic is per LiveView instance, so two tabs of the
  # same project never cross. An embed (`live_render`) never gets here —
  # its clause restores the session's own mode right after.
  defp assign_popup_mode(%{assigns: %{embed_mode: :navigate}} = socket) do
    assign(socket,
      embed_mode: :popup,
      embed_pubsub_topic: ProjectsPubSub.topic_popup(socket.id),
      embed_frame_ref: nil
    )
  end

  defp assign_popup_mode(socket), do: socket

  # The task view in this page's drawer (`AssignmentViewLive`) asks the page
  # for the steps the page owns — the "Ready to start" and "Done" dialogs,
  # a reopen's "why" — on the drawer's topic (`WebHelpers.emit_intent/3`).
  # The router page's topic is its own; an embed's is the host's.
  # An embed mounts through the router clause first, so this runs twice
  # with the same topic: subscribe once, or every step would run twice.
  defp subscribe_intents(socket) do
    case socket.assigns[:embed_pubsub_topic] do
      topic when is_binary(topic) and topic != "" ->
        if connected?(socket) and socket.assigns[:intent_topic] != topic do
          ProjectsPubSub.subscribe(topic)
        end

        assign(socket, :intent_topic, topic)

      _ ->
        socket
    end
  end

  # Embedded entry: when nested via `live_render`, params arrives as
  # `:not_mounted_at_router` and `session` carries the project id (plus
  # any `wrapper_class` override). Delegate to the router clause so the
  # mount logic stays single-sourced.
  @impl true
  def mount(:not_mounted_at_router, %{"id" => id} = session, socket) do
    WebHelpers.maybe_put_locale(session)
    # Reuse the router mount, then adjust for the embed context. The List/Timeline
    # tabs DO render in embeds now (the gantt is a nested `live_render`, which is
    # fine — it's server-rendered). Two things differ from the router mount:
    #   * `router_mounted?: false` — purely informational now (a few comments key
    #     off it); the tab bar no longer gates on it.
    #   * `tab_url_sync?` — OFF by default in an embed (an embed must not rewrite
    #     the host's URL); a host can opt back in with `session["tab_url_sync"]`.
    # `live_action` is nil here, so `active_tab` already defaults to `:list`.
    {:ok, socket} = mount(%{"id" => id}, session, socket)

    {:ok,
     socket
     # The row a link into the embed named (`?task=` on the router page).
     |> focus_task(session["task"])
     # The router clause switched to `:popup` mode (its own drawer); an
     # embed follows its session instead — `navigate` or the host's `emit`.
     |> WebHelpers.assign_embed_state(session)
     |> subscribe_intents()
     |> assign(
       router_mounted?: false,
       gantt_mounted?: false,
       calendar_mounted?: false,
       history_mounted?: false,
       # Strict `== true` so only a real boolean opt-in turns it on (a stray
       # string would otherwise read as truthy and re-enable URL rewriting).
       tab_url_sync?: Map.get(session, "tab_url_sync", false) == true
     )}
  end

  # Fail-closed: emit-session lacking `"id"` lands here. Without this
  # clause the mount/3 dispatch raises `FunctionClauseError`. Render
  # placeholders + flash + close so the host pops the modal.
  #
  # `maybe_put_locale/1` first so the "Project not found." flash
  # renders in the host's locale — matches every other LV's mount/3
  # contract and avoids an English flash on a misrouted modal.
  def mount(:not_mounted_at_router, session, socket) do
    WebHelpers.maybe_put_locale(session)

    socket =
      socket
      |> WebHelpers.assign_embed_state(session)
      |> WebHelpers.assign_embed_user(session)

    # The same placeholder set as the router clause's not-found branch,
    # with the two assigns an embed resolves differently: it must not
    # rewrite the host's URL, and its wrapper comes from the session.
    # Kept as an override list rather than a second copy — the two were
    # 49 identical keys that had to be edited in lockstep.
    {:ok,
     socket
     |> assign(
       Keyword.merge(not_found_assigns(),
         tab_url_sync?: false,
         wrapper_class: Map.get(session, "wrapper_class", @default_wrapper_class)
       )
     )
     |> WebHelpers.close_refused(gettext("Project not found."), Paths.projects())}
  end

  def mount(%{"id" => id} = params, session, socket) do
    # Locale first so any error flashes / placeholders render in the
    # right language. Embed state second so the not-found path can
    # honor emit mode (broadcasting `:closed` instead of push_navigate).
    # Embed user third: when this LV is rendered via `live_render` the
    # `:phoenix_kit_ensure_admin` on_mount hook never runs, so the host
    # supplies the current user via `session["current_user_uuid"]`. On the
    # router path the hook already set the scope and this is a no-op.
    WebHelpers.maybe_put_locale(session)

    socket =
      socket
      |> WebHelpers.assign_embed_state(session)
      |> assign_popup_mode()
      |> subscribe_intents()
      |> WebHelpers.assign_embed_user(session)

    # `get_project/1` stays in mount/3 because the not-found path
    # has to redirect before render, and the per-project PubSub
    # topic needs the project.uuid to subscribe to. The heavier
    # assignment/comment loads sit at the tail of mount/3 (not
    # `handle_params/3`) because Phoenix LiveView refuses to mount a
    # LV that exports `handle_params/3` outside a router live route,
    # which would block embedding via `live_render`.
    case Projects.get_project_with_assignee(id) do
      nil ->
        {:ok,
         socket
         |> assign(not_found_assigns())
         |> WebHelpers.close_refused(gettext("Project not found."), Paths.projects())}

      project ->
        # The :view gate. It was missing: this page relied on the admin
        # ROUTE being unreachable without the projects permission, which
        # held only while that permission also meant "administer every
        # project". Now a role can reach the module while belonging to
        # nothing, and group grants can let someone in, so the page has
        # to answer the question itself. It is also the root LV of every
        # embed, where core's admin on_mount never runs at all.
        #
        # Templates are exempt: they are library objects with no
        # membership rows, so gating them on :view would lock everyone
        # out. They stay behind the route's module permission as before.
        #
        # A refusal is deliberately shaped exactly like "not found" —
        # existence is itself information.
        if WebHelpers.template_or_viewable?(project, socket.assigns[:phoenix_kit_current_scope]) do
          if connected?(socket) do
            # Per-project topic covers assignment/dependency events for this
            # project; the tasks topic covers library-level task renames so
            # the visible assignment rows don't go stale.
            ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(project.uuid))
            ProjectsPubSub.subscribe(ProjectsPubSub.topic_tasks())
            subscribe_held_done(Activity.actor_uuid(socket))
          end

          is_template = project.is_template

          lang = L10n.current_content_lang()

          wrapper_class = Map.get(session, "wrapper_class", @default_wrapper_class)

          # Which tab the page opens on, straight from the route's live_action
          # (`/:id/gantt` → `:gantt`, everything else → `:list`). Server-side
          # so a direct/bookmarked `/gantt` load renders the gantt before any JS.
          # Templates have no tabs/gantt (both are `not @is_template`), so a template
          # uuid reached via the `/:id/gantt` route falls back to the list —
          # otherwise both the list and the gantt would render hidden (blank page).
          # The hub gate map (@fx): tasks extension + per-project feature
          # flags, one resolved lookup for every render/event guard below.
          # Rebuilt on :project_features_changed / :project_modules_changed.
          # @fx_files is the second built-in extension's gate (its surface is
          # its own page — only the menu link renders here).
          fx = Features.gates(project)
          fx_files = Extensions.enabled?(project, "files")

          # Contributed extension tabs (the hub contract's `tabs`): rendered
          # as first-class view tabs via live_render with the embed-session
          # contract. Resolved once; recomputed on :project_modules_changed.
          ext_tabs =
            ext_tabs_for(project, is_template, socket.assigns[:phoenix_kit_current_scope])

          # Templates keep the Tasks pane alone — no Comments tab, whatever
          # the Discussions extension says.
          comments? =
            not is_template and comments_available?() and
              Extensions.enabled?(project, "discussions")

          active_tab =
            socket.assigns[:live_action]
            |> tab_for_action(Map.get(params, "tab"), is_template, ext_tabs)
            |> gate_tab(fx)
            |> gate_comments_tab(comment_tabs(comments?, fx))
            |> resolve_landing_tab(fx, ext_tabs, elem(comment_tabs(comments?, fx), 0))

          # Resolve the workflow-status list once (read-only — nothing is
          # provisioned or seeded here; an unset shared default simply yields
          # an empty list). `current_status` is derived from the same list so
          # we don't resolve twice.
          statuses_available = Statuses.available?()
          status_options = if statuses_available, do: Statuses.statuses_for(project), else: []

          current_status =
            Enum.find(status_options, &(&1.slug == project.current_status_slug))

          socket =
            socket
            |> assign(
              page_title: Project.localized_name(project, lang),
              # Trail: "Admin Panel / Projects / <parents…> / <name>" (a
              # template: "… / Projects / Templates / <name>") — the
              # in-content back-link + h1 row is gone; the site header
              # carries both the name and the way back. The List/Board/
              # Timeline/Calendar tabs are views of this one place and never
              # appear in it (see `Web.Crumbs`).
              page_section: gettext("Projects"),
              page_section_path: Paths.projects(),
              page_crumbs:
                Keyword.fetch!(
                  Crumbs.above_project(project, socket.assigns[:phoenix_kit_current_scope]),
                  :page_crumbs
                ),
              # The status picker + ⋮ sit in that header too, beside the name.
              page_toolbar: {__MODULE__, :header_toolbar},
              statuses_available: statuses_available,
              status_options: status_options,
              current_status: current_status,
              project: project,
              fx: fx,
              fx_files: fx_files,
              ext_tabs: ext_tabs,
              ext_mounted: ext_initial_mounted(active_tab),
              # "Add to project…" re-mounts a tab with its add form open: a
              # count per tab id, part of the tab's `live_render` id.
              ext_intent: %{},
              health: Health.get(project),
              health_modal_open: false,
              is_template: is_template,
              wrapper_class: wrapper_class,
              # Tab state. The tab bar renders in every context now (only
              # templates stay list-only); `router_mounted?` is kept as an
              # informational flag a few comments key off. URL sync is ON here —
              # this is the standalone admin page, which owns a real `/gantt` URL
              # to deep-link; embeds default it off (see the embed mount clause).
              # The gantt/calendar are lazy-mounted: each only `live_render`s once
              # its tab is first opened, then stays mounted so its own state
              # (zoom/expand, month navigation) survives switching back.
              router_mounted?: true,
              tab_url_sync?: true,
              active_tab: active_tab,
              gantt_mounted?: active_tab == :gantt,
              calendar_mounted?: active_tab == :calendar,
              history_mounted?: active_tab == :history,
              editing_duration_uuid: nil,
              start_modal_open: false,
              start_form: to_form(%{"start_at" => default_start_at_local()}),
              side_panel: side_panel_pref(socket),
              # Availability ∧ the per-project "discussions" bridge toggle.
              comments_enabled: comments?,
              # The two comment tabs, each its own switch (the boss,
              # 2026-10-30): the project's own thread, and every comment on
              # its tasks in one list.
              project_thread?: elem(comment_tabs(comments?, fx), 0),
              all_comments?: elem(comment_tabs(comments?, fx), 1),
              all_comments: [],
              all_comments_task: "",
              all_comments_project?: false,
              # The task view the Tasks top tab reopens (the last one shown).
              task_view: (top_tab_of(active_tab) == :tasks && active_tab) || :list,
              project_comment_count: 0,
              assignment_comment_counts: %{},
              assignment_note_counts: %{},
              # Skeleton defaults overwritten by the load_* helpers below;
              # they keep the assigns coherent if either helper short-circuits.
              assignments: [],
              deps_by_assignment: %{},
              link_pairs: [],
              linked_uuids: MapSet.new(),
              held_by: %{},
              total_tasks: 0,
              done_tasks: 0,
              progress_pct: 0,
              schedule: nil,
              # Sub-project UI state (V127). `expanded_subprojects` holds the
              # linking-assignment uuids whose child task list is revealed;
              # `subproject_*` maps are keyed by linking-assignment uuid and
              # filled lazily (summaries in load_assignments, child tasks on
              # first expand).
              expanded_subprojects: MapSet.new(),
              # In a route the running blocks unfold when their turn comes
              # (`load_blocks/2`), except those the person has folded or
              # unfolded.
              folded_by_hand: MapSet.new(),
              running_blocks: MapSet.new(),
              heard_blocks: MapSet.new(),
              page_order: nil,
              list_status: "active",
              list_sort: :position,
              list_controls: ListControls.read(),
              list_controls?: false,
              pending_reviews: [],
              review_details: %{},
              review_open?: false,
              review_selected: nil,
              subproject_summaries: %{},
              subproject_child_tasks: %{},
              # The rows' conditions (`load_checks/4`) and the rows whose list is open.
              floor_moves: true,
              locked_blocks: %{},
              strict_projects: MapSet.new(),
              held_done: MapSet.new(),
              held_rows: [],
              held_watch: nil,
              said: nil,
              quick_projects: MapSet.new(),
              rights: :all,
              assignee_only: false,
              check_view: %{rows: %{}, names: %{}, closed: MapSet.new(), tickable: MapSet.new()},
              checks_open: MapSet.new(),
              checks_toggled: %{},
              # Whether a block may be inserted here (the button), and the
              # window while it is open (`Web.InsertBlock`).
              block_allowed?: false,
              insert_block: nil,
              # What holds the next step of a row back, said in advance
              # (`Web.GateHints`).
              gate_hints: GateHints.empty(),
              movable: MapSet.new(),
              move_locks: %{},
              # Work-ledger state (Step 10): totals strip + per-task logged
              # chips, filled by load_ledger/1 below (nil/empty when the
              # `ledger` flag is off). `log_time_uuid` scopes the modal to a
              # task; nil logs against the project overall.
              ledger_totals: nil,
              ledger_minutes: %{},
              ledger_tokens: %{},
              log_time_open: false,
              log_time_uuid: nil,
              reopen_uuid: nil,
              reopen_task: nil,
              reopen_to: "todo",
              next_up: nil,
              assignment_labels: %{},
              invoice_ready?: false,
              invoices_menu?: false,
              invoices_open: false,
              invoices_rows: [],
              invoice_confirm: nil
            )
            |> WebHelpers.attach_open_embed_hook()
            |> WebHelpers.comment_boxes([
              "side-panel-comments-#{project.uuid}",
              "comments-tab-project-#{project.uuid}"
            ])
            |> ViewGuard.attach(&WebHelpers.refuse_view/1)

          {:ok,
           socket
           |> assign_comment_right()
           |> load_assignments()
           |> load_comment_counts()
           |> load_ledger()
           |> load_labels()
           |> focus_task(Map.get(params, "task"))
           |> assign(:focus_task_tab, task_tab(Map.get(params, "task_tab")))
           |> ask_system_checks()}
        else
          {:ok,
           socket
           |> assign(not_found_assigns())
           |> WebHelpers.close_refused(gettext("Project not found."), Paths.projects())}
        end
    end
  end

  # The page asks the system's conditions of this project and the projects
  # under it in the background (`SystemChecks.refresh/2`, a question at most
  # every 20 s per condition); what it ticks reaches the page through
  # `:assignment_updated`. Not for a template, not with the tasks switched
  # off, and not when no check is switched on (then nothing is started).
  defp ask_system_checks(socket) do
    %{project: project, is_template: template?, fx: fx} = socket.assigns

    if connected?(socket) and not template? and fx[:tasks] != false and
         SystemChecks.worth_asking?() do
      start_async(socket, :system_checks, fn ->
        SystemChecks.refresh(Projects.subtree_uuids([project.uuid]), max_age: 20_000)
      end)
    else
      socket
    end
  end

  @impl true
  def handle_async(:system_checks, {:ok, _result}, socket), do: {:noreply, socket}

  def handle_async(:system_checks, {:exit, reason}, socket) do
    Logger.warning(
      "[Projects.ProjectShowLive] asking the system's checks failed: #{inspect(reason)}"
    )

    {:noreply, socket}
  end

  # `?task=<uuid or ACME-42>` (what a link to a task carries, see `Paths.task/2`):
  # the row is ringed, the lens widens if it was hiding the row, the URL's
  # `#task-<uuid>` scrolls to it, and the page's drawer opens the task
  # (`popup_open/1`). A task of a block under this project is shown in place
  # (`focus_nested/2`); any other uuid is ignored.
  defp focus_task(%{assigns: %{project: %Project{}}} = socket, ref) when is_binary(ref) do
    case find_task(socket.assigns.assignments, ref, socket.assigns.project) do
      nil ->
        focus_nested(socket, ref)

      a ->
        socket |> assign(focus_task: a.uuid) |> reveal_row(a)
    end
  end

  defp focus_task(socket, _uuid), do: socket

  # The lens widens if it was hiding the row.
  defp reveal_row(socket, %{uuid: uuid}) do
    if Enum.any?(socket.assigns.visible_assignments, &(&1.uuid == uuid)),
      do: socket,
      else: socket |> assign(list_status: "all") |> apply_list_lens()
  end

  # Reveals a block's tasks under its row (`toggle_subproject`, `focus_nested/2`).
  defp expand_subproject(socket, %{uuid: uuid, child_project_uuid: child_uuid}) do
    child_tasks = Projects.list_assignments(child_uuid)

    # Merge the child's dependencies so the inset child tasks' badges
    # render (they read `@deps_by_assignment`, keyed by assignment uuid).
    child_deps =
      child_uuid
      |> Projects.list_all_dependencies()
      |> Enum.group_by(& &1.assignment_uuid)

    deps_by_assignment = Map.merge(socket.assigns.deps_by_assignment, child_deps)

    # load_ledger last: the newly revealed child tasks' logged-time
    # chips read `@ledger_minutes`, which keys off the displayed set.
    socket
    |> assign(
      expanded_subprojects: MapSet.put(socket.assigns.expanded_subprojects, uuid),
      subproject_child_tasks: Map.put(socket.assigns.subproject_child_tasks, uuid, child_tasks),
      deps_by_assignment: deps_by_assignment,
      link_pairs: link_pairs(deps_by_assignment),
      linked_uuids: linked_uuids(deps_by_assignment),
      held_by:
        Map.merge(
          socket.assigns[:held_by] || %{},
          held_by(child_tasks, Map.merge(socket.assigns.deps_by_assignment, child_deps))
        )
    )
    |> hear_blocks()
    |> load_roles()
    |> load_movable()
    |> load_checks()
    |> load_order()
    |> load_open_checks()
    |> load_floor_moves()
    |> load_quick_done()
    |> load_ledger()
  end

  # A task of a block under this page: the row that leads to it is unfolded
  # and the task's row ringed there, or, deeper down, the line of the next
  # block on the way. Not `focus_task`: the task window stays shut.
  defp focus_nested(socket, ref) do
    with %Assignment{} = a <- Projects.get_assignment(ref),
         chain = Enum.map(Projects.parent_chain(a.project_uuid), & &1.uuid) ++ [a.project_uuid],
         [_page, child | below] <-
           Enum.drop_while(chain, &(&1 != socket.assigns.project.uuid)),
         %Assignment{} = link <-
           Enum.find(socket.assigns.assignments, &(&1.child_project_uuid == child)) do
      socket = if expanded?(socket, link), do: socket, else: expand_subproject(socket, link)
      rows = Map.get(socket.assigns.subproject_child_tasks, link.uuid, [])

      target =
        case below do
          [] -> Enum.find(rows, &(&1.uuid == a.uuid))
          [next | _] -> Enum.find(rows, &(&1.child_project_uuid == next))
        end

      if target,
        do: socket |> assign(focus_nested: target.uuid) |> reveal_row(link),
        else: socket
    else
      _ -> socket
    end
  end

  # The blocks whose steps the page holds: the ones open in the list, and the
  # running ones, whose steps are the board's cards however the list is folded.
  defp loaded_blocks(%{expanded_subprojects: open, running_blocks: running, fx: fx}),
    do: if(fx[:view_board], do: MapSet.union(open, running), else: open)

  # While a block is open the page listens on its own topic: a rename, a
  # deadline or an assignee changed there (its own page, the API) reaches
  # only that topic, and the inset stayed stale.
  defp hear_blocks(socket) do
    %{assignments: rows, heard_blocks: heard} = socket.assigns
    open = loaded_blocks(socket.assigns)

    if connected?(socket) do
      now =
        for %{child_project_uuid: child, uuid: uuid} when is_binary(child) <- rows,
            MapSet.member?(open, uuid),
            into: MapSet.new(),
            do: child

      for child <- MapSet.difference(now, heard),
          do: ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(child))

      for child <- MapSet.difference(heard, now),
          do: ProjectsPubSub.unsubscribe(ProjectsPubSub.topic_project(child))

      assign(socket, heard_blocks: now)
    else
      socket
    end
  end

  defp expanded?(socket, link),
    do: MapSet.member?(socket.assigns.expanded_subprojects, link.uuid)

  # By uuid, or by ref (`ACME-42`) when the key is this project's — its
  # current one or one it was renamed from.
  defp find_task(assignments, ref, project) do
    case Refs.parse(ref) do
      {:uuid, uuid} ->
        Enum.find(assignments, &(&1.uuid == uuid))

      {:task, key, number} ->
        if key == project.key or key in Projects.former_keys(project),
          do: Enum.find(assignments, &(&1.number == number))

      _ ->
        nil
    end
  end

  # What the drawer opens with when the page was reached through a link to
  # a task: the task's view, as the row's title opens it.
  # `?task_tab=` opens the task on that section: a note's notice links to
  # the AI notes, where the note is (a link to the task alone opened the
  # discussion, with nothing there to scroll to).
  defp popup_open(%{focus_task: uuid, project: project} = assigns) when is_binary(uuid) do
    session = view_session(%{project_uuid: project.uuid, uuid: uuid})

    %{
      "lv" => Atom.to_string(PhoenixKitProjects.Web.AssignmentViewLive),
      "session" =>
        if(assigns[:focus_task_tab],
          do: Map.put(session, "tab", assigns.focus_task_tab),
          else: session
        )
    }
  end

  defp popup_open(_assigns), do: nil

  defp task_tab(tab) when tab in ["comments", "history", "notes"], do: tab
  defp task_tab(_), do: nil

  # The session the task view opens with from this page: it says this page
  # runs the view's next step (its `:intent`s, `subscribe_intents/1`), so
  # the view sends them here instead of linking to the project page. For a row
  # of a block the page puts itself in as the window opens
  # (`WebHelpers.handle_open_embed/3`).
  @doc false
  def view_session(%{project_uuid: project_uuid, uuid: uuid}),
    do: %{"project_id" => project_uuid, "id" => uuid, "step_intents" => project_uuid}

  # The assigns a mount needs to render nothing and redirect. Shared by the
  # missing-project branch and the refused-:view branch so the two stay
  # byte-identical — a refusal that renders differently from a 404 tells
  # the caller the project exists.
  defp not_found_assigns do
    [
      page_title: "",
      project: %Project{},
      fx: Features.default_gates(),
      fx_files: true,
      ext_tabs: [],
      add_tabs: [],
      ext_mounted: MapSet.new(),
      ext_intent: %{},
      health: nil,
      health_modal_open: false,
      # A refused page renders its reason alone; these are for the rest of
      # the mount.
      pending_reviews: [],
      review_details: %{},
      review_open?: false,
      review_selected: nil,
      list_status: "active",
      list_sort: :position,
      list_controls: ListControls.read(),
      list_controls?: false,
      outline_style: :cards,
      outline_draft: nil,
      outline_depths: %{},
      outline_counts: %{},
      outline_parents: MapSet.new(),
      outline_held: [],
      outline_lines: [],
      outline_can: %{edit: false, delete: false, tick: false, nest: false},
      rights: :all,
      assignee_only: false,
      locked_blocks: %{},
      strict_projects: MapSet.new(),
      held_done: MapSet.new(),
      held_rows: [],
      held_watch: nil,
      said: nil,
      quick_projects: MapSet.new(),
      outline_fx: nil,
      outline_dom_id: "pkp-outline",
      is_template: false,
      wrapper_class: @default_wrapper_class,
      router_mounted?: false,
      # Must be assigned: the tab bar now renders on `not @is_template`
      # (true here), so the render reads `@tab_url_sync?`. Router-mount
      # context → true (matches the success branch); the embedded wrapper
      # overrides it to the session value when this path is reached via an
      # off-router mount with an unknown id.
      tab_url_sync?: true,
      active_tab: :list,
      gantt_mounted?: false,
      calendar_mounted?: false,
      history_mounted?: false,
      assignments: [],
      deps_by_assignment: %{},
      link_pairs: [],
      linked_uuids: MapSet.new(),
      held_by: %{},
      total_tasks: 0,
      done_tasks: 0,
      progress_pct: 0,
      schedule: nil,
      editing_duration_uuid: nil,
      start_modal_open: false,
      start_form: to_form(%{"start_at" => default_start_at_local()}),
      side_panel: %{},
      comments_enabled: false,
      may_comment?: false,
      project_thread?: false,
      all_comments?: false,
      all_comments: [],
      all_comments_task: "",
      all_comments_project?: false,
      task_view: :list,
      project_comment_count: 0,
      assignment_comment_counts: %{},
      assignment_note_counts: %{},
      statuses_available: false,
      current_status: nil,
      status_options: [],
      expanded_subprojects: MapSet.new(),
      folded_by_hand: MapSet.new(),
      running_blocks: MapSet.new(),
      heard_blocks: MapSet.new(),
      page_order: nil,
      subproject_summaries: %{},
      subproject_child_tasks: %{},
      floor_moves: true,
      check_view: %{rows: %{}, names: %{}, closed: MapSet.new(), tickable: MapSet.new()},
      checks_open: MapSet.new(),
      checks_toggled: %{},
      block_allowed?: false,
      insert_block: nil,
      gate_hints: GateHints.empty(),
      movable: MapSet.new(),
      move_locks: %{},
      ledger_totals: nil,
      ledger_minutes: %{},
      ledger_tokens: %{},
      log_time_open: false,
      log_time_uuid: nil,
      reopen_uuid: nil,
      reopen_task: nil,
      reopen_to: "todo",
      next_up: nil,
      assignment_labels: %{},
      invoice_ready?: false,
      invoices_menu?: false,
      invoices_open: false,
      invoices_rows: [],
      invoice_confirm: nil
    ]
  end

  # ── PubSub reactivity ─────────────────────────────────────────
  # Catch-all handle_info avoids crashes on unexpected messages.
  #
  # `:view` is asked again before the page is loaded again (`reload/2`): the
  # mount's answer does not outlive the seat it was given for.

  # Refused while it was open: the seal stops events, not messages. Only what
  # this project says about its seats, its switches and who is on its tasks is
  # looked at. No uuid: refused at mount, which is final.
  @impl true
  def handle_info(
        {:projects, event, _payload},
        %{assigns: %{refused?: true, project: %Project{uuid: uuid}}} = socket
      )
      when is_binary(uuid) and
             event in [
               :project_members_changed,
               :project_grants_changed,
               :project_updated,
               :project_features_changed,
               :project_modules_changed,
               :assignment_created,
               :assignment_updated
             ] do
    drain_list_changes()

    case Projects.get_project_with_assignee(uuid) do
      nil -> {:noreply, socket}
      project -> socket |> assign(project: project) |> reload(&reopen/1)
    end
  end

  def handle_info(_msg, %{assigns: %{refused?: true}} = socket), do: {:noreply, socket}

  def handle_info({:projects, event, _payload}, socket)
      when event in [
             :assignment_created,
             :assignment_updated,
             :assignment_deleted,
             :assignment_reordered,
             :dependency_added,
             :dependency_removed
           ] do
    drain_list_changes()
    reload(socket, &(&1 |> load_assignments() |> load_labels()))
  end

  # Task renames arrive on the site-wide tasks topic — every rename of any
  # task anywhere, typed-list syncs included. Reload only when a row this
  # page shows (its own or an expanded sub-project's) uses that task;
  # otherwise every open project page reloaded on every keystroke-pause of
  # anyone's typed list.
  def handle_info({:projects, event, %{uuid: task_uuid}}, socket)
      when event in [:task_updated, :task_deleted] do
    if shows_task?(socket, task_uuid),
      do: reload(socket, &(&1 |> load_assignments() |> load_labels())),
      else: {:noreply, socket}
  end

  # Who may do what here changed (a member added, removed or re-roled, a
  # group grant set or revoked). The rights the page holds — the typed
  # list's, the comment boxes' — are recomputed from the live scope.
  def handle_info({:projects, event, _payload}, socket)
      when event in [:project_members_changed, :project_grants_changed] do
    reload(socket, &(&1 |> assign_comment_right() |> load_assignments()))
  end

  def handle_info({:projects, event, _payload}, socket)
      when event in [
             :project_updated,
             :project_completed,
             :project_reopened,
             :project_started,
             :project_status_changed,
             :project_archived,
             :project_unarchived
           ] do
    # Must re-preload the assignee: the render derefs @project.assigned_person.user
    # (assignee_label/1), so a plain get_project/1 here leaves it NotLoaded and the
    # re-render crashes when the project has an assignee.
    case Projects.get_project_with_assignee(socket.assigns.project.uuid) do
      nil ->
        {:noreply, socket}

      p ->
        socket
        |> assign(project: p)
        |> reload(&(&1 |> load_project_state() |> load_assignments()))
    end
  end

  def handle_info({:projects, event, _payload}, socket)
      when event in [:project_features_changed, :project_modules_changed] do
    # The Modules & Features panel (this session or any other) changed the
    # hub configuration — rebuild the gate map and re-gate the active tab
    # (a live view_timeline/view_calendar turn-off must not leave the user
    # parked on a tab that no longer exists).
    # RELOAD the project first: flags live in settings["features"], and
    # resolving them from the in-memory struct reads the PRE-toggle map —
    # the dispatcher would keep accepting gated mutations on every open
    # page forever (panel R3-1, Grok). Extension enablement re-queries by
    # uuid either way; the flags need the fresh row.
    project =
      Projects.get_project_with_assignee(socket.assigns.project.uuid) ||
        socket.assigns.project

    fx = Features.gates(project)

    ext_tabs =
      ext_tabs_for(
        project,
        socket.assigns.is_template,
        socket.assigns[:phoenix_kit_current_scope]
      )

    # Re-gate the active tab: a gated-off view, an extension tab whose
    # extension was just disabled or a Comments tab that just lost
    # Discussions all fall to the landing tab — which, with tasks off, is
    # the first thing still on (never a pane the project no longer has).
    comments? =
      not socket.assigns.is_template and comments_available?() and
        Extensions.enabled?(project, "discussions")

    {thread?, all?} = comment_tabs(comments?, fx)

    active =
      case gate_tab(socket.assigns.active_tab, fx) do
        "ext:" <> _ = id -> if Enum.any?(ext_tabs, &(&1.id == id)), do: id, else: :list
        tab -> gate_comments_tab(tab, {thread?, all?})
      end
      |> resolve_landing_tab(fx, ext_tabs, thread?)

    socket =
      socket
      |> assign(
        project: project,
        fx: fx,
        fx_files: Extensions.enabled?(project, "files"),
        ext_tabs: ext_tabs,
        # A tab switched off forgets its "Add to project…" pick: switched on
        # again it mounts plain, never with the form it once opened.
        ext_intent: Map.take(socket.assigns.ext_intent, Enum.map(ext_tabs, & &1.id)),
        comments_enabled: comments?,
        project_thread?: thread?,
        all_comments?: all?
      )
      |> activate_tab(active)

    # Ledger visibility follows the flag: flipping it on mid-session must
    # populate the totals; flipping it off clears them. The rows, the typed
    # list's face and the labels read the gates too (`outline_fx`), so they
    # are rebuilt from the new map rather than left showing the old one.
    reload(socket, &(&1 |> load_ledger() |> load_assignments() |> load_labels()))
  end

  # Only THIS project's deletion leaves the page. An open sub-project's
  # topic (the inset listens on it) announces its own: a row to redraw.
  def handle_info(
        {:projects, :project_deleted, %{uuid: uuid}},
        %{assigns: %{project: %{uuid: own}}} = socket
      )
      when uuid != own do
    reload(socket, &load_assignments/1)
  end

  def handle_info({:projects, :project_deleted, _payload}, socket) do
    {:noreply,
     socket
     |> put_flash(:info, gettext("This project was deleted."))
     |> WebHelpers.close_or_navigate(Paths.projects())}
  end

  # `CommentsComponent` notifies its parent LV after every create /
  # delete so the button badges can refresh without an extra round
  # trip. We reload the full count map regardless of which resource
  # changed — both project and assignment counts cost a single
  # query each, and the message carries an `action` (`:created |
  # :deleted`) that we don't need to discriminate on here.
  # A comment added or removed anywhere in this project (the task popup is
  # another LiveView: its component tells the popup, not this page): the
  # rows' comment counts follow.
  def handle_info({:projects, event, _payload}, socket)
      when event in [:comment_added, :comment_deleted] do
    reload(socket, &load_comment_counts/1)
  end

  def handle_info({:comments_updated, _payload}, socket) do
    reload(socket, fn socket ->
      socket = load_comment_counts(socket)

      if socket.assigns[:active_tab] == :all_comments, do: load_all_comments(socket), else: socket
    end)
  end

  # Ledger writes — this session's or anyone's (the AI attribution seam
  # records through the same context) — refresh the effort totals.
  def handle_info({:projects, :work_logged, _payload}, socket) do
    reload(socket, &load_ledger/1)
  end

  def handle_info({:projects, :project_labels_changed, _payload}, socket) do
    reload(socket, &load_labels/1)
  end

  # Announced for consumers outside the page; its own reloads follow
  # `:assignment_updated` / `:assignment_reordered`.
  def handle_info({:projects, :assignment_status_changed, _payload}, socket),
    do: {:noreply, socket}

  # What became of a Done of this viewer's (`QuickDone`), pressed here or on
  # another page of theirs: said on the pages of its project and those above.
  def handle_info({:projects, :quick_done, %{uuid: uuid} = payload}, socket) do
    case payload do
      %{event: :written, outcome: outcome} ->
        shown? = shows_row?(socket, uuid) or rows_below(socket, [uuid]) != []
        drain_list_changes()

        reload(socket, fn socket ->
          socket = load_assignments(socket)
          if shown?, do: held_outcome(socket, uuid, outcome), else: socket
        end)

      _ ->
        {:noreply, load_quick_done(socket)}
    end
  end

  # What held them is gone, and the Dones with it: the rows go back.
  def handle_info({:DOWN, ref, :process, _, _}, %{assigns: %{held_watch: ref}} = socket)
      when is_reference(ref),
      do: {:noreply, socket |> assign(held_watch: nil) |> load_quick_done()}

  # A step asked for by the task view in the drawer: run as this page's own
  # event, through the same feature gate and permission check as a click.
  # Only this page's viewer's own click (`WebHelpers.emit_intent/3`): a
  # host topic shared by everyone who has the record open reaches every
  # viewer's page, which would otherwise each run it under its own name.
  # And only of a window this page opened: the page of a sub-project may be
  # open over this one, on the same topic, and the same page in another tab.
  def handle_info({:projects, :intent, %{event: event, uuid: uuid} = intent}, socket)
      when event in ~w(ask_ready complete start_task ask_reopen reopen make_idle) and
             is_binary(uuid) do
    if Map.get(intent, :user_uuid) == Activity.actor_uuid(socket) and
         WebHelpers.for_host?(intent, socket.assigns[:embed_host_ref]) and
         Map.get(intent, :page) in [nil, socket.assigns.project.uuid] do
      case handle_event(event, %{"uuid" => uuid, "to" => intent[:to]}, socket) do
        {:noreply, socket} -> {:noreply, socket}
        {:reply, _reply, socket} -> {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # A picker of the "next up" dialog changed (the people to tell). Taken
  # only while that dialog is open and the picker is one of its own; an
  # addition (someone not there by default, who will be assigned) needs the
  # right to assign, asked again now — a crafted change is ignored.
  def handle_info(
        {PeoplePicker, id, {:changed, keys}},
        %{assigns: %{next_up: %{} = next_up}} = socket
      )
      when is_binary(id) and is_list(keys) do
    change_next_up_picker(socket, next_up, id, keys)
  end

  def handle_info({PeoplePicker, _id, _msg}, socket), do: {:noreply, socket}

  # A person `@`-tagged in a next-up comment is someone to tell (Max,
  # 2026-11-27: "when I tag a person in the comment they should show up in
  # the tagged list"): added to that list through the picker's own path
  # (the right to assign asked, tags refreshed), and taken off again when
  # the tag is, if the tag is what put them there. Only people with a staff
  # record (an account without one asks before one is made), never the
  # viewer.
  def handle_info(
        {:leaf_changed, %{editor_id: "pkp-dialog-" <> editor, markdown: markdown}},
        %{assigns: %{next_up: %{} = next_up}} = socket
      )
      when is_binary(markdown) do
    case dialog_picker(next_up, editor) do
      nil ->
        {:noreply, socket}

      {picker, current} ->
        now = mentioned_person_keys(markdown, Activity.actor_uuid(socket))
        # Only what a tag ADDED is the tag's to take off: someone already on
        # the list (its default people, a hand-added one) stays when the tag
        # goes (vibe, 2026-11-27: an assignee tagged and untagged was taken
        # off, and so not told).
        added = mentioned_keys(next_up, picker)
        dropped = added -- now
        # Only a tag that is NEW since the last edit adds: someone taken off
        # the list by hand while still tagged stays off as the comment goes on
        # being typed. Only where the list itself takes additions: the
        # picker's own rule (the right to assign, and never a sub-project's
        # row; codex, 2026-11-27).
        seen = next_up |> Map.get(:mention_seen, %{}) |> Map.get(picker, [])

        new =
          if dialog_adds?(socket, next_up, editor), do: (now -- seen) -- current, else: []

        keys = (current -- dropped) ++ new
        kept = Enum.filter((added -- dropped) ++ new, &(&1 in keys))

        next_up =
          next_up
          |> Map.update(:mention_keys, %{picker => kept}, &Map.put(&1, picker, kept))
          |> Map.update(:mention_seen, %{picker => now}, &Map.put(&1, picker, now))

        socket = assign(socket, next_up: next_up)

        if keys != current do
          Phoenix.LiveView.send_update(PeoplePicker, id: picker, selected: keys)
          change_next_up_picker(socket, next_up, picker, keys)
        else
          {:noreply, socket}
        end
    end
  end

  # `@` and `#` in the page's own dialog editors (the reopen reason, the
  # next-up comments); the comments component's editors are its own.
  def handle_info({:leaf_suggest, %{editor_id: "pkp-dialog-" <> _}} = msg, socket),
    do:
      {:noreply,
       DescriptionEditor.suggest(socket, msg, %{"project" => socket.assigns.project.uuid})}

  def handle_info(msg, socket) do
    Logger.debug("[ProjectShowLive] unexpected handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  defp reload(socket, load),
    do: {:noreply, WebHelpers.while_viewable(socket, socket.assigns.project, load)}

  defp load_project_state(socket) do
    socket
    |> assign(health: Health.get(socket.assigns.project))
    |> refresh_status_state()
    |> assign_comment_right()
  end

  # The right is back. Nothing was followed meanwhile, so all of it is read:
  # the list first, which the time log and "All comments" are read for.
  defp reopen(socket) do
    socket = socket |> load_project_state() |> load_assignments()
    {:noreply, socket} = handle_info({:projects, :project_features_changed, %{}}, socket)

    load_comment_counts(socket)
  end

  # A picked account (`{"user", uuid}`) becomes its staff person here, once
  # the right to assign is asked (`AssigneeField.resolve_accounts/2`), so
  # the confirm can assign it like anyone else. The defaults stay as they
  # are: telling the creator's own account makes no staff record. An
  # account that cannot be made one drops out, with the flash it gives.
  defp resolve_added_accounts(keys, defaults, socket) do
    socket = assign(socket, :assignee_source, "next_up_dialog")

    {resolved, socket} =
      Enum.reduce(keys, {[], socket}, fn
        {"user", _} = key, {acc, sock} ->
          if key in defaults do
            {[key | acc], sock}
          else
            {people, sock} = AssigneeField.resolve_accounts([key], sock)
            {Enum.reverse(people, acc), sock}
          end

        key, {acc, sock} ->
          {[key | acc], sock}
      end)

    {resolved |> Enum.reverse() |> Enum.uniq(), socket}
  end

  # Does a row on this page (its own, or an expanded sub-project's inset
  # task) use this library/one-off task?
  defp shows_task?(socket, task_uuid) do
    rows =
      (socket.assigns[:assignments] || []) ++
        Enum.flat_map(Map.values(socket.assigns[:subproject_child_tasks] || %{}), & &1)

    Enum.any?(rows, &(&1.task_uuid == task_uuid))
  end

  defp shows_row?(socket, uuid),
    do:
      Enum.any?(socket.assigns[:assignments] || [], &(&1.uuid == uuid)) or
        displayed_child_task?(socket, uuid)

  # The project's "who may comment" floor (`:comment`, overridable) for the
  # web comment boxes on this page — the Comments tab and the task drawer.
  # The comments component has no permission hook of its own: handed a nil
  # user it renders the thread read-only and refuses its write events, which
  # is what someone below the floor gets. Recomputed when membership or the
  # project changes (the API enforces the same floor).
  defp assign_comment_right(socket) do
    may? =
      Authz.can?(
        socket.assigns[:phoenix_kit_current_scope],
        socket.assigns.project,
        :comment
      )

    assign(socket, may_comment?: may?)
  end

  defp comment_user(assigns),
    do: if(assigns[:may_comment?], do: assigns[:phoenix_kit_current_user])

  # The FULL set stays on the socket: kanban, gantt and calendar all read
  # `@assignments` and every one of them needs the whole project. The list
  # tab reads `@visible_assignments`, which is this set through the current
  # lens — so filtering the list can never quietly shrink the other three.
  defp load_assignments(socket) do
    project_uuid = socket.assigns.project.uuid
    assignments = Projects.list_assignments(project_uuid)
    socket = load_blocks(socket, assignments)
    expanded = loaded_blocks(socket.assigns)

    expanded_subs =
      Enum.filter(
        assignments,
        &(Assignment.subproject?(&1) and MapSet.member?(expanded, &1.uuid))
      )

    # Parent deps PLUS deps for every expanded child project — the inset child
    # tasks render through the same `<.task_body>`, which reads
    # `deps_by_assignment` keyed by the (globally-unique) assignment uuid. Load
    # parent-only and a child task's dependency badges never render.
    deps_by_assignment =
      [project_uuid | Enum.map(expanded_subs, & &1.child_project_uuid)]
      |> Projects.list_all_dependencies()
      |> Enum.group_by(& &1.assignment_uuid)

    # A task with subtasks is the sum of them, so the project counts the
    # rows with nothing under them (`Outline.leaves/1`).
    leaves = Outline.leaves(assignments)
    total = length(leaves)
    done = Enum.count(leaves, &(&1.status == "done"))
    # Rollup is the average of all assignments' `progress_pct` values
    # — a half-finished task contributes 50%, not 0%. Auto-completion
    # (`recompute_project_completion/1`) stays binary: a project only
    # auto-flags as completed when every assignment is `status: "done"`,
    # not when the rollup happens to hit 100% by other means.
    progress_sum = Enum.reduce(leaves, 0, &(&1.progress_pct + &2))
    # Sub-project rollup display data (V127): one batched summary query over
    # all embedded child projects, keyed by the linking-assignment uuid so the
    # row can show the child's task count + progress. Expanded rows also get a
    # refreshed child task list so a change in the child reflects immediately.
    subproject_summaries = load_subproject_summaries(assignments)
    schedule = Schedule.of(socket.assigns.project, assignments, blocks: subproject_summaries)

    # One read for every expanded child's own rows (it was one per child,
    # on every refresh); what is nested under them is not shown here.
    child_assignments =
      Projects.assignments_by_project(Enum.map(expanded_subs, & &1.child_project_uuid),
        depth: 1
      )

    subproject_child_tasks =
      Map.new(expanded_subs, fn a ->
        {a.uuid, Map.get(child_assignments, a.child_project_uuid, [])}
      end)

    # Mirror `Projects.project_summaries/1`: an EMPTY sub-project (its child has
    # no assignments of its own yet) is neutral in the progress average — keep
    # it in `total` for the task-count display but drop it from the progress
    # denominator so it doesn't drag the project's % down before it holds any
    # work. Without this the header % here and the dashboard card disagree.
    empty_subs =
      Enum.count(leaves, fn a ->
        Assignment.subproject?(a) and empty_subproject?(Map.get(subproject_summaries, a.uuid))
      end)

    progress_total = max(total - empty_subs, 0)

    socket
    |> assign(
      assignments: assignments,
      deps_by_assignment: deps_by_assignment,
      # The connections the list's hover / trace hook draws (`PkpLinks`):
      # every [before, after] pair on the page, and the tasks that have one.
      link_pairs: link_pairs(deps_by_assignment),
      linked_uuids: linked_uuids(deps_by_assignment),
      held_by:
        held_by(
          assignments ++ Enum.flat_map(Map.values(subproject_child_tasks), & &1),
          deps_by_assignment
        ),
      total_tasks: total,
      done_tasks: done,
      progress_pct: if(progress_total > 0, do: round(progress_sum / progress_total), else: 0),
      schedule: schedule,
      subproject_summaries: subproject_summaries,
      subproject_child_tasks: subproject_child_tasks,
      # Who has each task, as faces (the boss, 2026-10-29) — one batched
      # read for the rows and the expanded children's, refreshed with them.
      assignee_faces:
        Assignees.faces(assignments ++ Enum.flat_map(Map.values(subproject_child_tasks), & &1)),
      # The pictures in the rows' descriptions, signed for this viewer in a
      # fixed number of reads per project shown — never a read per row.
      desc_image_urls:
        row_image_urls(
          assignments ++ Enum.flat_map(Map.values(subproject_child_tasks), & &1),
          socket.assigns[:phoenix_kit_current_scope]
        ),
      # A sub-project's assignee is its own project's.
      child_faces:
        assignments
        |> Enum.filter(&Assignment.subproject?/1)
        |> Enum.map(& &1.child_project)
        |> Enum.filter(&match?(%Project{}, &1))
        |> Assignees.faces(),
      below_counts:
        below_counts(assignments ++ Enum.flat_map(Map.values(subproject_child_tasks), & &1)),
      move_locks: load_move_locks(socket.assigns.project, assignments)
    )
    |> hear_blocks()
    |> load_roles()
    |> load_movable()
    |> load_checks()
    |> load_order()
    |> load_open_checks()
    |> load_floor_moves()
    |> load_block_right()
    |> load_quick_done()
    |> assign_pending_reviews(project_uuid)
    |> apply_list_lens()
    |> OutlineList.assign_outline()
  end

  # How many rows sit under each row, at any depth — they are deleted with
  # it (`Projects.delete_assignment/1`), which its delete question says.
  defp below_counts(rows) do
    by_parent = Enum.group_by(rows, & &1.parent_uuid)
    Map.new(rows, &{&1.uuid, count_below(by_parent, &1.uuid, 0)})
  end

  defp count_below(_by_parent, _uuid, depth) when depth > 100, do: 0

  defp count_below(by_parent, uuid, depth) do
    by_parent
    |> Map.get(uuid, [])
    |> Enum.reduce(0, fn child, n -> n + 1 + count_below(by_parent, child.uuid, depth + 1) end)
  end

  # ── The list lens ───────────────────────────────────────────────────
  #
  # Counts come from the FULL set and are always rendered, whatever the
  # lens hides. Hiding rows is not dishonest; hiding the number is. A dev
  # who opens a mature project and sees 47 active tasks beside a chip
  # reading "Done 900" understands the shape of it — which is precisely
  # what scrolling past 900 finished cards never told them.
  defp apply_list_lens(socket) do
    all = socket.assigns[:assignments] || []
    counts = assignment_counts(all)

    # The controls earn their row only when they can change what is on
    # screen (`ListControls`). Without them the list is the whole
    # project in manual order — the one arrangement drag-reordering
    # needs — whatever lens or sort a wider day may have left behind.
    # The typed list IS the whole project in its own order: there is nothing
    # for a lens or a sort to act on.
    text? = OutlineList.style(socket.assigns.project, socket.assigns.fx, all) == :text

    controls? =
      not text? and
        ListControls.show?(socket.assigns[:list_controls] || ListControls.read(), counts)

    status = if controls?, do: socket.assigns[:list_status] || "active", else: "all"
    sort = if controls?, do: socket.assigns[:list_sort] || :position, else: :position

    visible =
      all
      |> Enum.filter(&matches_status?(&1, status))
      |> sort_list(sort)

    assign(socket,
      visible_assignments: visible,
      assignment_counts: counts,
      list_controls?: controls?,
      # Dragging needs the MANUAL order on screen — under "Newest first" a
      # drop would mean nothing — but not the whole project: a drop made
      # under a lens is merged back into the full plan by
      # `merge_visible_order/2` (the visible rows take their new order in
      # the slots they already held; hidden rows keep theirs), so a
      # filtered list reorders like any list app's. The sequence rail is
      # the stricter one: it draws the schedule walk, and a slice of the
      # plan is not the walk — `list_whole?` keeps it to the All lens.
      list_manual?: sort == :position,
      list_whole?: status == "all"
    )
  end

  # A drag moves a row among its siblings and takes its subtasks along: the
  # dropped order sets each row's place among its own siblings, and the
  # outline is then written depth first from that (a subtask dropped above
  # its parent stays under it — nesting is Tab's job, not a drag's).
  defp keep_outline(order, assignments) do
    rank = order |> Enum.with_index() |> Map.new()

    assignments
    |> Enum.sort_by(&Map.get(rank, &1.uuid, 0))
    |> Outline.walk()
    |> Enum.map(fn {a, _depth} -> a.uuid end)
  end

  # A drop under a lens: the rows the user could see, in their new order,
  # folded back into the whole project's order. The visible rows keep the
  # SET of slots they occupied and take the new order within them; every
  # hidden row stays exactly where it was. A visible id the full order
  # does not know (a concurrent change) is dropped; the context's scope
  # check rejects anything that is not this project's anyway.
  defp merge_visible_order(full_ids, visible_new_order) do
    known = MapSet.new(full_ids)
    visible_new_order = Enum.filter(visible_new_order, &MapSet.member?(known, &1))
    visible_set = MapSet.new(visible_new_order)

    {merged, _rest} =
      Enum.map_reduce(full_ids, visible_new_order, fn id, queue ->
        if MapSet.member?(visible_set, id) do
          [next | rest] = queue
          {next, rest}
        else
          {id, queue}
        end
      end)

    merged
  end

  # Public submissions are requests nobody has agreed to yet: shown only to
  # whoever may accept or reject them (`:edit_tasks`, which both ask), never
  # to every viewer of the page.
  defp assign_pending_reviews(socket, project_uuid) do
    pending =
      if Authz.can?(
           socket.assigns[:phoenix_kit_current_scope],
           socket.assigns.project,
           :edit_tasks
         ),
         do: Projects.list_pending_reviews(project_uuid),
         else: []

    assign(socket,
      pending_reviews: pending,
      review_details: Portal.review_details_for(Enum.map(pending, & &1.uuid))
    )
  end

  defp review_detail(details, uuid),
    do: Map.get(details, uuid, %{images: [], submitted_by: nil})

  # Cards the board cannot place. `status` is validated on write, so these
  # are legacy or hand-edited rows — but filtering three known values meant
  # they appeared in NO column and vanished without a word.
  defp board_orphans(assignments),
    do: Enum.count(assignments, &(&1.status not in ["waiting", "todo", "in_progress", "done"]))

  # The board's cards: the top-level rows, and in place of a running block of
  # a route its own (a block with nothing in it stays a card).
  defp board_cards(%{assignments: rows, subproject_child_tasks: child_tasks} = assigns) do
    Enum.flat_map(Outline.roots(rows), fn row ->
      with true <- MapSet.member?(assigns.running_blocks, row.uuid),
           [_ | _] = steps <- Map.get(child_tasks, row.uuid) do
        Outline.roots(steps)
      else
        _ -> [row]
      end
    end)
  end

  # The column a card stands in: where the list says the row is.
  defp card_status(%{locked_blocks: locked, gate_hints: hints}, row) do
    case read_status(locked, row) do
      "waiting" -> "waiting"
      status -> GateHints.shown_status(gate_row(hints, row), status)
    end
  end

  # The board's columns. With the in-progress step off the middle column
  # goes — unless a row still sits there (legacy or flipped mid-flight),
  # so nothing ever disappears from the board.
  defp board_columns(fx, assignments) do
    middle? = fx.in_progress or Enum.any?(assignments, &(&1.status == "in_progress"))

    (~w(waiting todo) ++ if(middle?, do: ["in_progress"], else: []) ++ ["done"])
    |> Enum.map(&{&1, AssignmentStatusBadge.label(&1), AssignmentStatusBadge.column_class(&1)})
  end

  @doc """
  The page's identity controls — the workflow-status picker and the ⋮ menu
  (Edit, Members, Files, Activity, Set health, Archive). On the standalone
  admin page core renders this in the site header next to the project's
  name (`page_toolbar: {__MODULE__, :header_toolbar}`, the LiveView's own
  assigns, events land here as usual); an embed has no site header, so its
  body renders the same component under its h1. Never both — the form id
  is unique either way.
  """
  def header_toolbar(assigns) do
    ~H"""
        <%!-- The project's key, beside its name (the breadcrumb on the
             standalone page, the h1 in an embed). --%>
        <%!-- One height for everything on this line (the boss, 2026-11-02: a
             mix of sizes and weights): the select's, h-8, text-sm. --%>
        <.ref_chip :if={not @is_template} ref={@project.key} size="md" class="h-8 px-3 text-sm" />
        <%!-- Where the project belongs elsewhere (V26): the order a host
             app made it for, a client folder. A path is the host's own
             page, written as stored since it is not one of the kit's
             routes; either opens in a new tab, so the project stays open
             here. --%>
        <.project_link project={@project} embedded={assigns[:router_mounted?] != true} />
        <%!-- What full-width bars above the list used to say, as quiet
             items of this line (the boss, 2026-10-30): since when it runs,
             how it stands against its plan, a small Start for a project
             not yet started, and the time logged on it. --%>
        <%!-- Ongoing work says so beside its name (the panel, 2026-10-31:
             it was nowhere obvious that a project could be ongoing); the
             badge opens the project's popup, where the choice is. --%>
        <%!-- Off unless switched on (Settings → Header, the boss,
             2026-11-02: it is implied when there is no way to end it). --%>
        <.ongoing_badge
          link?={offer?(@rights, @project.uuid, :edit_settings)}
          :if={
            not @is_template and is_binary(@project.uuid) and Project.ongoing?(@project) and
              Project.header(@project)["ongoing"]
          }
          project={@project}
          embed_mode={@embed_mode}
        />
        <.header_progress
          :if={not @is_template and is_binary(@project.uuid)}
          project={@project}
          fx={@fx}
          schedule={assigns[:schedule]}
          ledger_totals={assigns[:ledger_totals]}
          open_tasks={max((assigns[:total_tasks] || 0) - (assigns[:done_tasks] || 0), 0)}
          header={Project.header(@project)}
          can_start?={offer?(@rights, @project.uuid, :edit_settings)}
          can_log?={offer?(@rights, @project.uuid, :log_time)}
        />
        <%!-- Inline workflow-status picker (the current value). The
             status-list *source* is chosen on the new/edit form (and the
             global default in Settings), not here. Hidden when no
             statuses exist for the project's list. --%>
        <%!-- The status picker and ⋮ travel together: on a narrow line
             (an order page's embed) the ⋮ wrapped onto a line by itself
             (the walk-through, 2026-10-31). --%>
        <div
          class="inline-flex items-center gap-1 shrink-0 max-sm:shrink max-sm:min-w-11 max-sm:order-last max-sm:ml-auto max-sm:[&_.btn]:min-h-11 max-sm:[&_.btn]:min-w-11"
          data-header-end
        >
        <%!-- Writes at once: a reconnect must not send the old value again, over a
             newer one. --%>
        <form
          :if={workflow_select?(assigns)}
          id={"project-status-#{@project.uuid}"}
          phx-change="change_workflow_status"
          phx-auto-recover="ignore"
          class="flex items-center min-w-0"
        >
          <.select
            name="status_slug"
            value={@project.current_status_slug}
            options={Enum.map(@status_options, &{&1.label, &1.slug})}
            prompt={gettext("No status")}
            class="select-sm h-8 max-sm:h-11 text-sm"
          />
        </form>
        <%!-- Edit + (Un)archive go into a kebab dropdown to match the
             per-row action pattern used elsewhere in the module. --%>
        <.row_menu id={"project-header-menu-#{@project.uuid}"} trigger_size="sm">
          <%!-- What a phone's header has no room for. --%>
          <.row_menu_group item_class="sm:hidden">
            <.project_link_item project={@project} embedded={assigns[:router_mounted?] != true} />
            <.table_row_menu_button
              :if={project_time?(assigns) and offer?(@rights, @project.uuid, :log_time)}
              phx-click="open_log_time"
              icon="hero-clock"
              label={gettext("Log time")}
            />
          </.row_menu_group>
          <.smart_menu_link
            :if={offer?(@rights, @project.uuid, :edit_settings)}
            navigate={if @is_template, do: Paths.edit_template(@project.uuid), else: Paths.edit_project(@project.uuid)}
            emit={
              if @is_template,
                do:
                  {PhoenixKitProjects.Web.TemplateFormLive,
                   %{"live_action" => "edit", "id" => @project.uuid}},
                else:
                  {PhoenixKitProjects.Web.ProjectFormLive,
                   %{"live_action" => "edit", "id" => @project.uuid}}
            }
            embed_mode={@embed_mode}
            icon="hero-pencil"
            label={gettext("Edit")}
          />
          <.smart_menu_link
            :if={not @is_template and not @assignee_only}
            navigate={Paths.members(@project.uuid)}
            emit={{PhoenixKitProjects.Web.ProjectMembersLive, %{"id" => @project.uuid}}}
            embed_mode={@embed_mode}
            popup={false}
            icon="hero-users"
            label={gettext("Members")}
          />
          <.smart_menu_link
            :if={not @is_template and not @assignee_only}
            navigate={Paths.api(@project.uuid)}
            emit={{PhoenixKitProjects.Web.ProjectApiLive, %{"id" => @project.uuid}}}
            embed_mode={@embed_mode}
            popup={false}
            icon="hero-key"
            label={gettext("Your API key")}
          />
          <.smart_menu_link
            :if={not @is_template and @fx_files and not @assignee_only}
            navigate={Paths.files(@project.uuid)}
            emit={{PhoenixKitProjects.Web.ProjectFilesLive, %{"id" => @project.uuid}}}
            embed_mode={@embed_mode}
            popup={false}
            icon="hero-paper-clip"
            label={gettext("Files")}
          />
          <.smart_menu_link
            :if={not @is_template}
            navigate={Paths.activity(@project.uuid)}
            emit={{PhoenixKitProjects.Web.ProjectActivityLive, %{"id" => @project.uuid}}}
            embed_mode={@embed_mode}
            popup={false}
            icon="hero-clock"
            label={gettext("Activity")}
          />
          <%!-- Health is a judgment about whether the project is on
               track to FINISH. A checklist has no finish, so the
               question has no meaning — same reason its start bar is
               gone. --%>
          <.table_row_menu_button
            :if={not @is_template and @fx.lifecycle and offer?(@rights, @project.uuid, :set_health)}
            phx-click="open_health_modal"
            icon="hero-heart"
            label={gettext("Set health")}
          />
          <%!-- Out of its parent, or under another project — with what it
               takes along (`Components.MoveProject`). --%>
          <.table_row_menu_button
            :if={assigns[:invoice_ready?]}
            {ConfirmAction.ask("generate_invoice",
              title: gettext("Create a draft invoice from all uninvoiced billable time?"),
              confirm: gettext("Create invoice")
            )}
            icon="hero-banknotes"
            label={gettext("Invoice effort")}
          />
          <.table_row_menu_button
            :if={assigns[:invoices_menu?]}
            phx-click="open_invoices"
            icon="hero-document-text"
            label={gettext("Invoices")}
          />
          <MoveProject.locked_menu_item
            :if={is_nil(@project.archived_at) and @move_locks[@project.uuid] && offer?(@rights, @project.uuid, :edit_settings)}
            reason={@move_locks[@project.uuid]}
            label={gettext("Move…")}
          />
          <.table_row_menu_button
            :if={is_nil(@project.archived_at) and !@move_locks[@project.uuid] and offer?(@rights, @project.uuid, :edit_settings)}
            phx-click="move_project_open"
            phx-value-uuid={@project.uuid}
            icon="hero-arrows-right-left"
            label={gettext("Move…")}
          />
          <%= if not @is_template and offer?(@rights, @project.uuid, :archive_project) do %>
            <.table_row_menu_divider />
            <%= if @project.archived_at do %>
              <.table_row_menu_button
                phx-click="unarchive_project"
                phx-disable-with={gettext("Unarchiving…")}
                icon="hero-arrow-uturn-left"
                label={gettext("Unarchive")}
              />
            <% else %>
              <.table_row_menu_button
                {ConfirmAction.ask("archive_project",
                  title: gettext("Archive project “%{name}”?", name: Project.localized_name(@project, L10n.current_content_lang())),
                  message: gettext("It is hidden from the main lists and kept in the database."),
                  confirm: gettext("Archive")
                )}
                icon="hero-archive-box"
                label={gettext("Archive")}
              />
            <% end %>
          <% end %>
        </.row_menu>
        </div>
    """
  end

  attr(:project, :map, required: true)
  attr(:adds, :map, required: true, doc: "`project_adds/1`")
  attr(:embed_mode, :atom, default: :navigate)

  # The "Add to project…" menu beside "Add task". Rendered only when it has
  # something to offer; each pick runs the flow it always had (the sub-project
  # form, the log-time modal, the tab's own add form).
  defp add_to_project_menu(assigns) do
    ~H"""
    <.row_menu
      :if={@adds.any?}
      id={"project-add-menu-#{@project.uuid}"}
      label={gettext("Add to project…")}
      trigger_size="sm"
      trigger_class="btn btn-outline btn-sm gap-1"
    >
      <:trigger>
        <.icon name="hero-plus" class="w-4 h-4" />
        <span>{gettext("Add to project…")}</span>
      </:trigger>
      <.add_to_project_items project={@project} adds={@adds} embed_mode={@embed_mode} />
    </.row_menu>
    """
  end

  attr(:project, :map, required: true)
  attr(:adds, :map, required: true)
  attr(:embed_mode, :atom, required: true)

  # The items of that menu; on a phone they stand in the one "+" menu.
  defp add_to_project_items(assigns) do
    ~H"""
    <.smart_menu_link
      :if={@adds.subproject?}
      navigate={Paths.new_assignment(@project.uuid) <> "?kind=subproject"}
      emit={{PhoenixKitProjects.Web.AssignmentFormLive, %{"live_action" => "new", "project_id" => @project.uuid, "kind" => "subproject"}}}
      embed_mode={@embed_mode}
      icon="hero-folder-plus"
      label={gettext("Sub-project")}
    />
    <.table_row_menu_button
      :for={tab <- @adds.tabs}
      phx-click="add_via_tab"
      phx-value-tab={tab.id}
      icon={tab.add.icon || tab.icon}
      label={WebHelpers.translate_catalog(tab.add.label)}
    />
    <.table_row_menu_button
      :if={@adds.log_time?}
      phx-click="open_log_time"
      icon="hero-clock"
      label={gettext("Log time on the project")}
    />
    """
  end

  # What this viewer may add to the project besides a task. Each asks for the
  # feature and for the viewer's right, as the control it stands for does.
  # Asked on every draw of the page, so it reads nothing: `load_rights/1` did.
  defp project_adds(%{project: project, fx: fx, rights: rights} = assigns) do
    subproject? = fx.subprojects == true and offer?(rights, project.uuid, :create_tasks)
    log_time? = project_time?(assigns) and offer?(rights, project.uuid, :log_time)
    tabs = assigns.add_tabs

    %{
      subproject?: subproject?,
      log_time?: log_time?,
      tabs: tabs,
      any?: subproject? or log_time? or tabs != []
    }
  end

  defp clamp_pct(pct) when is_integer(pct), do: pct |> max(0) |> min(100)
  defp clamp_pct(_pct), do: 0

  defp matches_status?(_a, "all"), do: true
  # "Not finished", NOT "one of the two statuses I happened to think of".
  # A task carrying an out-of-band status — and this codebase deliberately
  # renders a fallback badge for exactly that — fell through every bucket
  # and disappeared from the default view entirely. A lens that hides rows
  # has to fail toward showing too many.
  defp matches_status?(a, "active"), do: a.status != "done"
  defp matches_status?(a, "done"), do: a.status == "done"
  defp matches_status?(_a, _status), do: true

  defp sort_list(assignments, :position), do: assignments

  defp sort_list(assignments, :newest),
    do: Enum.sort_by(assignments, & &1.inserted_at, {:desc, DateTime})

  defp sort_list(assignments, :recent),
    do: Enum.sort_by(assignments, & &1.updated_at, {:desc, DateTime})

  defp sort_list(assignments, _), do: assignments

  defp assignment_counts(all) do
    %{
      total: length(all),
      active: Enum.count(all, &(&1.status != "done")),
      done: Enum.count(all, &(&1.status == "done"))
    }
  end

  # The host's move lock for the project and its sub-project rows, asked
  # once per load (`MoveLock.reasons/1` is one call for the whole list).
  defp load_move_locks(project, assignments) do
    children =
      for a <- assignments, Assignment.subproject?(a), child = a.child_project, do: child

    MoveLock.reasons([project | children])
  end

  # `%{linking_assignment_uuid => child_summary}` for every sub-project row.
  defp load_subproject_summaries(assignments) do
    subs = Enum.filter(assignments, &Assignment.subproject?/1)

    children = Enum.map(subs, & &1.child_project) |> Enum.reject(&is_nil/1)

    summaries_by_child =
      children
      |> Projects.project_summaries()
      |> Map.new(fn s -> {s.project.uuid, s} end)

    Map.new(subs, fn a -> {a.uuid, Map.get(summaries_by_child, a.child_project_uuid)} end)
  end

  defp block_work(%{total_hours: hours, total_days: days}, child),
    do: WorkAmount.text(%{hours: hours, days: days}, child.counts_weekends)

  # A sub-project whose child has no assignments of its own — `total == 0` in
  # the child's summary (matches `project_summaries/1`'s "empty" definition). A
  # missing summary (nil) is treated as empty too: no child rows to summarize.
  defp empty_subproject?(%{total: 0}), do: true
  defp empty_subproject?(nil), do: true
  defp empty_subproject?(_), do: false

  # Recomputes the workflow-status list + current selection from the
  # (possibly just-reloaded) project. Re-resolves against the live catalog
  # pre-start and the cemented local rows post-start, so a `:project_started`
  # broadcast naturally flips the source. No-op when entities is unavailable.
  defp refresh_status_state(socket) do
    if socket.assigns.statuses_available do
      project = socket.assigns.project
      options = Statuses.statuses_for(project)
      current = Enum.find(options, &(&1.slug == project.current_status_slug))
      assign(socket, status_options: options, current_status: current)
    else
      socket
    end
  end

  # Updates the assignment, logs the activity on success, and returns a tuple
  # `{:ok, socket}` for the maybe_sync_and_reload pipeline.
  # The `complete`/`start_task`/`reopen`/`update_progress` handlers go
  # through the server-trusted `update_assignment_status/2` because their
  # attrs include `completed_by_uuid` / `completed_at`, which the
  # form-safe `update_assignment_form/2` intentionally drops.
  #
  # The status `a` carries is the one the step was chosen for: if the row
  # moved on meanwhile (somebody started it) nothing is written —
  # `{:error, socket, :stale}`, said and reloaded by `maybe_sync_and_reload/1`.
  defp update_assignment_with_activity(socket, a, attrs, action_name, opts) do
    case Projects.update_assignment_status(a, attrs, expect: a.status) do
      {:ok, _} ->
        log_activity(:ok, fn ->
          Activity.log(action_name,
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "assignment",
            resource_uuid: a.uuid,
            # The assignee is the affected user — with it, core's bridge
            # delivers "your task was completed/reopened/…" (Step 7).
            target_uuid:
              Keyword.get_lazy(opts, :target_uuid, fn -> Activity.assignee_target_uuid(a) end),
            metadata: Keyword.get(opts, :metadata, %{})
          )
        end)

        recompute_owning_subproject(socket, a)
        {:ok, socket}

      {:error, :stale} ->
        {:error, socket, :stale}

      # The conditions or the strict order keep it where it is: said, and
      # nothing was tried, so no failed entry.
      {:error, {:refused, reasons}} ->
        refuse(socket, reasons)

      {:error, cs} ->
        log_activity(:failed, fn ->
          Activity.log_failed(action_name,
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "assignment",
            resource_uuid: a.uuid,
            metadata: Keyword.get(opts, :metadata, %{})
          )
        end)

        {:error, socket, error_summary(cs, gettext("Could not update task."))}
    end
  end

  # A refusal said as the step's own error. The text is also left in the
  # `:refusal` assign: the typed list's tick (`outline_tick`) answers its
  # browser with it, so the box goes back.
  defp refuse(socket, reasons) when is_list(reasons),
    do: refuse(socket, refusal_text(socket, reasons))

  defp refuse(socket, message) when is_binary(message),
    do: {:error, assign(socket, refusal: message), message}

  # What a refusal says to this viewer: a row of a project they cannot open
  # is not named.
  defp refusal_text(socket, reasons),
    do: Projects.refusal_text(reasons, socket.assigns[:phoenix_kit_current_scope])

  # A step the person may not take, or the page does not offer: the same
  # answer for the typed list.
  defp deny(socket, message),
    do:
      {:noreply,
       socket |> assign(refusal: message) |> put_flash(:error, message) |> refusal_alone()}

  # Ticking a task ticks everything under it. When some of that is another
  # person's work, the list asks first and names the count. What would keep
  # it open (a condition not ticked, something it waits on — with the tasks
  # under it, which close with it) is said BEFORE either question is asked.
  defp complete_or_ask(socket, a, params) do
    if follows_tasks?(a),
      do:
        maybe_sync_and_reload(
          {:error, socket, gettext("Sub-project status follows its tasks") <> "."}
        ),
      else: complete_judged(socket, a, params)
  end

  # The page draws no Done for the row of a sub-project that follows its tasks:
  # its last task closes it. The event can still be sent.
  defp follows_tasks?(%Assignment{child_project_uuid: child, project_uuid: project_uuid}),
    do: is_binary(child) and Features.on?(project_uuid, "subproject_auto")

  defp complete_judged(socket, a, params) do
    # The system's conditions are asked first: the refusal says what is
    # still open now, not what was open when the page was drawn.
    SystemChecks.before_move(a, "done")

    case Gate.transition_refusals(a.project_uuid, a, "done") do
      [] -> ask_or_complete(socket, a, params)
      reasons -> socket |> refuse(reasons) |> maybe_sync_and_reload()
    end
  end

  # Closing a task ticks everything under it. Someone who is here for their
  # own tasks only (`assignee_access`) may not close one that would take a
  # task that is not theirs with it.
  defp closes_others?(socket, %Assignment{} = a) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    project = record_project(socket, a)

    # The cheap answer first: whoever may move any task here reads nothing
    # more. A flag that cannot be read holds the guard.
    with false <- Authz.can?(scope, project, :update_status),
         true <- Authz.assignee_access_state(project) != :off,
         [_ | _] = below <- Outline.would_tick_below(a) do
      mine = Authz.can_each(scope, project, :update_status, below)
      Enum.any?(below, &(not MapSet.member?(mine, &1.uuid)))
    else
      _ -> false
    end
  end

  defp ask_or_complete(socket, a, params) do
    if closes_others?(socket, a),
      do: deny(socket, gettext("You don't have permission to do that here.")),
      else: confirm_or_complete(socket, a, params)
  end

  defp confirm_or_complete(socket, a, params) do
    below = Outline.open_below(a, current_person_uuid(socket))

    if below.others > 0 and params["force"] != "1" do
      {:noreply,
       ConfirmAction.request(
         socket,
         %{
           "event" => "complete",
           "uuid" => a.uuid,
           "force" => "1",
           "ask" => params["ask"],
           "title" => gettext("Tick the subtasks too?"),
           "message" =>
             ngettext(
               "This also ticks 1 open subtask, assigned to someone else.",
               "This also ticks %{count} open subtasks, %{others} of them assigned to someone else.",
               below.count,
               others: below.others
             ),
           "confirm" => gettext("Tick all")
         },
         ["complete"]
       )}
    else
      if params["ask"] != "1" and holds_done?(socket, a),
        do: hold_done(socket, a, params),
        else: ask_next_up(socket, a, params)
    end
  end

  # Done always asks (the boss, 2026-11-18): a comment for the people told,
  # who to tell, and what it lets start. Nothing is written — and nobody
  # told — until it is confirmed.
  defp ask_next_up(socket, a, params),
    do: {:noreply, assign(socket, next_up: next_up_for(socket, a, params))}

  # ── Done without the dialog (`quick_done`) ──────────────────────────
  #
  # Where the flag acts a Done is held for a few seconds (`QuickDone`), the
  # row saying "Done · Undo", and then written by `write_held_done/1` as the
  # dialog confirmed untouched would. The dialog stays for what only a person
  # can answer (`Handoffs.asks_someone?/2`) and for "Done with a comment…".
  defp holds_done?(socket, a),
    do:
      QuickDone.running?() and is_binary(Activity.actor_uuid(socket)) and
        AssigneeAccess.acting(a.project_uuid, "quick_done") == :on and
        not Handoffs.asks_someone?(a.project_uuid, a.uuid)

  defp hold_done(socket, a, params) do
    actor = Activity.actor_uuid(socket)

    held = %{
      uuid: a.uuid,
      project_uuid: a.project_uuid,
      page_uuid: socket.assigns.project.uuid,
      user_uuid: actor,
      acting: acting_as(socket.assigns[:phoenix_kit_current_scope]),
      status: a.status,
      force: params["force"],
      locale: L10n.current_content_lang()
    }

    case QuickDone.hold(a.uuid, actor, {__MODULE__, :write_held_done, [held]}) do
      :unavailable ->
        ask_next_up(socket, a, params)

      {:held_by, other} when other != actor ->
        {:noreply, say(socket, held_by_text(other))}

      _ ->
        {:noreply, load_quick_done(socket)}
    end
  end

  # What the session says of the account (the role it acts as, the link it acts
  # for an organization through), and the role in effect: never the rights.
  defp acting_as(%Scope{user: %User{} = user} = scope) do
    role = Scope.active_role(scope)
    # `struct/1`, not `%User{}`: core's spec wants an account with its e-mail,
    # and this one is nobody's.
    %{session: User.put_session_fields(struct(User), user), role_uuid: role && role.uuid}
  end

  defp acting_as(_no_scope), do: %{session: nil, role_uuid: nil}

  # What became of a Done. An embed draws no `:info` flash, but this one it
  # does (`said`): it can come long after the press, and is all the answer
  # there is.
  defp say(socket, text),
    do: socket |> clear_flash(:error) |> put_flash(:info, text) |> assign(said: text)

  defp held_by_text(user_uuid) do
    case People.user_display_names([user_uuid]) do
      %{^user_uuid => name} -> gettext("%{name} is marking this done.", name: name)
      _ -> gettext("This task is being marked done.")
    end
  end

  # The viewer's held Dones, and the projects on the page where the flag acts
  # (for "Done with a comment…"; a press asks again).
  defp load_quick_done(%{assigns: %{project: %{is_template: true}}} = socket), do: socket

  defp load_quick_done(socket) do
    %{project: project} = socket.assigns
    shown = shown_projects(socket)

    # Below a project it acts on everywhere; else on a block that turns it on.
    quick =
      if AssigneeAccess.acting(project, "quick_done") == :on,
        do: Map.keys(shown),
        else:
          for(
            {uuid, true} <-
              shown |> Map.delete(project.uuid) |> Map.values() |> Features.on_many("quick_done"),
            do: uuid
          )

    held = QuickDone.held_for(Activity.actor_uuid(socket))

    assign(socket,
      quick_projects: MapSet.new(quick),
      held_done: held,
      held_watch: socket.assigns[:held_watch] || QuickDone.watch(held),
      held_rows: if(MapSet.size(held) == 0, do: [], else: rows_below(socket, held))
    )
  end

  # Found by their project, not by the rows drawn: a block is folded, or not
  # opened since the page was loaded, and its held step is still to be undone.
  defp rows_below(socket, uuids) do
    projects = MapSet.new(Projects.viewable_subtrees_uuids([socket.assigns.project.uuid]))

    for uuid <- uuids,
        %Assignment{} = a <- [Projects.get_assignment(uuid)],
        MapSet.member?(projects, a.project_uuid),
        do: a
  end

  # Said on the page that asked, when the held Done is over.
  defp held_outcome(socket, uuid, outcome) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    socket =
      case HeldDone.said(uuid, outcome, scope, Activity.actor_uuid(socket)) do
        {:info, text} -> say(socket, text)
        {:error, text} -> socket |> put_flash(:error, text) |> refusal_alone()
        nil -> socket
      end

    case outcome do
      {:done, %{finished: finished}} -> offer_subproject_next_up(socket, finished)
      _ -> socket
    end
  end

  # What was said before a refusal is not the answer to what was refused.
  defp refusal_alone(socket) do
    if socket.assigns[:said] != nil and Phoenix.Flash.get(socket.assigns.flash, :error),
      do: socket |> clear_flash(:info) |> assign(said: nil),
      else: socket
  end

  @doc false
  # Run by `QuickDone` when a held Done's time is up, in a process of its own
  # with no page: the Done dialog confirmed with what it offers, judged again
  # first. The socket is only what this page's own code reads the project, the
  # person and the rows from; it is never rendered. The person's rights are
  # read afresh, not taken from the page that was open.
  def write_held_done(held) do
    WebHelpers.maybe_put_locale(%{"locale" => held.locale})

    with %Project{} = project <- Projects.get_project(held.page_uuid),
         %Assignment{} = a <- Projects.get_assignment(held.uuid),
         :ok <- same_step(a, held),
         socket = held_socket(held, project, a),
         :ok <- still_acting(socket, held),
         :ok <- may_close_now(socket, a) do
      close_held(socket, a, held)
    else
      nil -> :changed
      outcome -> outcome
    end
  end

  @step_order %{"waiting" => 0, "todo" => 1, "in_progress" => 2}

  # A step that moved on (started meanwhile) is closed all the same; one put
  # back, taken out of the list, or moved to another project, is not what was
  # pressed.
  defp same_step(%Assignment{status: "done"}, _held), do: :already

  defp same_step(a, held) do
    if a.project_uuid == held.project_uuid and a.review_status == "accepted" and
         Map.get(@step_order, a.status, -1) >= Map.get(@step_order, held.status, 0),
       do: :ok,
       else: :changed
  end

  defp held_socket(held, project, a) do
    user = held.user_uuid |> Auth.get_user() |> Auth.ensure_active_user() |> same_session(held)
    own? = a.project_uuid == project.uuid

    %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
    |> assign(
      phoenix_kit_current_user: user,
      phoenix_kit_current_scope: Scope.for_user(user),
      project: project,
      fx: Features.gates(project),
      comments_enabled: false,
      assignments: if(own?, do: Projects.list_assignments(project.uuid), else: []),
      subproject_child_tasks: if(own?, do: %{}, else: %{a.project_uuid => [a]})
    )
    |> WebHelpers.assign_embed_user(%{})
  end

  defp same_session(%User{} = user, %{acting: %{session: %User{} = session}}),
    do: User.put_session_fields(user, session)

  defp same_session(user, _held), do: user

  # Core takes the account's default role where the one the session names is
  # gone: the person did not press as that one.
  defp still_acting(_socket, %{acting: %{role_uuid: nil}}), do: :ok

  defp still_acting(socket, %{acting: %{role_uuid: uuid}}) do
    if Enum.any?(socket.assigns.phoenix_kit_current_scope.role_records, &(&1.uuid == uuid)),
      do: :ok,
      else: {:refused, gettext("You don't have permission to do that here.")}
  end

  defp may_close_now(socket, a) do
    params = %{"uuid" => a.uuid}

    cond do
      socket.assigns.fx[:tasks] == false ->
        {:refused, gettext("This feature is turned off for this project.")}

      not may_run?("complete", :update_status, params, socket) ->
        {:refused, refusal_for(:update_status, "complete", params, socket)}

      closes_others?(socket, a) ->
        {:refused, gettext("You don't have permission to do that here.")}

      true ->
        :ok
    end
  end

  # As `run_step/3` runs the confirm, except that no dialog is left to hold
  # anything: whatever the Done lets go goes on at once.
  defp close_held(socket, a, held) do
    opens = Handoffs.opens(a.project_uuid, a.uuid)
    asked = left_to_answer(socket, a, opens)

    {{result, finished}, let_go} =
      Handoffs.holding_blocks(fn ->
        Projects.collect_finished_subprojects(fn -> confirm_held(socket, a, held, asked) end)
      end)

    Handoffs.enter(let_go)

    case result do
      {:ok, said} ->
        {:done,
         %{
           next: now_open(opens),
           said: said,
           # Only where a person has to answer; the page asks, if it is there.
           finished:
             asked_of_page(a, asked) ++ Enum.reject(finished, &Handoffs.passes?(&1.project_uuid))
         }}

      {:error, _socket, :stale} ->
        if match?(%{status: "done"}, Projects.get_assignment(a.uuid)),
          do: :already,
          else: :changed

      {:error, _socket, message} ->
        {:refused, message}
    end
  end

  # Nothing was left to answer at the press (`holds_done?/2`), but another held
  # Done or a switch may have changed that since: the waiting rows only a person
  # lets go, in the step's own project. What lies further up is in `finished`.
  defp left_to_answer(socket, a, [%{rows: rows} | _further]) do
    if Handoffs.passes?(a.project_uuid) do
      :none
    else
      scope = socket.assigns.phoenix_kit_current_scope
      project = next_up_project(socket, a.project_uuid)

      for %{status: "waiting"} = row <- rows,
          may_release_next_up?(scope, project, Projects.get_assignment(row.uuid)),
          do: row.uuid
    end
  end

  defp asked_of_page(_a, none) when none in [:none, []], do: []

  defp asked_of_page(a, rows),
    do: [%{link_uuid: a.uuid, project_uuid: a.project_uuid, row_uuids: rows}]

  # Rows left to a person are kept waiting, as "Keep idle" in the dialog does.
  defp keep_waiting(next_up, _socket, :none), do: next_up

  defp keep_waiting(next_up, socket, _asked) do
    waiting = for %{status: "waiting"} = row <- next_up_rows_from(socket, next_up), do: row.uuid
    %{next_up | idle: waiting}
  end

  defp confirm_held(socket, a, held, asked) do
    next_up =
      socket
      |> next_up_for(a, %{"uuid" => a.uuid, "force" => held.force})
      |> keep_waiting(socket, asked)

    with {:ok, socket, _released} <- confirm_next_up(socket, a, next_up, nil) do
      {socket, _} = after_done(socket, a, next_up)
      socket = sync_project_completion(socket)
      {:ok, Phoenix.Flash.get(socket.assigns.flash, :info)}
    end
  end

  # Of what this Done was to open, the steps a person can start now: a block's
  # are its own first ones.
  defp now_open(opens) do
    for %{closes: closes, rows: [_ | _] = rows} <- opens,
        match?(%{status: "done"}, Projects.get_assignment(closes)),
        row <- rows,
        step <- first_inside(row),
        %Assignment{status: status} = a <- [Projects.get_assignment(step.uuid)],
        status in ["todo", "in_progress"],
        Order.clear?(a, %{project_uuid: a.project_uuid, order: Order.load(a.project_uuid)}),
        uniq: true,
        do: a.uuid
  end

  defp first_inside(%{child_project_uuid: child} = row) when is_binary(child) do
    case Handoffs.first_steps(child) do
      [] -> [row]
      steps -> steps
    end
  end

  defp first_inside(row), do: [row]

  defp complete_assignment(socket, a, below) do
    attrs = %{
      status: "done",
      progress_pct: 100,
      completed_by_uuid: Activity.actor_uuid(socket),
      completed_at: DateTime.utc_now()
    }

    update_assignment_with_activity(socket, a, attrs, "projects.assignment_completed",
      metadata: %{
        "task" => Assignment.label(a),
        "project" => socket.assigns.project.name,
        "subtasks_ticked" => below.count
      }
    )
  end

  # ── Next up ─────────────────────────────────────────────────────────
  #
  # One dialog, two ways in. Completing a task that other tasks wait on
  # asks first (`:complete`): it lists the not-started tasks nothing would
  # hold up once it is done (`Handoffs.would_ready/2`), each released
  # ("can be started", its people told) unless it is kept idle. A waiting
  # task's "Ready to start" opens it for that one task (`:release`).
  # Either way each task shows who it is assigned to and who would be
  # notified — each person ticked by default, untick someone (away this
  # week) and they are not told — and a comment for whoever does it, which
  # rides along in the notice. Nothing is written until it is confirmed: a
  # slip of the finger must not tell ten people to start.
  defp next_up_for(socket, %Assignment{} = a, params) do
    # A task inside an expanded sub-project is judged in ITS project: who may
    # assign there, whose seat a kept recipient gets, the tags. The page's
    # project would hand its rights to a project that may restrict them.
    project = next_up_project(socket, a.project_uuid)
    # A step of a block open on this page hands the turn on inside the
    # block: where the turn passes, its dialog names what the block's own page would.
    inside? =
      a.project_uuid != socket.assigns.project.uuid and Handoffs.passes?(project)

    rows =
      if inside? do
        a.project_uuid
        |> Handoffs.would_ready(a.uuid)
        |> Enum.map(& &1.uuid)
        |> fresh_next_up_rows()
      else
        # Only what this page draws: a task inside an expanded sub-project
        # is its own project's business.
        shown = Map.new(socket.assigns[:assignments] || [], &{&1.uuid, &1})

        a.project_uuid
        |> Handoffs.would_ready(a.uuid)
        |> Enum.flat_map(&List.wrap(Map.get(shown, &1.uuid)))
      end

    rows = without_blocks_not_due(rows, a)
    next_up = build_next_up(socket, :complete, a, rows, params["force"] == "1", project)

    # Rows that need not be on the page are kept by the dialog.
    if inside?, do: %{next_up | rows: rows}, else: next_up
  end

  # A block row the turn itself takes into where it passes: there is nothing
  # to keep idle and nothing to answer.
  defp turn_block?(%Assignment{child_project_uuid: child, status: "todo"}) when is_binary(child),
    do: Handoffs.passes?(child)

  defp turn_block?(%Assignment{child_project_uuid: child, status: "waiting"} = row)
       when is_binary(child),
       do: Handoffs.passes?(row.project_uuid)

  defp turn_block?(_row), do: false

  # A waiting block the turn will not take with this Done (held back by what
  # stands before it, or put back by someone) has no place in its dialog.
  defp without_blocks_not_due(rows, %Assignment{} = a) do
    if Enum.any?(rows, &(&1.status == "waiting" and turn_block?(&1))) do
      closing = Handoffs.closed_by(a.project_uuid, a.uuid)

      Enum.reject(
        rows,
        &(&1.status == "waiting" and turn_block?(&1) and not Handoffs.due?(&1, closing: closing))
      )
    else
      rows
    end
  end

  # `project` is the rows' project: this page's, or — for a sub-project
  # finished from its own page — the project its row sits in.
  defp build_next_up(
         socket,
         mode,
         %Assignment{} = a,
         rows,
         force?,
         project
       ) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    %{
      mode: mode,
      rows: nil,
      project_uuid: project.uuid,
      task_uuid: a.uuid,
      subproject?: Assignment.subproject?(a),
      force: force?,
      after: Assignment.label(a, L10n.current_content_lang()),
      uuids: Enum.map(rows, & &1.uuid),
      can:
        Map.new(rows, fn row ->
          release? = may_release_next_up?(scope, project, row)

          {row.uuid,
           %{
             release: release?,
             keep: release? and not turn_block?(row),
             comment: may_comment_next_up?(socket, scope, project, row)
           }}
        end),
      idle: []
    }
    |> put_next_up_people(socket, project, mode, a, rows)
    |> put_passing(project, mode, a, rows)
  end

  # Rows that are not this viewer's to decide about, and start all the same
  # (`Handoffs`, where the turn passes): never said to be kept idle.
  defp put_passing(next_up, project, mode, a, rows) do
    passing =
      if mode in [:complete, :subproject] and Handoffs.passes?(project) do
        others = Enum.filter(rows, &(get_in(next_up.can, [&1.uuid, :release]) != true))

        # A sub-project that finished by itself is done already.
        closing =
          if mode == :complete and others != [],
            do: Handoffs.closed_by(a.project_uuid, a.uuid),
            else: []

        for row <- others,
            row.status == "todo" or Handoffs.due?(row, closing: closing),
            do: row.uuid
      else
        []
      end

    Map.put(next_up, :passing, passing)
  end

  # Who each picker of the dialog starts with (the boss, 2026-11-18: the
  # assignee picker replaces the tick boxes). Done: the task's creator (the
  # people the task is for hear of it anyway). A task that can start: its
  # people — a team's or department's members each — all of them shown,
  # those who cannot open the project or have no login tagged, never
  # dropped. Nobody is told of their own act.
  defp put_next_up_people(next_up, socket, project, mode, a, rows) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    actor = Activity.actor_uuid(socket)
    done = if mode == :complete, do: done_default_keys(a, actor), else: []
    row_defaults = Map.new(rows, &{&1.uuid, row_default_keys(&1, project, actor)})

    next_up
    |> Map.merge(%{
      can_assign: Authz.can?(scope, project, :assign_tasks),
      done_keys: done,
      done_defaults: done,
      next_on: Map.new(rows, &{&1.uuid, next_on(&1, project, actor)}),
      row_keys: row_defaults,
      row_defaults: row_defaults,
      tags: %{}
    })
    |> refresh_next_up_tags(socket, project, a, rows)
  end

  defp done_default_keys(%Assignment{created_by_uuid: creator}, actor)
       when is_binary(creator) and creator != actor do
    case People.get_person_by_user_uuid(creator) do
      %{uuid: person_uuid, status: status} when status != "trashed" -> [{"person", person_uuid}]
      _ -> [{"user", creator}]
    end
  end

  defp done_default_keys(_a, _actor), do: []

  defp row_default_keys(row, project, actor) do
    row
    |> assignee_holder()
    |> AssigneeSet.keys()
    |> Members.assignee_reach(project)
    |> Enum.reject(&(is_binary(&1.user_uuid) and &1.user_uuid == actor))
    |> Enum.map(&{"person", &1.uuid})
    |> Enum.uniq()
  end

  # Who a next task is on, for the dialog to name: their names, and whether
  # anyone but the person closing can be told. A block with nobody on its own
  # row: whoever is on the steps that open first in it.
  defp next_on(row, project, actor) do
    keys =
      case row |> assignee_holder() |> AssigneeSet.keys() do
        [] when is_binary(row.child_project_uuid) ->
          row.child_project_uuid
          |> Handoffs.first_steps()
          |> Enum.flat_map(& &1.assignee_keys)
          |> Enum.uniq()

        keys ->
          keys
      end

    %{
      names: keys |> Enum.map(&People.key_name/1) |> Enum.reject(&is_nil/1) |> Enum.join(", "),
      others?:
        keys
        |> Members.assignee_reach(project)
        |> Enum.any?(&(&1.status in [:ok, :cannot_open] and &1.user_uuid != actor))
    }
  end

  # Said under a next task with nobody picked to be told: why, unless the
  # viewer took everyone off.
  defp nobody_told(next_up, %{uuid: uuid, child_project_uuid: nil}) do
    picked = Map.get(next_up.row_keys, uuid, [])

    case next_up.next_on[uuid] do
      %{names: ""} when picked == [] ->
        gettext("Nobody is told — nobody is on it.")

      # Nobody added by hand, and none of who is on it can be told.
      %{others?: false} ->
        if picked -- Map.get(next_up.row_defaults, uuid, []) == [],
          do: gettext("Nobody is told — nobody but you can be notified.")

      _ ->
        nil
    end
  end

  defp nobody_told(_next_up, _block), do: nil

  # Who is who, and why they are in the list (the boss, 2026-11-18, item
  # 22): tags on each chip, several where they apply. Read when the dialog
  # opens and when a picker changes — never per render.
  defp refresh_next_up_tags(next_up, socket, project, a, rows) do
    actor = Activity.actor_uuid(socket)
    roles = member_roles(project)
    seats? = Authz.assignee_access_state(project) == :off

    done_tags =
      if next_up.mode == :complete,
        do: %{
          done_picker_id(a.uuid) =>
            people_tags(next_up.done_keys, next_up.done_defaults, a, project, actor, roles,
              assigned: gettext("Assigned to this task"),
              mentioned: mentioned_keys(next_up, done_picker_id(a.uuid)),
              admits: &done_admits(&1, seats?, next_up)
            )
        },
        else: %{}

    label =
      if next_up.mode == :release,
        do: gettext("Assigned to this task"),
        else: gettext("Assigned to the next task")

    row_tags =
      Map.new(rows, fn row ->
        {row_picker_id(row.uuid),
         people_tags(
           Map.get(next_up.row_keys, row.uuid, []),
           Map.get(next_up.row_defaults, row.uuid, []),
           row,
           project,
           actor,
           roles,
           assigned: label,
           mentioned: mentioned_keys(next_up, row_picker_id(row.uuid)),
           admits: fn _key -> admits(seats?, next_up.can_assign) end
         )}
      end)

    Map.put(next_up, :tags, Map.merge(done_tags, row_tags))
  end

  # How somebody listed who cannot open the project yet gets there on confirm.
  defp admits(true = _seats?, _assigned?), do: :joins
  defp admits(false, true), do: :by_task
  defp admits(false, false), do: :never

  # Who was suggested (the task's creator) is told, not assigned.
  defp done_admits(key, seats?, next_up),
    do: admits(seats?, next_up.can_assign and key not in next_up.done_defaults)

  # Why someone is on the list when nobody suggested them. "Added by you"
  # read as "you added them to the project" (Max, 2026-11-27).
  defp why_listed(key, user, defaults, mentioned, actor) do
    cond do
      key in defaults -> nil
      key in mentioned -> %{label: gettext("Mentioned in the comment"), tone: :success}
      user != actor -> %{label: gettext("Added here"), tone: :success}
      true -> nil
    end
  end

  # Nobody is notified of their own step (core skips an activity whose
  # target is its actor): on the list, they are assigned only.
  defp not_told_tag, do: %{label: gettext("Not notified — it is you"), tone: :neutral}

  # With `assignee_access` on nobody is given a seat (`Members.admit_users/3`):
  # who is put on the task opens the project through it, anyone else does not
  # open it and is not told.
  defp reach_tag(:cannot_open, :joins),
    do: %{label: gettext("Not on this project yet — joins it when you confirm"), tone: :warning}

  defp reach_tag(:cannot_open, :by_task),
    do: %{label: gettext("Opens this project through the task"), tone: :neutral}

  defp reach_tag(:cannot_open, :never),
    do: %{label: gettext("Cannot open this project — not notified"), tone: :warning}

  defp reach_tag(:no_login, _admits), do: %{label: gettext("No login yet"), tone: :warning}
  defp reach_tag(:inactive, _admits), do: %{label: gettext("Account deactivated"), tone: :warning}
  defp reach_tag(_, _admits), do: nil

  defp mentioned_keys(next_up, picker_id),
    do: next_up |> Map.get(:mention_keys, %{}) |> Map.get(picker_id, [])

  defp people_tags(keys, defaults, task, project, actor, roles, opts) do
    reach = keys |> Members.assignee_reach(project) |> Map.new(&{&1.uuid, &1})
    mentioned = Keyword.get(opts, :mentioned, [])
    direct = task |> assignee_holder() |> AssigneeSet.keys()
    via = via_group(direct)
    commenters = commenter_uuids(task)

    Map.new(keys, fn key ->
      {user, status} = key_reach(key, reach, project)

      tags =
        Enum.filter(
          [
            user && user == actor && gettext("You"),
            role_tag(user && roles[user]),
            user && user == Map.get(task, :created_by_uuid) && gettext("Created this task"),
            assigned_tag(key, direct, via, opts[:assigned]),
            user && Map.has_key?(commenters, user) && gettext("Commented here"),
            why_listed(key, user, defaults, mentioned, actor),
            user && user == actor && not_told_tag(),
            reach_tag(status, opts[:admits].(key))
          ],
          & &1
        )

      {key, tags}
    end)
  rescue
    _ -> %{}
  end

  defp key_reach({"person", uuid}, reach, _project) do
    case reach[uuid] do
      %{user_uuid: user, status: status} -> {user, status}
      _ -> {nil, :ok}
    end
  end

  defp key_reach({"user", user}, _reach, project) do
    status =
      cond do
        not People.assignable_user?(Auth.get_user(user)) -> :inactive
        Notices.may_view?(user, project) -> :ok
        true -> :cannot_open
      end

    {user, status}
  end

  defp key_reach(_key, _reach, _project), do: {nil, :ok}

  defp role_tag("owner"), do: %{label: gettext("Project owner"), tone: :info}
  defp role_tag("manager"), do: %{label: gettext("Manager"), tone: :info}
  defp role_tag("member"), do: gettext("Member")
  defp role_tag(_), do: nil

  defp assigned_tag({"person", uuid} = key, direct, via, label) do
    cond do
      key in direct -> label
      group = via[uuid] -> gettext("Assigned through %{group}", group: group)
      true -> nil
    end
  end

  defp assigned_tag(key, direct, _via, label), do: if(key in direct, do: label)

  # person uuid => the team or department of `keys` they are on.
  defp via_group(keys) do
    for {kind, uuid} = key <- keys,
        kind in ~w(team department),
        %{label: label} <- [Assignees.describe(kind, uuid)],
        person <- People.people_for([key]),
        reduce: %{} do
      acc -> Map.put_new(acc, person.uuid, label)
    end
  end

  defp member_roles(%Project{uuid: uuid}) do
    Map.new(Members.list_members(uuid), &{&1.user_uuid, &1.role})
  rescue
    _ -> %{}
  end

  defp member_roles(_), do: %{}

  defp commenter_uuids(%Assignment{uuid: uuid}) do
    if Code.ensure_loaded?(PhoenixKitComments) do
      "assignment"
      |> PhoenixKitComments.list_comments(uuid)
      |> Enum.flat_map(&List.wrap(Map.get(&1, :user_uuid)))
      |> Map.new(&{&1, true})
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  # A plain map, not a MapSet: dialyzer reads a MapSet passed on as opaque.
  defp commenter_uuids(_), do: %{}

  defp change_next_up_picker(socket, next_up, id, keys) do
    keys = Enum.filter(keys, &match?({kind, uuid} when is_binary(kind) and is_binary(uuid), &1))

    case next_up_picker(next_up, id) do
      nil ->
        {:noreply, socket}

      {defaults, put} ->
        added = keys -- defaults

        if added != [] and not may_assign_now?(socket, next_up) do
          # The refused chips go back out: nothing refused stays shown.
          Phoenix.LiveView.send_update(PeoplePicker, id: id, selected: keys -- added)
          {:noreply, put_flash(socket, :error, gettext("You may not assign people here."))}
        else
          {resolved, socket} = resolve_added_accounts(keys, defaults, socket)

          if resolved != keys,
            do: Phoenix.LiveView.send_update(PeoplePicker, id: id, selected: resolved)

          next_up = put.(next_up, resolved)
          {:noreply, assign(socket, next_up: retag(socket, next_up))}
        end
    end
  end

  # A dialog editor's list: "done-<task>" the Done picker, "next-<row>" a
  # row's; with the keys it holds now.
  defp dialog_picker(%{mode: :complete, task_uuid: task} = next_up, "done-" <> task),
    do: {done_picker_id(task), next_up.done_keys}

  defp dialog_picker(next_up, "next-" <> row) do
    if row in next_up.uuids,
      do: {row_picker_id(row), Map.get(next_up.row_keys, row, [])}
  end

  defp dialog_picker(_next_up, _editor), do: nil

  # An older Leaf's visual mode wrote a token with its `[` escaped. The
  # comments module's helper restores it; it is newer than the comments
  # floor (`~> 0.5`, the helper came in 0.7), so it is asked for, not assumed
  # — and called through `apply/3`: a direct call is a compile warning
  # against the floor, which `--warnings-as-errors` turns into a failure.
  defp unescape_tokens(markdown) do
    if Code.ensure_loaded?(CommentsComponent) and
         function_exported?(CommentsComponent, :unescape_mention_tokens, 1) do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(CommentsComponent, :unescape_mention_tokens, [markdown])
    else
      markdown
    end
  end

  # Whether a dialog list takes additions, as its picker's `can_edit` says.
  defp dialog_adds?(_socket, %{can_assign: false}, _editor), do: false
  defp dialog_adds?(_socket, next_up, "done-" <> _), do: not Map.get(next_up, :subproject?, false)

  # The dialog's own rows: another project's when a sub-project finished
  # by itself (they are not on this page's list). The rows the dialog was
  # opened with, not a fresh read: this runs on every keystroke.
  defp dialog_adds?(socket, next_up, "next-" <> row) do
    rows =
      case next_up do
        %{rows: rows} when is_list(rows) -> rows
        _ -> socket.assigns[:assignments] || []
      end

    case Enum.find(rows, &(&1.uuid == row)) do
      %Assignment{child_project_uuid: nil} -> true
      _ -> false
    end
  end

  defp dialog_adds?(_socket, _next_up, _editor), do: false

  # The staff records of the people `@`-tagged in a text, the viewer left out.
  defp mentioned_person_keys(markdown, actor) do
    users =
      markdown
      |> unescape_tokens()
      |> Token.parse()
      |> Enum.filter(&(&1.kind == :user and &1.uuid != actor))
      |> Enum.map(& &1.uuid)
      |> Enum.uniq()

    users
    |> PhoenixKitProjects.People.person_uuids_for_users()
    |> then(fn by_user -> for u <- users, p = by_user[u], do: {"person", p} end)
  end

  @doc false
  def done_picker_id(task_uuid), do: "next-up-done-#{task_uuid}"

  @doc false
  def row_picker_id(row_uuid), do: "next-up-row-#{row_uuid}"

  # Which list of the open dialog a picker id is: the Done picker, or one
  # of its rows' — `{defaults, put}`, nil for anything else.
  defp next_up_picker(%{mode: :complete, task_uuid: task} = next_up, id) do
    if id == done_picker_id(task),
      do: {next_up.done_defaults, &Map.put(&1, :done_keys, &2)},
      else: row_picker(next_up, id)
  end

  defp next_up_picker(next_up, id), do: row_picker(next_up, id)

  # Only a row this viewer may release has a list to change: taking people
  # off any other would leave its own release telling nobody.
  defp row_picker(next_up, id) do
    Enum.find_value(offered_uuids(next_up), fn uuid ->
      if id == row_picker_id(uuid) do
        {Map.get(next_up.row_defaults, uuid, []),
         fn nu, keys -> %{nu | row_keys: Map.put(nu.row_keys, uuid, keys)} end}
      end
    end)
  end

  defp retag(socket, next_up) do
    project =
      next_up_project(socket, Map.get(next_up, :project_uuid, socket.assigns.project.uuid))

    a = Projects.get_assignment(next_up.task_uuid)
    refresh_next_up_tags(next_up, socket, project, a, next_up_rows_from(socket, next_up))
  rescue
    _ -> next_up
  end

  # The user accounts behind picker keys: a person's, a team's or a
  # department's people's, an account's own.
  defp keys_users(keys) do
    {accounts, staff} = Enum.split_with(keys, &match?({"user", _}, &1))
    Enum.uniq(Enum.map(accounts, &elem(&1, 1)) ++ People.user_uuids_for(staff))
  end

  # A sub-project row is released like a task (the boss, 2026-10-30).
  defp may_release_next_up?(scope, project, row),
    do: Authz.can?(scope, project, :update_status, row)

  # The page's discussions switch is its own project's; a row of another
  # project (a task inside an expanded sub-project) asks that project's.
  defp may_comment_next_up?(socket, scope, project, row) do
    discussions? =
      if project.uuid == socket.assigns.project.uuid,
        do: socket.assigns.comments_enabled,
        else: comments_available?() and Extensions.enabled?(project, "discussions")

    discussions? and Authz.can?(scope, project, :comment, row)
  end

  # Whose a row is: a task's own fields, a sub-project's project's.
  defp assignee_holder(%Assignment{child_project: %Project{} = child}), do: child
  defp assignee_holder(row), do: row

  # The offered rows still on the page and still not started, in order.
  defp next_up_rows(nil, _assignments), do: []

  # Rows of another project (a sub-project finished from its own page).
  defp next_up_rows(%{rows: rows}, _assignments) when is_list(rows), do: rows

  defp next_up_rows(%{uuids: uuids}, assignments),
    do: Enum.filter(assignments, &(&1.uuid in uuids and &1.status in ["waiting", "todo"]))

  # Whether the dialog will release `row` on confirm: not kept idle, and
  # the viewer may change its status.
  defp next_up_release?(%{idle: idle, can: can}, row),
    do: row.uuid not in idle and get_in(can, [row.uuid, :release]) == true

  # What each listed row's notice carries: only the ticked people, and the
  # comment typed for it — taken from a row the viewer may release or comment
  # on. A row that goes on by itself and has none carries the Done's own note.
  defp next_up_overrides(next_up, notes, noted, goes_on) do
    notes = if is_map(notes), do: notes, else: %{}

    Map.new(next_up.uuids, fn uuid ->
      people = next_up.row_keys |> Map.get(uuid, []) |> keys_users()
      own = if uuid in noted, do: next_up_note(notes[uuid]), else: ""

      note =
        if own == "" and uuid in goes_on, do: Map.get(next_up, :done_note, ""), else: own

      {uuid, %{only: people, note: note}}
    end)
  end

  defp next_up_note(text) when is_binary(text),
    do: text |> String.trim() |> String.slice(0, 2_000)

  defp next_up_note(_), do: ""

  attr(:folded, :boolean, required: true)
  attr(:id, :string, required: true)
  # Tasks wait in the fold to be kept idle: its label says so.
  attr(:rows?, :boolean, default: false)
  slot(:inner_block, required: true)

  # A disclosure around the dialog's extras, or nothing around them. The
  # fields stay in the form either way, and it stays open over re-renders.
  defp next_up_fold(%{folded: true} = assigns) do
    ~H"""
    <details id={@id} phx-mounted={JS.ignore_attributes(["open"])}>
      <summary class="cursor-pointer select-none text-sm font-medium min-h-11 flex items-center gap-2">
        <.icon name="hero-chat-bubble-left-ellipsis" class="w-4 h-4" />
        {if @rows?,
          do: gettext("Keep a task waiting, notify or comment"),
          else: gettext("Notify / add a comment")}
      </summary>
      <div class="flex flex-col gap-3 pt-2">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  defp next_up_fold(assigns), do: ~H"{render_slot(@inner_block)}"

  # Confirm. `:complete` — the rows kept idle go back to waiting first (a
  # released one is never told), then the completion, then the releases;
  # `:release` — the one task. One hand-off pass (`Handoffs.batch/1`), so
  # each person is told once, naming the task just done; only the ticked
  # people, with the comment (`Handoffs.with_overrides/2`). Every right is
  # checked again now: one seen when the dialog opened is not trusted.
  #
  # All of it is ONE transaction (`in_one_write/1`): a completion that fails
  # after the kept-idle rows were put back must not leave them demoted, so
  # either everything is written or nothing is. A row that moved on since
  # the dialog opened (`:stale`) is left as it is and is no failure.
  defp confirm_subproject_next_up(socket, next_up, params) do
    case confirm_next_up(assign(socket, next_up: nil), nil, next_up, params["notes"]) do
      {:ok, socket, released} ->
        {socket, sent} = post_next_up_comments(socket, next_up, params["notes"])
        maybe_sync_and_reload({:ok, next_up_flash(socket, released, sent)})

      # Nothing was written, and this dialog comes once: it stays as filled in.
      # Always a message: no step of this mode answers `:stale`, a row that
      # moved on meanwhile is skipped (`release_next_up/4`).
      {:error, socket, message} ->
        keep_next_up(socket, next_up, params, message)
    end
  end

  defp confirm_next_up(socket, a, next_up, notes) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    # The dialog may have been open for minutes: closing the task is judged
    # on ticks asked now, and the whole write below is ONE transaction, where
    # the host is not asked.
    if next_up.mode == :complete and match?(%Assignment{}, a),
      do: SystemChecks.before_move(a, "done")

    project =
      next_up_project(socket, Map.get(next_up, :project_uuid, socket.assigns.project.uuid))

    rows = next_up_rows_from(socket, next_up)

    next_up = keep_held(next_up, project, a, rows)

    may? = &may_release_next_up?(scope, project, &1)

    # Asked again now: a right seen when the dialog opened is not trusted.
    may = for row <- rows, may?.(row), do: row.uuid

    noted =
      for row <- rows,
          row.uuid in may or may_comment_next_up?(socket, scope, project, row),
          do: row.uuid

    passes? = Handoffs.passes?(project)

    goes_on =
      for row <- rows, turn_block?(row) or (passes? and row.uuid not in may), do: row.uuid

    write = fn ->
      with :ok <- apply_next_up_people(socket, project, a, rows, next_up) do
        run_next_up(socket, a, rows, next_up, may?)
      end
    end

    Handoffs.with_overrides(next_up_overrides(next_up, notes, noted, goes_on), fn ->
      # What this very Done made ready in its own project is seen to inside
      # the confirm, so the comments written here go with it.
      {result, held} =
        Handoffs.holding_blocks(fn ->
          Handoffs.batch(fn -> in_one_write(socket, write) end)
        end)

      if match?({:ok, _, _}, result), do: answered(held, next_up, a, may)

      result
    end)
  end

  # A row the strict order holds again since the dialog opened (another step
  # before it was reopened) is as one kept idle: neither released nor handed to
  # the people picked for it. The Done stands.
  defp keep_held(next_up, project, a, rows) do
    with [_ | _] = waiting <- Enum.filter(rows, &(&1.status == "waiting")),
         true <- Order.enabled?(project.uuid) do
      # A sub-project that finished by itself is done already.
      closing =
        if next_up.mode == :complete, do: Handoffs.closed_by(a.project_uuid, a.uuid), else: []

      held = Gate.order_refusals(project.uuid, waiting, closing_together: closing)
      %{next_up | idle: Enum.uniq(next_up.idle ++ Map.keys(held))}
    else
      _ -> next_up
    end
  end

  # What the dialog asked about is as it answered. The rest goes on at once,
  # a row its viewer may no longer release included; what lies further up may
  # be what the next dialog asks about.
  defp answered(held, next_up, a, may) do
    offered = Enum.filter(offered_uuids(next_up), &(&1 in may))
    here = a && a.project_uuid
    note = Map.get(next_up, :done_note, "")

    {now, further} =
      held
      |> Enum.reject(&(Map.get(&1, :step_uuid) in offered))
      |> Enum.split_with(fn
        %{step_uuid: _, project_uuid: project_uuid} -> project_uuid == here
        %{link_uuid: uuid} -> uuid in next_up.uuids
      end)

    now
    |> Enum.map(fn
      %{step_uuid: _} = step when note != "" -> Map.put(step, :note, note)
      other -> other
    end)
    |> Handoffs.enter()

    Handoffs.hold_back(further)
  end

  # The rows a dialog lets its viewer release or keep.
  defp offered_uuids(%{uuids: uuids, can: can}),
    do: Enum.filter(uuids, &(get_in(can, [&1, :release]) == true))

  # Before anything moves: the people ADDED in a picker become assignees of
  # that task (the normal write path, so `Members.admit_assignees/3` adds
  # them to the project with the "you were added" notice), and a person
  # kept in a picker who cannot open the project yet is made a member — so
  # everyone shown is someone the notice can reach (the boss, 2026-11-18).
  defp apply_next_up_people(socket, project, a, rows, next_up) do
    actor = Activity.actor_uuid(socket)

    pickers =
      if(next_up.mode == :complete and match?(%Assignment{}, a),
        do: [{a, next_up.done_keys, next_up.done_defaults}],
        else: []
      ) ++
        Enum.map(rows, fn row ->
          # A row kept idle, or one this viewer may not release, is not
          # handed to anyone: its picker's additions are not applied
          # (codex, 2026-11-19).
          if next_up_release?(next_up, row) do
            {row, Map.get(next_up.row_keys, row.uuid, []),
             Map.get(next_up.row_defaults, row.uuid, [])}
          else
            {row, [], []}
          end
        end)

    Enum.reduce_while(pickers, :ok, fn {task, keys, defaults}, :ok ->
      # Both admissions write, log and notify, so they wait for the
      # transaction around this write to commit (hold_admission/1) — a
      # rollback admits nobody.
      hold_admission(fn -> admit_kept(project, keys -- (keys -- defaults), actor, task) end)

      case assign_added(task, keys -- defaults, actor) do
        :ok -> {:cont, :ok}
        :error -> {:halt, {:error, socket, gettext("Could not assign the people you added.")}}
      end
    end)
  end

  defp assign_added(%Assignment{child_project_uuid: nil} = task, added, actor) do
    # Only someone who can still be picked (the picker vets its picks; this
    # is the write's own check).
    added =
      Enum.filter(added, fn
        {kind, uuid} when kind in ~w(person team department) ->
          Assignees.describe_pick(kind, uuid) != nil

        _ ->
          false
      end)

    with [_ | _] <- added,
         %Assignment{} = fresh <- Projects.get_assignment(task.uuid),
         current = AssigneeSet.keys(fresh),
         wanted when wanted != current <- Enum.uniq(current ++ added) do
      case Projects.update_assignment_form(fresh, %{"assignees" => wanted},
             actor_uuid: actor,
             admit: false
           ) do
        {:ok, updated} ->
          # The admission writes, logs and notifies, so it waits for the
          # transaction around this write to commit (hold_admission/1).
          hold_admission(fn -> Members.admit_assignees(updated, current, actor_uuid: actor) end)

          # The change in the task's history, as the form's save records it.
          log_activity(:ok, fn ->
            Activity.log("projects.assignment_updated",
              actor_uuid: actor,
              resource_type: "assignment",
              resource_uuid: updated.uuid,
              tell: false,
              metadata: %{"changes" => PhoenixKitProjects.Changes.assignment(fresh, updated)}
            )
          end)

          :ok

        _ ->
          :error
      end
    else
      _ -> :ok
    end
  end

  defp assign_added(_task, _added, _actor), do: :ok

  # The assignees' own admission rule (`Members.admit_users/3`): never a
  # template, a deactivated or API-only account, or an existing seat.
  defp admit_kept(project, keys, actor, task) do
    Members.admit_users(project, keys_users(keys),
      actor_uuid: actor,
      log_metadata: %{
        "via" => "assignment",
        "task" => Assignment.label(task),
        "task_uuid" => task.uuid
      }
    )

    :ok
  end

  # A crafted confirm (or a picker change that slipped past the check)
  # adding someone without the right to assign: refused, nothing written.
  defp additions_refused?(socket, next_up) do
    added? =
      (next_up[:done_keys] || []) -- (next_up[:done_defaults] || []) != [] or
        Enum.any?(next_up[:row_keys] || %{}, fn {uuid, keys} ->
          keys -- Map.get(next_up[:row_defaults] || %{}, uuid, []) != []
        end)

    added? and not may_assign_now?(socket, next_up)
  end

  defp may_assign_now?(socket, next_up) do
    project =
      next_up_project(socket, Map.get(next_up, :project_uuid, socket.assigns.project.uuid))

    match?(%Project{}, project) and
      Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :assign_tasks)
  end

  # After a Done: its comment kept on the task's thread (when the project
  # has discussions; flagged so the thread does not tell its people a
  # second time), and the people picked told, the comment quoted. The
  # task's own assignee hears of it through the completion already.
  defp after_done(socket, %Assignment{} = a, %{mode: :complete} = next_up) do
    actor = Activity.actor_uuid(socket)
    note = Map.get(next_up, :done_note, "")
    fresh = Projects.get_assignment(a.uuid) || a

    told =
      next_up.done_keys
      |> keys_users()
      |> Kernel.--([actor, Activity.assignee_target_uuid(fresh)])

    if told != [] do
      Notices.notify("projects.assignment_completed", fresh,
        actor_uuid: actor,
        recipients: told,
        quote: if(note != "", do: note),
        metadata: %{"note" => note}
      )
    end

    post_done_note(socket, fresh, next_up, %{"handoff_note" => true})
  rescue
    _ -> {socket, 0}
  end

  defp after_done(socket, _a, _next_up), do: {socket, 0}

  defp post_done_note(socket, a, next_up, metadata) do
    actor = Activity.actor_uuid(socket)
    note = Map.get(next_up, :done_note, "")

    posted? =
      note != "" and is_binary(actor) and
        may_comment_next_up?(
          socket,
          socket.assigns[:phoenix_kit_current_scope],
          next_up_project(socket, next_up.project_uuid),
          a
        ) and
        match?(
          {:ok, _},
          "assignment"
          |> PhoenixKitComments.create_comment(a.uuid, actor, %{
            content: PhoenixKitProjects.RefText.expand(note),
            metadata: metadata
          })
          |> notify_mentions(actor)
        )

    if posted?, do: {load_comment_counts(socket), 1}, else: {socket, 0}
  rescue
    _ -> {socket, 0}
  end

  defp run_next_up(socket, _a, rows, %{mode: :release} = next_up, may?) do
    with {:ok, released} <- release_next_up(socket, rows, next_up, may?),
         do: {:ok, socket, released}
  end

  defp run_next_up(socket, a, rows, %{mode: :complete} = next_up, may?),
    do: complete_and_release(socket, a, rows, next_up, may?)

  # After a sub-project finished by itself: the kept-idle rows back to
  # waiting, the rest released. The sub-project's row is done already.
  defp run_next_up(socket, _link, rows, %{mode: :subproject} = next_up, may?) do
    idle = Enum.filter(rows, &(&1.uuid in next_up.idle and &1.status == "todo" and may?.(&1)))

    with :ok <- set_each_readiness(socket, idle, "waiting"),
         {:ok, released} <- release_next_up(socket, rows, next_up, may?) do
      {:ok, socket, released}
    else
      :error -> {:error, socket, gettext("Could not update task.")}
    end
  end

  defp complete_and_release(socket, a, rows, next_up, may?) do
    idle = Enum.filter(rows, &(&1.uuid in next_up.idle and &1.status == "todo" and may?.(&1)))

    with :ok <- set_each_readiness(socket, idle, "waiting"),
         below = Outline.open_below(a, current_person_uuid(socket)),
         {:ok, socket} <- complete_assignment(socket, a, below),
         {:ok, released} <- release_next_up(socket, rows, next_up, may?) do
      {:ok, socket, released}
    else
      {:error, %Phoenix.LiveView.Socket{} = socket, msg} -> {:error, socket, msg}
      :error -> {:error, socket, gettext("Could not update task.")}
    end
  end

  defp release_next_up(socket, rows, next_up, may?) do
    rows
    |> Enum.filter(
      &(&1.uuid not in next_up.idle and &1.status == "waiting" and may?.(&1) and
          (next_up.mode == :release or not turn_block?(&1) or Handoffs.due?(&1)))
    )
    |> Enum.reduce_while({:ok, 0}, fn row, {:ok, n} ->
      case set_readiness(socket, row, "todo") do
        :ok -> {:cont, {:ok, n + 1}}
        :stale -> {:cont, {:ok, n}}
        :error -> {:halt, :error}
      end
    end)
  end

  # The first failure stops the rest: the transaction around it is lost.
  defp set_each_readiness(socket, rows, to) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      if set_readiness(socket, row, to) == :error, do: {:halt, :error}, else: {:cont, :ok}
    end)
  end

  # Runs a step of several writes as one transaction. The broadcasts wait
  # for the commit (`ProjectsPubSub.after_commit/1`), and so do the
  # activity entries — through them core's notices and the task's people
  # are told — written only once the change is real; a failure's own
  # entry is written either way. On a rollback the hand-offs collected so
  # far are dropped (`Handoffs.discard/0`): nobody hears of what did not
  # happen. `fun` answers `{:ok, socket, value}` or `{:error, socket, msg}`.
  @held_logs :pkp_show_held_activity
  @held_admissions :pkp_show_held_admissions

  defp in_one_write(socket, fun) do
    Process.put(@held_logs, [])
    Process.put(@held_admissions, [])

    result =
      try do
        ProjectsPubSub.after_commit(fn ->
          case fun.() do
            {:ok, socket, value} -> {:ok, {socket, value}}
            {:error, socket, msg} -> {:error, {socket, msg}}
          end
        end)
      catch
        kind, reason ->
          Process.delete(@held_logs)
          Process.delete(@held_admissions)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    committed? = match?({:ok, _}, result)

    # Admissions held while the write ran go first: they write, log and
    # notify, so they run only now that the transaction has committed —
    # and before the held logs, whose notices reach the people just
    # admitted. A rollback drops everything.
    for fun <- Enum.reverse(Process.delete(@held_admissions) || []),
        committed?,
        do: fun.()

    for {kind, log} <- Enum.reverse(Process.delete(@held_logs) || []),
        committed? or kind == :failed,
        do: log.()

    case result do
      {:ok, {socket, value}} ->
        {:ok, socket, value}

      {:error, {%Phoenix.LiveView.Socket{} = socket, msg}} ->
        Handoffs.discard()
        {:error, socket, msg}

      {:error, _reason} ->
        Handoffs.discard()
        {:error, socket, gettext("Could not update task.")}
    end
  end

  # An activity entry, held while `in_one_write/1` runs (see there).
  defp log_activity(kind, fun) when kind in [:ok, :failed] do
    case Process.get(@held_logs) do
      held when is_list(held) -> Process.put(@held_logs, [{kind, fun} | held])
      _ -> fun.()
    end

    :ok
  end

  # An admission (a new seat, its history row, its "you were added" notice),
  # held while `in_one_write/1` runs: it writes, logs and notifies, none of
  # which belongs inside a transaction that can still roll back. Flushed
  # once the write has committed — a rollback drops it.
  defp hold_admission(fun) do
    case Process.get(@held_admissions) do
      held when is_list(held) -> Process.put(@held_admissions, [fun | held])
      _ -> fun.()
    end

    :ok
  end

  # Releases a waiting task ("can be started" — `Handoffs` tells its people)
  # or puts one back to idle (nobody told). The row is the history; the
  # notice is the hand-off's, so this entry names no target.
  defp set_readiness(socket, %Assignment{} = a, to) when to in ["waiting", "todo"] do
    action =
      if to == "todo", do: "projects.assignment_made_ready", else: "projects.assignment_made_idle"

    case Projects.update_assignment_status(a, %{status: to}, expect: a.status) do
      {:ok, _} ->
        log_activity(:ok, fn ->
          Activity.log(action,
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "assignment",
            resource_uuid: a.uuid,
            metadata: %{"task" => Assignment.label(a), "from" => a.status, "to" => to},
            tell: false
          )
        end)

        :ok

      # Moved on since `a` was read (started meanwhile): left as it is.
      {:error, :stale} ->
        :stale

      {:error, _} ->
        log_activity(:failed, fn ->
          Activity.log_failed(action,
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "assignment",
            resource_uuid: a.uuid,
            metadata: %{"task" => Assignment.label(a)}
          )
        end)

        :error
    end
  end

  defp readiness_reload(socket, :stale), do: socket |> put_stale_flash() |> load_assignments()
  defp readiness_reload(socket, _result), do: load_assignments(socket)

  # Each comment is kept on its task's thread too, when the project has
  # discussions — flagged as a hand-off note, so the thread does not tell
  # the task's people a second time (the notice already quoted it to the
  # ticked ones; the unticked are told nothing).
  defp post_next_up_comments(socket, %{uuids: _} = next_up, notes) when is_map(notes) do
    actor = Activity.actor_uuid(socket)
    scope = socket.assigns[:phoenix_kit_current_scope]

    project =
      next_up_project(socket, Map.get(next_up, :project_uuid, socket.assigns.project.uuid))

    rows = Map.new(next_up_rows_from(socket, next_up), &{&1.uuid, &1})

    posted =
      for {uuid, text} <- notes,
          %Assignment{} = row <- [Map.get(rows, uuid)],
          text = next_up_note(text),
          text != "",
          is_binary(actor),
          may_comment_next_up?(socket, scope, project, row),
          match?(
            {:ok, _},
            "assignment"
            |> PhoenixKitComments.create_comment(uuid, actor, %{
              content: PhoenixKitProjects.RefText.expand(text),
              metadata: %{"handoff_note" => true}
            })
            |> notify_mentions(actor)
          ),
          do: uuid

    socket = if posted == [], do: socket, else: load_comment_counts(socket)
    {socket, length(posted)}
  end

  defp post_next_up_comments(socket, _next_up, _notes), do: {socket, 0}

  # Removes one task with its notices and history line; the caller
  # reloads.
  defp do_remove_assignment(socket, a) do
    case remove_task(socket, a) do
      {:ok, socket} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Task deleted."))
         |> sync_project_completion()
         |> load_assignments()}

      {:error, socket} ->
        {:noreply, put_flash(socket, :error, gettext("Could not delete task."))}
    end
  end

  # Deleting the task would take a whole project along (`delete_assignment/1`
  # tears a sub-project row's project down) behind a question that counts it
  # as one subtask. Its own row says what deleting it does.
  defp subproject_below_message,
    do: gettext("A sub-project sits under this task. Move it out or delete it on its own first.")

  defp remove_task(socket, %Assignment{uuid: uuid} = a) do
    case PhoenixKitProjects.Notices.removing(a, Activity.actor_uuid(socket), fn ->
           Projects.delete_assignment(a)
         end) do
      {:ok, _} ->
        # The task is gone now: the row names its project itself, so the
        # project's History still finds it.
        Activity.log("projects.assignment_removed",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "assignment",
          resource_uuid: uuid,
          metadata: %{"task" => Assignment.label(a), "project_uuid" => a.project_uuid}
        )

        recompute_owning_subproject(socket, a)
        {:ok, WebHelpers.notify_deleted(socket, :assignment, uuid)}

      {:error, _} ->
        Activity.log_failed("projects.assignment_removed",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "assignment",
          resource_uuid: uuid,
          metadata: %{"task" => Assignment.label(a)}
        )

        {:error, socket}
    end
  end

  # A step of a block is judged and told in its own project, and is not among
  # this page's rows: the dialog keeps it.
  defp release_dialog(socket, a) do
    project = next_up_project(socket, a.project_uuid)
    %{build_next_up(socket, :release, a, [a], false, project) | rows: [a]}
  end

  # The offered rows as they are now: from this page's list, or read again
  # when the dialog keeps them (another project's, the one task released).
  defp next_up_rows_from(_socket, %{rows: rows, uuids: uuids}) when is_list(rows),
    do: fresh_next_up_rows(uuids)

  defp next_up_rows_from(socket, %{uuids: uuids}),
    do: Enum.filter(socket.assigns[:assignments] || [], &(&1.uuid in uuids))

  # The one task a release asked about was not there to release any more.
  defp next_up_written(socket, %{mode: :release}, 0), do: {:error, socket, :stale}
  defp next_up_written(socket, _next_up, _released), do: {:ok, socket}

  defp next_up_flash(socket, 0, 0), do: socket

  defp next_up_flash(socket, released, sent) do
    message =
      [
        released > 0 &&
          ngettext(
            "1 task can be started now.",
            "%{count} tasks can be started now.",
            released
          ),
        sent > 0 && ngettext("1 comment sent.", "%{count} comments sent.", sent)
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" ")

    put_flash(socket, :info, message)
  end

  defp current_person_uuid(socket) do
    case Activity.actor_uuid(socket) do
      nil ->
        nil

      user_uuid ->
        case PhoenixKitProjects.People.get_person_by_user_uuid(user_uuid, preload: []) do
          %{uuid: uuid} -> uuid
          _ -> nil
        end
    end
  rescue
    _ -> nil
  end

  defp maybe_sync_and_reload({:ok, socket}) do
    {:noreply, socket |> sync_project_completion() |> load_assignments()}
  end

  defp maybe_sync_and_reload({:error, socket, :stale}) do
    {:noreply, socket |> put_stale_flash() |> load_assignments()}
  end

  defp maybe_sync_and_reload({:error, socket, msg}) do
    {:noreply, put_flash(socket, :error, msg)}
  end

  # A step refused because the task's status changed after the page read
  # it (another tab, a colleague, the API): said, and the page reloaded so
  # the next click is made on what is really there.
  defp put_stale_flash(socket),
    do: put_flash(socket, :error, HeldDone.changed_text())

  # A Done on a closed task writes nothing: who closed it, and when, stays.
  defp already_done(socket, a),
    do: {:noreply, socket |> say(HeldDone.already_text(a)) |> load_assignments()}

  # A confirm that wrote nothing leaves its dialog as it was filled in, with the
  # reason inside it: a flash would sit under it, and what was typed would go.
  defp keep_next_up(socket, next_up, params, message) do
    notes = if is_map(params["notes"]), do: params["notes"], else: %{}

    kept = %{
      error: message,
      done_note: next_up_note(params["done_note"]),
      notes: Map.new(notes, fn {uuid, text} -> {uuid, next_up_note(text)} end)
    }

    {:noreply, assign(socket, next_up: Map.merge(next_up, kept))}
  end

  # Somebody closed the task while its Done dialog stood open: said, and the
  # comment typed in it is kept. As an ordinary comment: no completion of
  # this person's carries it to the task's people.
  defp next_up_overtaken(socket, uuid, next_up, params) do
    case scoped_assignment(socket, uuid) do
      %Assignment{status: "done"} = a when next_up.mode == :complete ->
        {socket, _} = post_done_note(socket, a, next_up, %{})
        already_done(socket, a)

      %Assignment{status: "done"} ->
        {:noreply, load_assignments(socket)}

      %Assignment{} when next_up.mode == :complete ->
        socket |> load_assignments() |> keep_next_up(next_up, params, HeldDone.changed_text())

      _ ->
        maybe_sync_and_reload({:error, socket, :stale})
    end
  end

  # Every error of the changeset, each field by its label and each message
  # translated through core's "errors" domain, which owns Ecto's messages
  # (`WebHelpers.changeset_error_text/3`).
  defp error_summary(cs, fallback),
    do: WebHelpers.changeset_error_text(cs, fallback, all: true)

  # When a mutated assignment belongs to an embedded sub-project (its row is
  # rendered inset in the expand panel, V127), recompute that child's project so
  # the rollup climbs to the shown project's linking row. A no-op for normal
  # tasks (`sync_project_completion/1` already recomputes the shown project).
  defp recompute_owning_subproject(socket, %{project_uuid: pid}) do
    if pid != socket.assigns.project.uuid do
      Projects.recompute_project_completion(pid)
    end

    :ok
  end

  defp sync_project_completion(socket) do
    case Projects.recompute_project_completion(socket.assigns.project.uuid) do
      {:completed, project} ->
        Activity.log("projects.project_completed",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata: %{"name" => project.name}
        )

        socket
        |> assign(project: project)
        |> put_flash(:info, completed_text(project))

      {:reopened, project} ->
        Activity.log("projects.project_reopened",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata: %{"name" => project.name}
        )

        assign(socket, project: project)

      {:unchanged, _} ->
        socket

      _ ->
        socket
    end
  end

  # A block that ends is not the project ending.
  defp completed_text(project) do
    case Projects.parent_chain(project.uuid) do
      [] ->
        gettext("All tasks done — project completed!")

      _above ->
        gettext("All tasks of “%{block}” are done.",
          block: Project.localized_name(project, L10n.current_content_lang())
        )
    end
  end

  # "AI notes", with how many and the tokens reported when there are any.
  defp ai_notes_label(0, 0), do: gettext("AI notes")

  defp ai_notes_label(count, tokens) do
    [gettext("AI notes"), count > 0 && to_string(count), tokens > 0 && format_tokens(tokens)]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  # Looks up an assignment and verifies it belongs to the project the
  # user is currently viewing. Prevents an admin on project A from
  # mutating assignments in project B by crafting event params.
  # The single task-card row, shared by the main timeline and the inset
  # sub-project task lists (V127) — "no reason to make them different".
  # `@draggable` gates the sortable wiring + drag handle (off for inset child
  # tasks, which reorder on their own page). Child-task events work because
  # `scoped_assignment/2` accepts any displayed assignment and
  # `update_assignment_with_activity/5` recomputes the assignment's own project.
  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  # The viewer, for resolving @/# mentions in a task's description. Optional
  # so a caller that forgets it degrades to "sees nothing private" rather
  # than crashing.
  attr(:scope, :any, default: nil)
  attr(:draggable, :boolean, default: true)
  attr(:is_template, :boolean, required: true)
  attr(:project, :map, required: true)
  # The hub gate map (@fx) — chips inside the card are feature-gated.
  attr(:fx, :map, required: true)
  attr(:embed_mode, :atom, required: true)
  attr(:editing_duration_uuid, :string, default: nil)
  attr(:comments_enabled, :boolean, default: false)
  attr(:assignment_comment_counts, :map, default: %{})
  attr(:deps_by_assignment, :map, default: %{})
  attr(:held_by, :map, default: %{})
  # Tasks with a connection: only they get the trace button (`PkpLinks`).
  attr(:linked, :any, default: MapSet.new())
  attr(:ledger_minutes, :map, default: %{})
  attr(:ledger_ai_minutes, :map, default: %{})
  attr(:ledger_tokens, :map, default: %{})
  attr(:assignment_note_counts, :map, default: %{})
  attr(:assignment_labels, :map, default: %{})
  # Who has each task, as faces (`Assignees.faces/2`), keyed by uuid.
  attr(:faces, :map, default: %{})
  # The descriptions' pictures, read for the page (`row_image_urls/2`).
  attr(:image_urls, :map, default: %{})
  # How many rows sit under it (deleted with it — the delete question says so).
  attr(:below, :integer, default: 0)
  # The outline bits of a row (`OutlineList`): permissions, the "3 of 7" of
  # a task with subtasks, folded or not, and whether its title takes the
  # cursor (a row just added). Nil on rows drawn outside the list.
  attr(:ol, :map, default: nil)
  # The rows' conditions (`load_checks/4`) and the rows whose list is open;
  # nil where a caller draws no conditions.
  attr(:ck, :map, default: nil)
  attr(:ck_open, :any, default: MapSet.new())
  # What holds the row's next step back (`Web.GateHints`); nil where a caller
  # judges nothing in advance.
  attr(:gate, :map, default: nil)
  # The rows the viewer may move (`load_movable/1`).
  attr(:movable, :any, default: MapSet.new())
  # False for someone who moves only their own tasks (`load_floor_moves/1`).
  attr(:floor_moves, :boolean, default: true)
  # What may be drawn for this viewer (`load_rights/1`).
  attr(:rights, :any, default: :all)
  # The viewer's held Dones and the projects `quick_done` acts on (`load_quick_done/1`).
  attr(:held_done, :any, default: MapSet.new())
  attr(:quick, :any, default: MapSet.new())
  # The strict order acts on its project: its status says what it waits for.
  attr(:strict?, :boolean, default: false)

  defp task_body(assigns) do
    assigns =
      assign(assigns,
        held?: held_done?(assigns.held_done, assigns.a),
        may_log?:
          MapSet.member?(assigns.movable, assigns.a.uuid) or
            offer?(assigns.rights, assigns.a.project_uuid, :log_time),
        may_edit?: offer?(assigns.rights, assigns.a.project_uuid, :edit_tasks),
        may_track?: offer?(assigns.rights, assigns.a.project_uuid, :update_status)
      )

    assigns =
      assign(assigns,
        may_progress?: assigns.may_track? or MapSet.member?(assigns.movable, assigns.a.uuid)
      )

    ~H"""
    <%!-- Two columns (the boss, 2026-11-02: the second row started further
         left than the first, under the handle): the drag handle runs the
         card's full height, and both rows start at the same edge. Row 1 is
         the title, with the ref, the icons and ⋮ at its end; row 2 the
         status, the deadline and who has it, the time at its far end. --%>
    <div
      class="card-body relative py-3 px-4 gap-3 max-sm:py-1 max-sm:pr-1 max-sm:gap-2 flex-row rounded-[inherit] cursor-pointer"
      data-pkp-card={@a.uuid}
      data-pkp-card-open
    >
      <%!-- Filled by `PkpLinks` while a connected task is hovered or traced
           ("Waits on", "Unlocks", "Earlier", "Later"): a tab on the card's
           top-left edge, out of the row's flow, so nothing in the row moves
           when it comes and goes. --%>
      <span data-pkp-rel={@a.uuid}></span>
      <span
        :if={@draggable}
        class="pk-drag-handle cursor-grab self-stretch -my-3 max-sm:-my-1 -ml-2 px-1 flex items-center text-base-content/40 hover:text-base-content hover:bg-base-200/60 rounded-l-[inherit] shrink-0"
        title={gettext("Drag to reorder")}
      >
        <.icon name="hero-bars-3" class="w-4 h-4" />
      </span>
      <div class="flex flex-col gap-2 max-sm:gap-0 min-w-0 flex-1">
      <%!-- Title row --%>
          <div class="flex items-center justify-between gap-1 sm:gap-2" data-row-title>
            <div class="flex items-center gap-2 min-w-0 flex-1">
              <button
                :if={@ol && @ol.count}
                type="button"
                phx-click="outline_fold"
                phx-value-uuid={@a.uuid}
                class="btn btn-ghost btn-xs btn-circle shrink-0 max-sm:min-h-11 max-sm:min-w-11"
                title={if @ol.folded, do: gettext("Show subtasks"), else: gettext("Hide subtasks")}
                aria-label={if @ol.folded, do: gettext("Show subtasks"), else: gettext("Hide subtasks")}
                aria-expanded={to_string(not @ol.folded)}
              >
                <.icon name={if @ol.folded, do: "hero-chevron-right", else: "hero-chevron-down"} class="w-4 h-4" />
              </button>
              <%!-- A repeating task: a small ↻ before its title, the rule as
                   its tooltip (`Repeats`). --%>
              <span
                :if={@a.repeat_rule}
                class="shrink-0 text-base-content/50"
                title={Repeats.label(@a.repeat_rule)}
                aria-label={Repeats.label(@a.repeat_rule)}
                data-repeat
              >
                ↻
              </span>
              <%!-- A task's title opens the task (the boss, 2026-11-18:
                   "you click on the title and you go into the task"). It is
                   a text box only while it is the row being typed — after a
                   Tab or a split line kept the cursor on it; new tasks are
                   typed in the draft line. Renaming is the pencil in the
                   task's popup. --%>
              <%= if @ol != nil and @ol.can.edit and @ol.focus and not @is_template and @a.task != nil do %>
                <OutlineList.title_input a={@a} can={@ol.can} focus={@ol.focus} fresh={@ol.fresh} />
                <span
                  :if={@ol.count}
                  class="badge badge-sm badge-outline shrink-0"
                  title={gettext("Subtasks done")}
                >
                  {@ol.count.done}/{@ol.count.total}
                </span>
              <% else %>
              <span :if={@ol && @ol.count} class="badge badge-sm badge-outline shrink-0">
                {@ol.count.done}/{@ol.count.total}
              </span>
              <%!-- The title opens the task's view (reading, the next step,
                   the conversation); the row menu's Edit opens the form. --%>
              <.smart_link
                navigate={Paths.view_assignment(@a.project_uuid, @a.uuid)}
                emit={
                  {PhoenixKitProjects.Web.AssignmentViewLive, view_session(@a)}
                }
                embed_mode={@embed_mode}
                class="font-medium min-w-0 text-left link link-hover break-words max-sm:line-clamp-2 max-sm:leading-snug sm:truncate"
                data-pkp-open
              >
                {TaskSchema.localized_title(@a.task, L10n.current_content_lang())}
              </.smart_link>
              <% end %>
            </div>

            <div class="flex items-center gap-1 shrink-0 max-sm:justify-end max-sm:[&_.btn]:min-h-11 max-sm:[&_.btn]:min-w-11">
              <%!-- The ID copies itself; the rest of the card opens the task
                   (Max, 2026-11-26). --%>
              <.ref_chip
                :if={not @is_template and Refs.task_ref(@project.key, @a.number)}
                ref={Refs.task_ref(@project.key, @a.number)}
                class="opacity-70 hover:opacity-100 max-sm:hidden"
              />
              <%= if not @is_template do %>
                <%!-- Connections are never written on the card: hovering
                     hints at the direct ones, this traces the whole chain
                     (`PkpLinks`, in the browser — no round-trip). --%>
                <button
                  :if={@fx.dependencies and MapSet.member?(@linked, @a.uuid)}
                  type="button"
                  data-pkp-trace={@a.uuid}
                  aria-pressed="false"
                  class="btn btn-ghost btn-xs btn-square text-base-content/50 max-sm:hidden"
                  aria-label={gettext("Trace the chain of “%{task}”", task: Assignment.label(@a, L10n.current_content_lang()))}
                  title={gettext("Trace everything before and after it")}
                >
                  <.icon name="hero-share" class="w-4 h-4" />
                </button>
              <% end %>

              <% a_comment_count = Map.get(@assignment_comment_counts, @a.uuid, 0) %>
              <%!-- The task's comments are in the task's own popup, on their
                   tab (the boss, 2026-11-18: one popup per task). --%>
              <.smart_link
                :if={@comments_enabled and not @is_template}
                navigate={Paths.view_assignment(@a.project_uuid, @a.uuid) <> "?tab=comments"}
                emit={{PhoenixKitProjects.Web.AssignmentViewLive, Map.put(view_session(@a), "tab", "comments")}}
                embed_mode={@embed_mode}
                class="btn btn-ghost btn-xs gap-1 max-sm:hidden"
                title={gettext("Open comments")}
                data-row-comments
              >
                <.icon name="hero-chat-bubble-left" class="w-3.5 h-3.5" />
                <span :if={a_comment_count > 0} class="badge badge-xs badge-primary">{a_comment_count}</span>
              </.smart_link>
              <% a_note_count = Map.get(@assignment_note_counts, @a.uuid, 0) %>
              <% a_tokens = Map.get(@ledger_tokens, @a.uuid, 0) %>
              <%!-- The row stays simple (the boss, 2026-10-29): the next step
                   and the agent's notes are in the ⋮ menu; the status badge
                   on the left says where the task is. The step has a button
                   on the row only where the strict order or Done without
                   questions acts (`row_action/1`). A waiting task is
                   released first — "Ready to start" asks who to tell and
                   takes a comment; a released one is started or done. A
                   status outside the vocabulary (legacy or hand-edited data)
                   gets no step. --%>
              <.row_menu id={"assignment-menu-#{@dom}"}>
                <%!-- What a phone's row has no room for. --%>
                <.row_menu_group item_class="sm:hidden">
                  <.table_row_menu_button
                    :if={not @is_template and Refs.task_ref(@project.key, @a.number)}
                    data-pkp-copy={Refs.task_ref(@project.key, @a.number)}
                    data-copied={gettext("Copied")}
                    icon="hero-clipboard-document"
                    label={Refs.task_ref(@project.key, @a.number)}
                  />
                  <.smart_menu_link
                    :if={@comments_enabled and not @is_template}
                    navigate={Paths.view_assignment(@a.project_uuid, @a.uuid) <> "?tab=comments"}
                    emit={{PhoenixKitProjects.Web.AssignmentViewLive, Map.put(view_session(@a), "tab", "comments")}}
                    embed_mode={@embed_mode}
                    icon="hero-chat-bubble-left"
                    label={if a_comment_count > 0, do: "#{gettext("Open comments")} (#{a_comment_count})", else: gettext("Open comments")}
                  />
                  <.table_row_menu_button
                    :if={@fx.progress and not @is_template and not @a.track_progress and @may_track?}
                    phx-click="toggle_tracking"
                    phx-value-uuid={@a.uuid}
                    phx-disable-with={gettext("Saving…")}
                    icon="hero-chart-bar"
                    label={gettext("Track %")}
                  />
                  <.table_row_menu_divider />
                </.row_menu_group>
                <%!-- One way to move a task: the status popup, the same
                     coloured choices as the task's form (the boss,
                     2026-10-30 — a menu item naming the next step read
                     unlike the status it led to). Done still asks "next
                     up", a release still asks who to tell. --%>
                <%= if not @is_template and not @held? and offers_moves?(@floor_moves, @movable, @a) and @a.status in ~w(waiting todo in_progress done) do %>
                  <.status_submenu a={@a} dom={@dom} choices={AssignmentStatusBadge.choices(@a, @fx)} hints={gate_row(@gate, @a)} />
                  <.commented_done_item a={@a} dom={@dom} quick={@quick} fx={@fx} hints={gate_row(@gate, @a)} />
                  <.table_row_menu_divider />
                <% end %>
                <.smart_menu_link
                  :if={@may_edit?}
                  navigate={Paths.edit_assignment(@a.project_uuid, @a.uuid)}
                  emit={{PhoenixKitProjects.Web.AssignmentFormLive, %{"live_action" => "edit", "project_id" => @a.project_uuid, "id" => @a.uuid}}}
                  embed_mode={@embed_mode}
                  icon="hero-pencil"
                  label={gettext("Edit")}
                />
                <%!-- The card's trace, from the menu too; it stays on until
                     pressed again (Max, 2026-11-27). Handled in the browser
                     by `PkpLinks`, which also swaps the label. --%>
                <.table_row_menu_button
                  :if={not @is_template and @fx.dependencies and MapSet.member?(@linked, @a.uuid)}
                  data-pkp-trace={@a.uuid}
                  data-trace-start={gettext("Trace connections")}
                  data-trace-stop={gettext("Stop tracing")}
                  icon="hero-share"
                  label={gettext("Trace connections")}
                />
                <.dependency_menu_items
                  :if={@strict? and @fx.dependencies}
                  task={@a}
                  deps={Map.get(@deps_by_assignment, @a.uuid, [])}
                  can_edit={@may_edit?}
                />
                <.table_row_menu_button
                  :if={@fx.ledger and not @is_template and @may_log?}
                  phx-click="open_log_time"
                  phx-value-uuid={@a.uuid}
                  icon="hero-play-circle"
                  label={gettext("Log time")}
                />
                <%!-- The notes thread (`TaskNotes`): what an agent wrote while
                     working, apart from the discussion, with the tokens it
                     reported. Same drawer as the comments, its own anchor. --%>
                <.smart_menu_link
                  :if={@comments_enabled and not @is_template}
                  navigate={Paths.view_assignment(@a.project_uuid, @a.uuid) <> "?tab=notes"}
                  emit={{PhoenixKitProjects.Web.AssignmentViewLive, Map.put(view_session(@a), "tab", "notes")}}
                  embed_mode={@embed_mode}
                  icon="hero-cpu-chip"
                  label={ai_notes_label(a_note_count, a_tokens)}
                />
                <%!-- Nesting by the menu (Max and the panel, 2026-11-25: a card
                     offered no way to make a task a subtask but a drag that
                     could not). The precise one-level moves; the drag sets
                     any level. Only where the move is possible. --%>
                <.table_row_menu_button
                  :if={@draggable and @ol && @ol.can.edit && @ol.can.nest && @ol[:nest_in]}
                  phx-click="outline_nest"
                  phx-value-id={@a.uuid}
                  phx-value-dir="in"
                  icon="hero-arrow-right"
                  label={gettext("Make it a subtask of the task above")}
                />
                <.table_row_menu_button
                  :if={@draggable and @ol && @ol.can.edit && is_binary(@a.parent_uuid)}
                  phx-click="outline_nest"
                  phx-value-id={@a.uuid}
                  phx-value-dir="out"
                  icon="hero-arrow-left"
                  label={gettext("Move it out a level")}
                />
                <.table_row_menu_divider />
                <%!-- More complexity than a task holds (the boss,
                     2026-10-30): the same row becomes a sub-project, its
                     subtasks the sub-project's tasks (`TaskConversion`). --%>
                <.table_row_menu_button
                  :if={
                    @fx.subprojects and not @is_template and is_nil(@a.parent_uuid) and @may_edit? and
                      offer?(@rights, @a.project_uuid, :create_tasks)
                  }
                  {ConfirmAction.ask("make_subproject",
                    uuid: @a.uuid,
                    title: gettext("Make “%{title}” a sub-project?", title: Assignment.label(@a, L10n.current_content_lang())),
                    message:
                      @below > 0 &&
                        ngettext(
                          "Its subtask becomes the sub-project's task. Its comments, files, time and connections stay with it.",
                          "Its %{count} subtasks become the sub-project's tasks. Its comments, files, time and connections stay with it.",
                          @below
                        ),
                    confirm: gettext("Make it a sub-project")
                  )}
                  icon="hero-rectangle-stack"
                  label={gettext("Make it a sub-project")}
                />
                <.table_row_menu_divider />
                <%!-- Deleting, so "Delete" — "Remove" is for taking
                     something off without deleting it. --%>
                <.table_row_menu_button
                  :if={offer?(@rights, @a.project_uuid, :delete_tasks)}
                  {ConfirmAction.ask("remove_assignment",
                    uuid: @a.uuid,
                    title: gettext("Delete task “%{title}”?", title: Assignment.label(@a, L10n.current_content_lang())),
                    message:
                      @below > 0 &&
                        ngettext("Its subtask is deleted too.", "Its %{count} subtasks are deleted too.", @below),
                    confirm: gettext("Delete")
                  )}
                  icon="hero-trash"
                  label={gettext("Delete")}
                  variant="error"
                />
              </.row_menu>
            </div>
          </div>

          <%!-- Description --%>
          <% lang = L10n.current_content_lang() %>
          <% shown_desc = Assignment.localized_description(@a, lang) || TaskSchema.localized_description(@a.task, lang) %>
          <div :if={shown_desc} class="text-base-content/60">
            <.rich_text text={shown_desc} scope={@scope} holder={@a} urls={@image_urls} compact class="max-sm:line-clamp-1" />
          </div>

          <%!-- Meta row: duration, assignee, completed by. Each chip is
               feature-gated via @fx (Step 4 enforcement threading). --%>
          <div class="flex flex-wrap items-center gap-2 max-sm:gap-y-0.5 text-xs">
              <%= if @held? do %>
                <.held_done a={@a} id={"row-held-#{@dom}"} />
              <% else %>
              <.row_status a={@a} dom={@dom} fx={@fx} is_template={@is_template} movable={@movable} floor_moves={@floor_moves} hints={gate_row(@gate, @a)} />
            <.row_action a={@a} dom={@dom} fx={@fx} is_template={@is_template} movable={@movable} hints={gate_row(@gate, @a)} next?={next_on_row?(@strict?, @quick, @a)} />
              <% end %>
              <.check_counter
                :if={@ck}
                id={"check-counter-#{@dom}"}
                controls={"checks-#{@dom}"}
                row_uuid={@a.uuid}
                checks={Map.get(@ck.rows, @a.uuid, [])}
                open?={MapSet.member?(@ck_open, @a.uuid)}
                template?={@is_template}
              />
              <%!-- Work that started and then had something before it
                   reopened is ON HOLD — derived, never stored: it clears
                   itself when what it waits on is done again. Beside the
                   status rather than on a row of its own (the boss,
                   2026-10-30); the tasks it waits for are named in the
                   tooltip. --%>
              <% open_deps = Map.get(@held_by, @a.uuid, []) %>
              <span
                :if={@fx.dependencies and @a.status == "in_progress" and open_deps != []}
                class="badge badge-warning badge-sm gap-1 shrink-0"
                title={
                  AssignmentStatusBadge.on_hold_waiting_label(
                    Enum.map_join(
                      open_deps,
                      ", ",
                      &gettext("“%{task}”",
                        task: Assignment.label(&1.depends_on, L10n.current_content_lang())
                      )
                    ),
                    Assignment.subproject?(@a)
                  )
                }
              >
                <.icon name="hero-pause-circle" class="w-3.5 h-3.5" />
                {AssignmentStatusBadge.on_hold_label(Assignment.subproject?(@a))}
              </span>

            <%!-- The deadline is the promise and the one thing that turns a
                 row red; the planned days are a plan and stay neutral
                 (the boss, 2026-10-29). "Waiting on" and "from …" are no
                 longer said on the row: the status says where it is. --%>
            <%= if @fx[:dates] != false do %>
              <.row_deadline a={@a} dom={@dom} can_edit={row_can_edit?(@ol, @is_template)} />
              <.planned_chip a={@a} />
            <% end %>
            <.row_assignees :if={@fx.assignees} a={@a} dom={@dom} faces={@faces[@a.uuid]} />
            <%!-- Priority: only non-normal wears a badge (calm cards). --%>
            <span
              :if={@fx.priorities and @a.priority != "normal"}
              class={["badge badge-sm gap-1", priority_class(@a.priority)]}
            >
              <.icon name="hero-flag" class="w-3 h-3" /> {priority_label(@a.priority)}
            </span>

            <span
              :for={label <- Map.get(@assignment_labels, @a.uuid, [])}
              :if={@fx.labels}
              class={["badge badge-sm", label.color]}
            >
              {label.name}
            </span>

            <%!-- Only the exception is said: weekdays only is the usual case. --%>
            <span
              :if={@fx.scheduling and task_counts_weekends?(@a, @project)}
              class="badge badge-sm gap-1 badge-info badge-outline"
            >
              <.icon name="hero-calendar" class="w-3 h-3" /> {gettext("incl. weekends")}
            </span>

            <%= if @fx.progress and not @is_template do %>
              <%!-- Someone who may not move it reads the number. --%>
              <span :if={@a.track_progress and not @may_progress?} class="text-xs text-base-content/60">
                {@a.progress_pct}%
              </span>
              <%= if @a.track_progress and @may_progress? do %>
                <%!-- Writes at once: a reconnect must not send the old value again, over a
                     newer one. --%>
                <.form for={%{}} id={"progress-#{@dom}"} phx-change="update_progress" phx-auto-recover="ignore" class="flex items-center gap-1">
                  <input type="hidden" name="uuid" value={@a.uuid} />
                  <input type="range" name="progress_pct" value={@a.progress_pct} min="0" max="100" step="5" phx-debounce="300" class="range range-xs range-primary w-20" />
                  <span class="text-xs text-base-content/60 w-8">{@a.progress_pct}%</span>
                  <%!-- Turning it off hides the slider: asks first, like
                       every other × on the card (the boss, 2026-11-18). --%>
                  <button
                    :if={@may_track?}
                    type="button"
                    {ConfirmAction.ask("toggle_tracking",
                      uuid: @a.uuid,
                      title: gettext("Stop tracking progress?"),
                      message:
                        gettext(
                          "The percentage slider is taken off “%{task}”. You can turn it on again with “Track %”.",
                          task: Assignment.label(@a, L10n.current_content_lang())
                        ),
                      confirm: gettext("Stop tracking")
                    )}
                    title={gettext("Stop tracking progress")}
                    aria-label={gettext("Stop tracking progress")}
                    class="btn btn-ghost btn-xs btn-circle"
                  >
                    <.icon name="hero-x-mark" class="w-3 h-3" />
                  </button>
                </.form>
              <% end %>
              <%= if not @a.track_progress do %>
                <button :if={@may_track?} type="button" phx-click="toggle_tracking" phx-value-uuid={@a.uuid} phx-disable-with={gettext("Saving…")} class="badge badge-ghost badge-sm gap-1 cursor-pointer hover:badge-primary max-sm:hidden" title={gettext("Track progress as a percentage")}>
                  <.icon name="hero-chart-bar" class="w-3 h-3" /> {gettext("Track %")}
                </button>
              <% end %>
            <% end %>

            <span :if={@a.completed_by} class="badge badge-success badge-sm gap-1">
              <.icon name="hero-check-circle" class="w-3 h-3" />
              {PhoenixKit.Users.Auth.User.display_name(@a.completed_by)}<%= if @a.completed_at do %>
                · {L10n.format_month_day_time(@a.completed_at)}
              <% end %>
            </span>
            <%!-- The time, at the far end: the least to scan for. --%>
            <span class="ml-auto inline-flex flex-wrap items-center justify-end gap-2">
            <%= if @fx.estimates and @editing_duration_uuid == @a.uuid do %>
              <% prefill_dur = @a.estimated_duration || @a.task.estimated_duration %>
              <% prefill_unit = @a.estimated_duration_unit || @a.task.estimated_duration_unit || "hours" %>
              <form id={"duration-#{@dom}"} phx-submit="save_duration" class="flex items-center gap-1">
                <input type="hidden" name="uuid" value={@a.uuid} />
                <input type="number" name="estimated_duration" value={prefill_dur} class="input input-xs w-16" min="1" />
                <.select name="estimated_duration_unit" value={prefill_unit} options={duration_unit_options()} class="select-xs w-auto" />
                <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-success btn-xs">
                  <.icon name="hero-check" class="w-3 h-3" />
                </button>
                <button type="button" phx-click="cancel_edit_duration" class="btn btn-ghost btn-xs">
                  <.icon name="hero-x-mark" class="w-3 h-3" />
                </button>
              </form>
            <% else %>
              <%!-- A duration shows once it is set (and stays a click to
                   change); an unset one is set in the task's form, not by
                   a button on every row (Max, 2026-10-14). --%>
              <% dur = format_duration(@a) %>
              <button
                :if={@fx.estimates and dur != "—" and @may_edit?}
                phx-click="edit_duration"
                phx-value-uuid={@a.uuid}
                class="badge badge-sm gap-1 cursor-pointer transition-colors badge-outline hover:bg-primary hover:text-primary-content hover:border-primary"
              >
                <.icon name="hero-clock" class="w-3 h-3" /> {dur}
              </button>
              <span
                :if={@fx.estimates and dur != "—" and not @may_edit?}
                class="badge badge-sm gap-1 badge-outline"
              >
                <.icon name="hero-clock" class="w-3 h-3" /> {dur}
              </span>
            <% end %>

            <%!-- Time shows once some is logged; logging it is in the task's
                 form and its ⋮ menu. --%>
            <%!-- People's time and an agent's are two chips: the first opens
                 the log dialog, the second the agent's notes, where that
                 time was reported. --%>
            <% ai_logged = Map.get(@ledger_ai_minutes, @a.uuid, 0) %>
            <% logged = max(Map.get(@ledger_minutes, @a.uuid, 0) - ai_logged, 0) %>
            <button
              :if={@fx.ledger and not @is_template and logged > 0 and @may_log?}
              phx-click="open_log_time"
              phx-value-uuid={@a.uuid}
              title={gettext("Time people logged — click to log more")}
              class="badge badge-sm gap-1 cursor-pointer transition-colors badge-outline hover:bg-primary hover:text-primary-content hover:border-primary"
            >
              <.icon name="hero-user" class="w-3 h-3" /> {format_minutes(logged)}
            </button>
            <span
              :if={@fx.ledger and not @is_template and logged > 0 and not @may_log?}
              class="badge badge-sm gap-1 badge-outline"
            >
              <.icon name="hero-user" class="w-3 h-3" /> {format_minutes(logged)}
            </span>
            <.smart_link
              :if={@fx.ledger and not @is_template and ai_logged > 0 and @comments_enabled}
              navigate={Paths.view_assignment(@a.project_uuid, @a.uuid) <> "?tab=notes"}
              emit={{PhoenixKitProjects.Web.AssignmentViewLive, Map.put(view_session(@a), "tab", "notes")}}
              embed_mode={@embed_mode}
              title={gettext("Time the AI reported — click for its notes")}
              class="badge badge-sm gap-1 cursor-pointer transition-colors badge-outline hover:bg-primary hover:text-primary-content hover:border-primary"
            >
              <.icon name="hero-cpu-chip" class="w-3 h-3" /> {gettext("AI %{amount}", amount: format_minutes(ai_logged))}
            </.smart_link>
            <%!-- Without discussions there are no notes to open: the time alone. --%>
            <span
              :if={@fx.ledger and not @is_template and ai_logged > 0 and not @comments_enabled}
              class="badge badge-sm gap-1 badge-outline"
              title={gettext("Time the AI reported")}
            >
              <.icon name="hero-cpu-chip" class="w-3 h-3" /> {gettext("AI %{amount}", amount: format_minutes(ai_logged))}
            </span>


            </span>
          </div>

          <%!-- What it depends on, one chip each (× removes the link);
               hovering / tracing shows the rest of the chain (`PkpLinks`). --%>
          <% deps = Map.get(@deps_by_assignment, @a.uuid, []) %>
          <div :if={@fx.dependencies and deps != [] and not @strict?} class="flex flex-wrap gap-1 mt-1">
            <%= for dep <- deps do %>
              <span class={[
                "badge badge-outline badge-sm gap-1 max-w-full h-auto min-h-5 whitespace-normal",
                match?(%{depends_on: %{status: "done"}}, dep) && "opacity-60"
              ]}>
                <.icon
                  name={if(match?(%{depends_on: %{status: "done"}}, dep), do: "hero-check-circle", else: "hero-arrow-right-circle")}
                  class="w-3 h-3"
                />
                {gettext("depends on:")} {Assignment.label(dep.depends_on, L10n.current_content_lang())}
                <.dependency_remove_button
                  :if={@may_edit?}
                  task={@a}
                  depends_on={dep.depends_on}
                  depends_on_uuid={dep.depends_on_uuid}
                />
              </span>
            <% end %>
          </div>

          <%!-- The conditions, when the row's counter is open: who ticked and
               when, a big tick to press. --%>
          <.check_blocks
            :if={@ck && MapSet.member?(@ck_open, @a.uuid)}
            id={"checks-#{@dom}"}
            row_uuid={@a.uuid}
            checks={Map.get(@ck.rows, @a.uuid, [])}
            names={@ck.names}
            can_tick?={
              @fx[:tasks] != false and MapSet.member?(@ck.tickable, @a.uuid) and
                not MapSet.member?(@ck.closed, @a.uuid)
            }
            can_clear?={
              @fx[:tasks] != false and Map.get(@ck, :can_clear?, false) and
                MapSet.member?(@ck.tickable, @a.uuid) and not MapSet.member?(@ck.closed, @a.uuid)
            }
            class="mt-1"
          />
      </div>
        </div>
    """
  end

  defp posted_deadline(%{"clear" => "1"}), do: {:ok, nil}

  defp posted_deadline(%{"date" => date} = params) do
    with {:ok, day} <- Date.from_iso8601(to_string(date)),
         {:ok, clock} <- typed_clock(params["time"]),
         {:ok, naive} <- NaiveDateTime.new(day, clock),
         %DateTime{} = at <- L10n.from_wall(naive) do
      {:ok, at}
    else
      :bad_time -> :bad_time
      _ -> :bad_time
    end
  end

  defp posted_deadline(_), do: :bad_time

  @doc false
  # A clock time as people type it: "17", "1730", "17:30", "5:30 pm", "5pm".
  # Left empty it reads as 17:00, the end of a working day, not midnight.
  def typed_clock(text) do
    t = text |> to_string() |> String.trim() |> String.downcase()
    {t, half} = clock_half(t)

    with {h, m} <- clock_parts(t),
         h when is_integer(h) <- clock_hour(h, half),
         true <- h in 0..23 and m in 0..59 do
      Time.new(h, m, 0)
    else
      _ -> :bad_time
    end
  end

  defp clock_half(t) do
    cond do
      String.ends_with?(t, "pm") -> {t |> String.trim_trailing("pm") |> String.trim(), :pm}
      String.ends_with?(t, "am") -> {t |> String.trim_trailing("am") |> String.trim(), :am}
      true -> {t, nil}
    end
  end

  defp clock_parts(""), do: {17, 0}

  defp clock_parts(t) do
    digits = String.replace(t, ~r/[\s:.]/, "")

    cond do
      Regex.match?(~r/^\d{1,2}$/, digits) and not String.contains?(t, ":") ->
        {String.to_integer(digits), 0}

      Regex.match?(~r/^\d{3,4}$/, digits) ->
        n = String.to_integer(digits)
        {div(n, 100), rem(n, 100)}

      true ->
        :bad_time
    end
  end

  defp clock_hour(12, :am), do: 0
  defp clock_hour(h, :pm) when h < 12, do: h + 12
  defp clock_hour(h, _half), do: h

  # May the viewer change this row's fields in place (the deadline
  # popover)? The outline's rights when the row has them; a template's rows
  # and rows drawn outside the list do not.
  defp row_can_edit?(%{can: %{edit: true}}, false), do: true
  defp row_can_edit?(_ol, _is_template), do: false

  # Whether a row's statuses are offered at all: to someone who moves only
  # their own tasks, on those rows only.
  defp offers_moves?(true, _movable, _a), do: true
  defp offers_moves?(false, movable, a), do: MapSet.member?(movable, a.uuid)

  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  attr(:fx, :map, required: true)
  attr(:is_template, :boolean, default: false)
  attr(:hints, :map, default: %{})
  attr(:movable, :any, default: MapSet.new())
  attr(:floor_moves, :boolean, default: true)
  # The status the badge reads, when not the stored one.
  attr(:shown, :string, default: nil)

  # The status chip opens the statuses (the boss, 2026-11-02: everything on
  # a row clickable), the same list and the same step as the ⋮ menu's.
  defp row_status(%{is_template: true} = assigns), do: ~H""

  defp row_status(assigns) do
    assigns =
      assign(assigns,
        shown: assigns.shown || GateHints.shown_status(assigns.hints, assigns.a.status)
      )

    ~H"""
    <%= if offers_moves?(@floor_moves, @movable, @a) and
             @a.status in ~w(waiting todo in_progress done) and
             Enum.any?(AssignmentStatusBadge.choices(@a, @fx), &(&1 != @a.status)) do %>
      <.card_pop id={"row-status-pop-#{@dom}"} title={pgettext("task action", "Change status")}>
        <:trigger>
          <span class="inline-flex items-center justify-center max-sm:min-h-11 max-sm:min-w-11 max-sm:-my-2">
            <.assignment_status_badge status={@shown} skipped={@a.skipped} subproject={Assignment.subproject?(@a)} />
          </span>
        </:trigger>
        <ul class="min-w-[11rem] p-1" role="menu">
          <.status_menu_items a={@a} dom={@dom} choices={AssignmentStatusBadge.choices(@a, @fx)} id_prefix="row-status" hints={@hints} shown={@shown} />
        </ul>
      </.card_pop>
    <% else %>
      <.assignment_status_badge status={@shown} skipped={@a.skipped} subproject={Assignment.subproject?(@a)} />
    <% end %>
    """
  end

  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  attr(:fx, :map, required: true)
  attr(:movable, :any, required: true)
  attr(:is_template, :boolean, default: false)
  attr(:hints, :map, default: %{})
  # Whether the row's project wants its next step on the row (`next_on_row?/3`).
  attr(:next?, :boolean, required: true)

  # The row's next step as a button of its own beside the status chip: the
  # chip menu's own event, so a button drawn from a status the task has
  # left is refused as the menu's pick is. An optional step's way past it and
  # the reason a step is held back do not depend on the button.
  defp row_action(assigns) do
    step = unless assigns.is_template, do: next_step(assigns.a, assigns.fx)
    hint = step && assigns.hints[step]
    moves? = MapSet.member?(assigns.movable, assigns.a.uuid)

    assigns =
      assign(assigns,
        step: moves? && step,
        # Held by the order there is nothing to press yet: a phone draws only
        # the reason, and the step is in the menu.
        waits?: order_holds?(hint) and hint.disabled?,
        # Who may not move it reads what it waits for all the same; what is
        # left to tick is for who may.
        hint:
          if(moves? or (hint && hint.order && not Assignment.subproject?(assigns.a)), do: hint)
      )

    ~H"""
    <%= if @step do %>
      <button
        :if={@next?}
        type="button"
        id={"row-#{if @step == "in_progress", do: "start", else: "done"}-#{@dom}"}
        phx-click="set_status"
        phx-value-uuid={@a.uuid}
        phx-value-status={@step}
        phx-value-from={@a.status}
        phx-disable-with="…"
        aria-disabled={held_step?(@hint) && "true"}
        aria-describedby={@hint && "row-step-hint-#{@dom}"}
        class={[
          "btn btn-xs max-sm:min-h-11 max-sm:px-4 shrink-0",
          held_class(),
          @waits? && "max-sm:hidden",
          if(@step == "in_progress", do: "btn-warning", else: "btn-success")
        ]}
      >
        {if @step == "in_progress",
          do: AssignmentStatusBadge.action_label(:start),
          else: AssignmentStatusBadge.action_label(:mark_done, Assignment.subproject?(@a))}
      </button>
      <.skip_button
        a={@a}
        id={"row-skip-#{@dom}"}
        class={"max-sm:min-h-11 max-sm:px-4" <> if(@waits?, do: " max-sm:hidden", else: "")}
        hints={@hints}
      />
    <% end %>
    <.step_waits
      :if={@hint}
      id={"row-step-hint-#{@dom}"}
      text={@hint.text}
      class="order-last basis-full"
    />
    """
  end

  defp held_step?(hint), do: hint != nil and hint.disabled?

  # The look of a step held back. Its button is not `disabled`: such a button
  # takes no focus, and why it is held was never read out. A press goes to the
  # server, which refuses it with the reason.
  defp held_class, do: "aria-disabled:opacity-50 aria-disabled:cursor-not-allowed"

  # The next step stands on the row only where the project is worked step by
  # step: the strict order or Done without questions acts on it, there or
  # above. Elsewhere the row stays simple and the step is in its menus.
  defp next_on_row?(strict?, quick, %{project_uuid: uuid}),
    do: strict? or MapSet.member?(quick, uuid)

  # What the ids of a row, of its card and of what is in them end with: its
  # uuid, and for a row of a block under this page the page's project as well.
  # The block's own page may be open over this one, and draws the same row.
  defp dom(%{uuid: page}, %{uuid: uuid, project_uuid: page}), do: uuid
  defp dom(%{uuid: page}, %{uuid: uuid}), do: "#{uuid}-in-#{page}"

  defp insert_button_id(%{router_mounted?: true}), do: "insert-block-button"
  defp insert_button_id(%{project: %{uuid: uuid}}), do: "insert-block-button-#{uuid}"

  # The routed page is alone on its page; an embed's ids carry its project.
  defp insert_window_id(%{router_mounted?: true}), do: "insert-block"
  defp insert_window_id(%{project: %{uuid: uuid}}), do: "insert-block-#{uuid}"

  defp held_done?(held, %{uuid: uuid, status: status}),
    do: status != "done" and MapSet.member?(held, uuid)

  # The held Dones of rows the view on screen does not draw: pressed in the
  # task window over the typed list, the timeline or the calendar, on another
  # view of this page, or in a block that is folded now.
  defp held_elsewhere(%{held_rows: []}), do: []

  defp held_elsewhere(%{held_done: held, held_rows: rows} = assigns) do
    drawn =
      case assigns do
        %{active_tab: :list, outline_style: :text} -> []
        %{active_tab: :list} -> assigns.visible_assignments ++ inside_open_blocks(assigns)
        %{active_tab: :board} -> board_cards(assigns)
        _ -> []
      end
      |> MapSet.new(& &1.uuid)

    Enum.filter(rows, &(held_done?(held, &1) and not MapSet.member?(drawn, &1.uuid)))
  end

  defp inside_open_blocks(%{subproject_child_tasks: child_tasks} = assigns) do
    for %{uuid: link} <- assigns.visible_assignments,
        MapSet.member?(assigns.expanded_subprojects, link),
        a <- Map.get(child_tasks, link, []),
        do: a
  end

  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  attr(:quick, :any, required: true)
  attr(:fx, :map, required: true)
  attr(:hints, :map, default: %{})

  # Where Done does not ask, the way to the dialog: a comment, who to tell,
  # what to keep waiting.
  defp commented_done_item(assigns) do
    hint = assigns.hints["done"]
    assigns = assign(assigns, off?: held_step?(hint))

    ~H"""
    <.row_menu_group
      :if={
        MapSet.member?(@quick, @a.project_uuid) and @a.status != "done" and
          "done" in AssignmentStatusBadge.choices(@a, @fx)
      }
      class={
        @off? &&
          "[&_button]:opacity-50 [&_button]:cursor-not-allowed [&_button]:hover:bg-transparent"
      }
    >
      <.table_row_menu_button
        id={"done-with-comment-#{@dom}"}
        icon="hero-chat-bubble-left-ellipsis"
        label={gettext("Done with a comment…")}
        {item_action(@off?, "phx-click": "complete", "phx-value-uuid": @a.uuid, "phx-value-ask": "1")}
      />
    </.row_menu_group>
    """
  end

  attr(:a, :map, required: true)
  attr(:id, :string, required: true)
  attr(:class, :string, default: nil)
  attr(:hints, :map, default: %{})

  # The way past an optional step: beside Start / Done, on an open row. Off
  # while a row of this project holds the task (a condition alone does not stop
  # it), with nothing to press then: the press opens a question, not the step.
  defp skip_button(assigns) do
    assigns = assign(assigns, held: Enum.find(Map.values(assigns.hints), &(&1.order == :here)))

    ~H"""
    <button
      :if={@a.optional and @a.status != "done" and not Assignment.subproject?(@a)}
      type="button"
      id={@id}
      class={["btn btn-ghost btn-xs shrink-0", held_class(), @class]}
      title={@held && @held.text}
      {item_action(@held != nil, ConfirmAction.ask("skip_task",
        title:
          gettext("Mark “%{task}” as not needed?",
            task: Assignment.label(@a, L10n.current_content_lang())
          ),
        confirm: AssignmentStatusBadge.action_label(:skip),
        uuid: @a.uuid
      ))}
    >
      {AssignmentStatusBadge.action_label(:skip)}
    </button>
    """
  end

  # What the button does now: start what is not started (where the project
  # has that step), else close; nothing for a closed row, or a sub-project's
  # that moves with its tasks.
  defp next_step(%{status: status} = a, fx) when status in ~w(waiting todo in_progress) do
    cond do
      Assignment.subproject?(a) and fx[:subproject_auto] == true -> nil
      fx[:in_progress] == true and status != "in_progress" -> "in_progress"
      true -> "done"
    end
  end

  defp next_step(_row, _fx), do: nil

  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  attr(:can_edit, :boolean, default: false)

  # The deadline chip opens a small form: the day, a typed time, Save or
  # Clear (the boss, 2026-11-02). Plain for whoever may not change it.
  defp row_deadline(%{can_edit: false} = assigns), do: ~H"<.deadline_chip a={@a} />"
  defp row_deadline(%{a: %{deadline: nil}} = assigns), do: ~H""

  defp row_deadline(assigns) do
    local = L10n.local(assigns.a.deadline)

    assigns =
      assign(assigns,
        date: Date.to_iso8601(DateTime.to_date(local)),
        time: local |> DateTime.to_time() |> Time.to_iso8601() |> String.slice(0, 5)
      )

    ~H"""
    <%!-- Open stays open across patches (the page re-renders on every
         broadcast, which must not shut it under someone typing a time);
         Save and Clear close it. --%>
    <.card_pop id={"row-deadline-pop-#{@dom}"} title={gettext("Change the deadline")}>
      <:trigger>
        <.deadline_chip a={@a} />
      </:trigger>
      <div class="w-64 p-3">
        <form
          id={"row-deadline-form-#{@dom}"}
          phx-submit="save_deadline"
          data-pop-close
          class="flex flex-col gap-2"
        >
          <input type="hidden" name="uuid" value={@a.uuid} />
          <div class="flex items-center gap-2">
            <input type="date" name="date" value={@date} class="input input-sm flex-1" aria-label={gettext("Day")} />
            <input
              type="text"
              name="time"
              value={@time}
              inputmode="numeric"
              placeholder="17:00"
              class="input input-sm w-20"
              aria-label={gettext("Time")}
            />
          </div>
          <div class="flex items-center justify-between gap-2">
            <%!-- Not a submit button: Enter in a field submits the form with
                 its first submit button, which must be Save (panel review). --%>
            <button
              type="button"
              phx-click={JS.push("save_deadline", value: %{uuid: @a.uuid, clear: "1"})}
              data-pop-close
              class="btn btn-ghost btn-xs text-error"
            >
              {gettext("Clear")}
            </button>
            <button type="submit" class="btn btn-primary btn-xs">{gettext("Save")}</button>
          </div>
        </form>
      </div>
    </.card_pop>
    """
  end

  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  attr(:faces, :map, default: nil)

  # Who has it, as a way to them (the boss, 2026-11-02): one assignee is a
  # link to their staff page (a person, a team, a department); several open
  # a list of links.
  defp row_assignees(assigns) do
    entries =
      assigns.a
      |> PhoenixKitProjects.AssigneeSet.named()
      |> Enum.map(fn {{kind, uuid} = key, name} ->
        {key, name || "", PhoenixKitProjects.People.staff_page_path(kind, uuid)}
      end)

    assigns = assign(assigns, entries: entries)

    ~H"""
    <%= case @entries do %>
      <% [] -> %>
      <% [{_key, _name, path}] -> %>
        <.link :if={path} navigate={path} class="min-w-0 hover:underline" title={gettext("Open their page")}>
          <.assignee_shown a={@a} faces={@faces} />
        </.link>
        <span :if={!path} class="min-w-0"><.assignee_shown a={@a} faces={@faces} /></span>
      <% _several -> %>
        <.card_pop id={"row-assignees-pop-#{@dom}"} class="min-w-0" title={gettext("Who has it")}>
          <:trigger>
            <.assignee_shown a={@a} faces={@faces} />
          </:trigger>
          <ul class="min-w-[12rem] p-1">
            <li :for={{{kind, _uuid}, name, path} <- @entries}>
              <.link :if={path} navigate={path} class="flex items-center gap-2 px-3 py-2 rounded-lg text-sm hover:bg-base-200">
                <.icon name={assignee_kind_icon(kind)} class="w-4 h-4 shrink-0 opacity-70" />
                <span class="truncate">{name}</span>
              </.link>
              <span :if={!path} class="flex items-center gap-2 px-3 py-2 text-sm">
                <.icon name={assignee_kind_icon(kind)} class="w-4 h-4 shrink-0 opacity-70" />
                <span class="truncate">{name}</span>
              </span>
            </li>
          </ul>
        </.card_pop>
    <% end %>
    """
  end

  @side_panel_key "projects_side_panel"

  defp side_panel_pref(socket) do
    case socket.assigns[:phoenix_kit_current_user] do
      %{custom_fields: %{@side_panel_key => %{} = pref}} -> Map.take(pref, ~w(open view))
      _ -> %{}
    end
  end

  defp put_side_panel(socket, panel) do
    case socket.assigns[:phoenix_kit_current_user] do
      %User{} = user ->
        case Auth.merge_user_custom_fields(user, %{@side_panel_key => panel}) do
          {:ok, user} -> assign(socket, side_panel: panel, phoenix_kit_current_user: user)
          _ -> assign(socket, side_panel: panel)
        end

      _ ->
        assign(socket, side_panel: panel)
    end
  end

  attr(:panel, :map, required: true)
  attr(:project, :map, required: true)
  attr(:fx, :map, required: true)
  attr(:comments_enabled, :boolean, default: false)
  attr(:comment_user, :any, default: nil)
  attr(:embed_mode, :atom, required: true)
  attr(:embed_pubsub_topic, :any, default: nil)
  attr(:embed_frame_ref, :any, default: nil)
  attr(:embed_host_ref, :any, default: nil)
  attr(:socket, :any, required: true)
  attr(:viewer_uuid, :string, default: nil)
  attr(:wide, :boolean, default: false)

  # The panel beside the list on a wide screen: the project's discussion,
  # its activity, or a second view (Timeline, Calendar). Hidden below 2xl,
  # and its view is built only once the browser says the screen is that
  # wide (`PkpWide`, `@wide`): a hidden thread or Gantt was a live process
  # nobody saw (the boss's review of #63).
  defp side_panel(assigns) do
    views =
      [
        (assigns.comments_enabled and assigns.fx[:project_comments] == true) &&
          {"discussion", gettext("Discussion"), "hero-chat-bubble-left-right"},
        {"activity", gettext("Activity"), "hero-clock"},
        assigns.fx.view_timeline && {"timeline", gettext("Timeline"), "hero-chart-bar-square"},
        assigns.fx.view_calendar && {"calendar", gettext("Calendar"), "hero-calendar-days"}
      ]
      |> Enum.filter(& &1)

    keys = Enum.map(views, &elem(&1, 0))
    view = if assigns.panel["view"] in keys, do: assigns.panel["view"], else: List.first(keys)

    assigns = assign(assigns, views: views, view: view)

    ~H"""
    <aside
      id={"project-side-panel-#{@project.uuid}"}
      class="hidden 2xl:flex flex-col gap-3 w-[30rem] shrink-0 sticky top-0 max-h-[calc(100vh-6rem)] min-h-0 rounded-box border border-base-200 bg-base-100 p-3"
      aria-label={gettext("Side panel")}
      phx-hook="PkpWide"
      data-event="side_panel_wide"
    >
      <div role="tablist" class="tabs tabs-border tabs-sm">
        <button
          :for={{key, label, icon} <- @views}
          type="button"
          role="tab"
          phx-click="side_panel_view"
          phx-value-view={key}
          aria-selected={to_string(key == @view)}
          class={["tab gap-1", key == @view && "tab-active"]}
        >
          <.icon name={icon} class="w-4 h-4" /> {label}
        </button>
      </div>
      <div class="min-h-0 overflow-y-auto overscroll-contain">
        <%= case @wide && @view do %>
          <% "discussion" -> %>
            <.live_component
              module={PhoenixKitComments.Web.CommentsComponent}
              id={"side-panel-comments-#{@project.uuid}"}
              text_transform={&PhoenixKitProjects.RefText.comment_text/2}
              composer_start_open={true}
              resource_type="project"
              resource_uuid={@project.uuid}
              current_user={@comment_user}
              title=""
              show_likes={false}
            />
          <% "activity" -> %>
            {live_render(@socket, PhoenixKitProjects.Web.ProjectHistoryLive,
              id: "side-panel-history-#{@project.uuid}",
              session: PhoenixKitProjects.Web.CSP.nested_session(side_embed_session(assigns, %{"dom_scope" => "side"}))
            )}
          <% "timeline" -> %>
            {live_render(@socket, PhoenixKitProjects.Web.ProjectGanttLive,
              id: "side-panel-gantt-#{@project.uuid}",
              session:
                PhoenixKitProjects.Web.CSP.nested_session(side_embed_session(assigns, %{
                  "headless" => true,
                  "wrapper_class" => "",
                  "dom_scope" => "side"
                }))
            )}
          <% "calendar" -> %>
            {live_render(@socket, PhoenixKitProjects.Web.ProjectCalendarLive,
              id: "side-panel-calendar-#{@project.uuid}",
              session:
                PhoenixKitProjects.Web.CSP.nested_session(side_embed_session(assigns, %{
                  "headless" => true,
                  "wrapper_class" => "",
                  "dom_scope" => "side",
                  "step_intents" => @project.uuid
                }))
            )}
          <% _ -> %>
        <% end %>
      </div>
    </aside>
    """
  end

  defp side_embed_session(assigns, extra) do
    Map.merge(
      %{
        "id" => assigns.project.uuid,
        "locale" => L10n.current_content_lang(),
        "current_user_uuid" => assigns.viewer_uuid,
        "mode" => assigns.embed_mode,
        "pubsub_topic" => assigns.embed_pubsub_topic,
        "frame_ref" => assigns.embed_frame_ref,
        "host_ref" => assigns.embed_host_ref
      },
      extra
    )
  end

  attr(:id, :string, required: true)
  attr(:title, :string, default: nil)
  attr(:class, :any, default: "shrink-0")
  slot(:trigger, required: true)
  slot(:inner_block, required: true)

  # A card's small menu (status, deadline, who has it). The panel is a
  # native popover, drawn in the browser's top layer: a neighbouring card
  # can never cover it, whatever the cards' fading or stacking (the boss,
  # 2026-11-18 — menus under the next task); opening one closes any other,
  # Esc and a click outside close it. `PkpPop` places it under its trigger
  # (above it when there is no room) and keeps it there while scrolling; a
  # control marked `data-pop-close`, or a menu item, closes it.
  defp card_pop(assigns) do
    ~H"""
    <span id={@id} phx-hook="PkpPop" class={["inline-flex", @class]}>
      <button
        type="button"
        popovertarget={@id <> "-panel"}
        data-pop-trigger
        title={@title}
        class="cursor-pointer min-w-0 inline-flex"
      >
        {render_slot(@trigger)}
      </button>
      <div
        id={@id <> "-panel"}
        popover="auto"
        data-pop-panel
        phx-mounted={JS.ignore_attributes(["style"])}
        class="m-0 inset-auto rounded-box bg-base-100 text-base-content border border-base-200 shadow-xl p-0"
      >
        {render_slot(@inner_block)}
      </div>
    </span>
    """
  end

  defp assignee_kind_icon("team"), do: "hero-users"
  defp assignee_kind_icon("department"), do: "hero-building-office"
  defp assignee_kind_icon(_), do: "hero-user"

  # Accepts any assignment currently displayed on the page: one belonging to the
  # shown project, or a task inside an expanded sub-project (V127). Child-task
  # rows render the same `task_card` and their events flow through here.
  # The open tasks each row waits on: its own dependencies and those of
  # every task above it (`Handoffs.ready?/2`'s rule) — a subtask of a task
  # put on hold is on hold too.
  defp held_by(rows, deps_by_assignment) do
    parents = Map.new(rows, &{&1.uuid, &1.parent_uuid})

    Map.new(rows, fn row ->
      {row.uuid,
       row.uuid
       |> open_deps_up(parents, deps_by_assignment, 0)
       |> Enum.uniq_by(& &1.depends_on_uuid)}
    end)
  end

  defp link_pairs(deps_by_assignment) do
    for {uuid, deps} <- deps_by_assignment, dep <- deps, do: [dep.depends_on_uuid, uuid]
  end

  defp linked_uuids(deps_by_assignment) do
    deps_by_assignment
    |> link_pairs()
    |> List.flatten()
    |> MapSet.new()
  end

  # Where the strict order acts on the page and what it holds back there: its
  # rows and dependencies are read once for all the projects shown.
  defp load_order(socket) do
    strict = strict_projects(socket)
    order = if MapSet.size(strict) > 0, do: strict |> MapSet.to_list() |> Order.load_many()

    socket
    |> assign(strict_projects: strict)
    |> load_gate_hints(order)
    |> load_locked_blocks(order)
  end

  # The projects on the page whose steps go one after another: the strict
  # order acts on them, set there or above. A template has no order to follow.
  defp strict_projects(%{assigns: %{project: %{is_template: true}}}), do: MapSet.new()
  defp strict_projects(%{assigns: %{assignments: []}}), do: MapSet.new()

  defp strict_projects(socket) do
    %{project: project, assignments: rows, page_order: page_order} = socket.assigns
    shown = socket |> shown_projects() |> Map.keys()

    cond do
      # It acts on everything below the page's project.
      page_order != nil ->
        MapSet.new(shown)

      # The page's own project was asked about with its blocks.
      Enum.any?(rows, &Assignment.subproject?/1) ->
        acting_on(shown -- [project.uuid])

      true ->
        acting_on(shown)
    end
  end

  defp acting_on(uuids),
    do: for({uuid, true} <- Order.enabled_map(uuids), into: MapSet.new(), do: uuid)

  # What holds each row's start and close back, from the rows and conditions
  # the page holds. The server judges the step all the same.
  defp load_gate_hints(socket, order) do
    %{project: project, assignments: assignments, subproject_child_tasks: child_tasks} =
      socket.assigns

    projects = shown_projects(socket)

    blocks =
      for [%{project_uuid: uuid} | _] = rows <- Map.values(child_tasks),
          %Project{} = child <- [Map.get(projects, uuid)],
          do: {child, rows}

    assign(socket,
      gate_hints:
        GateHints.build_many(
          [{project, assignments} | blocks],
          names_viewer(socket),
          %{
            checks: socket.assigns.check_view.rows,
            strict: socket.assigns.strict_projects,
            order: order
          }
        )
    )
  end

  # The page's project and the sub-projects whose steps it holds, by uuid: the projects
  # whose rows are on the page.
  defp shown_projects(socket) do
    %{project: project, assignments: assignments} = socket.assigns
    expanded = loaded_blocks(socket.assigns)

    Map.new(
      [{project.uuid, project}] ++
        for(
          %{child_project: %Project{} = child, uuid: uuid} <- assignments,
          MapSet.member?(expanded, uuid),
          do: {child.uuid, child}
        )
    )
  end

  # False where the flag acts and the project's floor refuses the viewer:
  # they are offered moves on their own tasks only (`movable`), and percent
  # tracking, which is nobody's by assignment (`authz_record/3`), not at all.
  defp load_floor_moves(socket) do
    socket = load_rights(socket)
    %{rights: rights, project: project} = socket.assigns

    assign(socket, floor_moves: offer?(rights, project.uuid, :update_status))
  end

  # What the page needs to know of its blocks before it reads their steps:
  # whether the strict order acts here (`page_order`, with the blocks it
  # holds), which blocks are running, and which of them unfold now.
  defp load_blocks(socket, rows) do
    %{project: project} = socket.assigns
    blocks = Enum.filter(rows, &Assignment.subproject?/1)
    strict? = not project.is_template and blocks != [] and Order.enabled?(project.uuid)
    order = if strict?, do: %{held: held_blocks(project.uuid, blocks)}

    running =
      if strict? and project.started_at != nil,
        do: running_blocks(blocks, order.held),
        else: MapSet.new()

    %{expanded_subprojects: open, folded_by_hand: by_hand, running_blocks: before} =
      socket.assigns

    open =
      running
      |> MapSet.difference(kept_folded(before, blocks, socket.assigns.assignments))
      |> MapSet.difference(by_hand)
      |> MapSet.union(open)

    assign(socket, page_order: order, running_blocks: running, expanded_subprojects: open)
  end

  # The blocks that do not unfold now, though running. None as the page opens
  # and as the project starts; when one that was running has ended or is gone,
  # those above its place in the rows the page showed (`shown`); else all, so
  # not when another begins beside it. Nothing opens above what somebody is
  # reading. A block that has ended stays as it is.
  defp kept_folded(before, blocks, shown) do
    going = for %{uuid: uuid, status: status} <- blocks, status != "done", do: uuid
    ended = MapSet.difference(before, MapSet.new(going))

    cond do
      MapSet.size(before) == 0 ->
        MapSet.new()

      MapSet.size(ended) == 0 ->
        MapSet.new(going)

      true ->
        shown
        |> Enum.reverse()
        |> Enum.drop_while(&(not MapSet.member?(ended, &1.uuid)))
        |> MapSet.new(& &1.uuid)
    end
  end

  defp held_blocks(project_uuid, blocks) do
    case Enum.filter(blocks, &(&1.status == "todo")) do
      [] -> %{}
      todo -> Order.blockers(todo, %{project_uuid: project_uuid, order: Order.load(project_uuid)})
    end
  end

  # The blocks in work; with none in work, the first that can be started.
  defp running_blocks(blocks, held) do
    in_work = Enum.filter(blocks, &(&1.status == "in_progress"))
    next = Enum.find(blocks, &(&1.status == "todo" and not Map.has_key?(held, &1.uuid)))

    if(in_work == [], do: List.wrap(next), else: in_work) |> MapSet.new(& &1.uuid)
  end

  # The block rows on the page that read "can be started" while the strict
  # order holds them: `%{uuid => %{reasons, caption}}`. Display only; the
  # stored status is not touched. The caption names what a viewer may open,
  # in their language, as a held step's does.
  defp load_locked_blocks(%{assigns: %{project: %{is_template: true}}} = socket, _order),
    do: assign(socket, locked_blocks: %{})

  defp load_locked_blocks(socket, order) do
    %{subproject_child_tasks: child_tasks, page_order: page_order} = socket.assigns

    # The page's own blocks were judged with `load_blocks/2`.
    groups =
      child_tasks
      |> Map.values()
      |> Enum.concat()
      |> Enum.filter(&(Assignment.subproject?(&1) and &1.status == "todo"))
      |> Enum.group_by(& &1.project_uuid)

    strict = socket.assigns.strict_projects

    locked =
      for {project_uuid, rows} <- groups,
          MapSet.member?(strict, project_uuid),
          reduce: (page_order || %{held: %{}}).held do
        acc ->
          Map.merge(acc, Order.blockers(rows, %{project_uuid: project_uuid, order: order}))
      end

    assign(socket, locked_blocks: held_captions(socket, locked))
  end

  defp held_captions(_socket, locked) when map_size(locked) == 0, do: %{}

  defp held_captions(socket, locked) do
    reasons = Map.new(locked, fn {uuid, rows} -> {uuid, Enum.map(rows, &order_reason/1)} end)
    said = reasons |> Map.values() |> Enum.concat() |> Projects.localize_refusals()
    said = said |> Gate.mark_empty() |> Map.new(&{&1.uuid, &1})

    open =
      reasons
      |> Map.values()
      |> Enum.concat()
      |> Projects.open_projects(names_viewer(socket))

    Map.new(reasons, fn {uuid, list} ->
      {uuid,
       %{reasons: list, caption: list |> Enum.map(&said[&1.uuid]) |> GateHints.caption(open)}}
    end)
  end

  # Whose steps a caption may name (`Projects.open_projects/2`): a project whose
  # rows are on the page is not asked about, their names are read there; one
  # above it is asked by the viewer's right to see it.
  defp names_viewer(socket) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    shown = shown_projects(socket)

    fn uuid ->
      Map.has_key?(shown, uuid) or Authz.can?(scope, Projects.get_project(uuid), :view)
    end
  end

  defp order_reason(blocker), do: Map.put(blocker, :kind, :order)

  # The status a row reads as.
  defp read_status(locked, %{uuid: uuid, status: status}),
    do: if(Map.has_key?(locked, uuid), do: "waiting", else: status)

  # What a held block waits for, as a held step's button says it.
  attr(:uuid, :string, required: true)
  attr(:held, :map, default: nil)

  defp block_waits(assigns) do
    ~H"""
    <.step_waits
      :if={@held}
      id={"block-waits-#{@uuid}"}
      text={@held.caption}
      class="max-sm:basis-full max-sm:order-last"
    />
    """
  end

  # The actions a control on the page stands for.
  @drawn_actions ~w(edit_tasks create_tasks delete_tasks edit_settings set_health
                    archive_project manage_members update_status log_time)a

  # What the page may draw for this viewer, by project uuid: everything where
  # the flag does not act and nothing shown is archived, else what
  # `Authz.can?/3` answers action by action, the roles read once
  # (`load_roles/1`). A block's rows need the page's right and the block's own,
  # as their events do. A block not open has only what its row's menu asks of it.
  # `assignee_only`: here through their own tasks and nothing else.
  # `add_tabs`: the extension tabs whose "add" the viewer may use.
  defp load_rights(socket) do
    %{project: project, assignments: assignments, ext_tabs: ext_tabs, roles: roles} =
      socket.assigns

    scope = socket.assigns[:phoenix_kit_current_scope]

    socket =
      assign(socket,
        add_tabs:
          Enum.filter(ext_tabs, &(is_map(&1[:add]) and ext_tab_can_write(socket.assigns, &1)))
      )

    shown = shown_projects(socket)
    blocks = for %{child_project: %Project{} = c} <- assignments, into: %{}, do: {c.uuid, c}

    if Authz.assignee_access_state(project) == :off and
         Enum.all?([project | Map.values(blocks)], &is_nil(&1.archived_at)) do
      assign(socket, rights: :all, assignee_only: false)
    else
      page = granted(scope, project, roles, @drawn_actions)

      rights =
        Map.new(Map.merge(blocks, shown), fn
          {uuid, _} when uuid == project.uuid ->
            {uuid, page}

          {uuid, block} ->
            asked = if Map.has_key?(shown, uuid), do: @drawn_actions, else: [:edit_settings]
            {uuid, MapSet.intersection(page, granted(scope, block, roles, asked))}
        end)

      assign(socket,
        rights: rights,
        # An archived page grants a site admin no move either.
        assignee_only:
          :update_status not in page and not Authz.admin_all?(scope) and
            is_nil(roles[project.uuid])
      )
    end
  end

  defp granted(scope, project, roles, actions) do
    role = roles[project.uuid]
    for a <- actions, Authz.can_with_role?(scope, project, role, a), into: MapSet.new(), do: a
  end

  # Whether the control for `action` on a row of `project_uuid` is drawn.
  defp offer?(:all, _project_uuid, _action), do: true

  defp offer?(rights, project_uuid, action),
    do: action in Map.get(rights, project_uuid, MapSet.new())

  # The viewer's role on the page's project and on each of its blocks, read
  # together for what the page draws; an event asks again. None for a site
  # admin, whose right is in the session.
  defp load_roles(socket) do
    %{project: project, assignments: assignments} = socket.assigns
    scope = socket.assigns[:phoenix_kit_current_scope]
    blocks = for %{child_project: %Project{} = c} <- assignments, do: c

    roles =
      if Authz.admin_all?(scope),
        do: %{},
        else: Authz.effective_roles([project | blocks], scope)

    assign(socket, roles: roles)
  end

  # Which rows on the page the viewer may move: the Start / Done button is
  # drawn for these only.
  defp load_movable(socket) do
    %{assignments: assignments, subproject_child_tasks: child_tasks} = socket.assigns
    rows = assignments ++ Enum.flat_map(Map.values(child_tasks), & &1)

    assign(socket, movable: movable_rows(socket, rows, shown_projects(socket)))
  end

  # The hints of one row (`%{step => hint}`, `Web.GateHints`), none for a row not judged.
  defp gate_row(%{rows: rows}, %{uuid: uuid}), do: Map.get(rows, uuid, %{})
  defp gate_row(_gate, _row), do: %{}

  # Whether the button is drawn: only where the insert would pass — the
  # viewer's rights (`block_target/1`'s rule) and a project that takes
  # tasks (an archived one refuses), on the project as the page holds it.
  defp load_block_right(socket) do
    assign(socket,
      block_allowed?:
        InsertBlock.button?(socket.assigns[:phoenix_kit_current_scope], socket.assigns.project)
    )
  end

  # Said inside the window, where it is read: a flash would sit under it.
  defp put_block_error(%{assigns: %{insert_block: %{} = window}} = socket, message),
    do: assign(socket, insert_block: %{window | error: message})

  defp put_block_error(socket, message), do: put_flash(socket, :error, message)

  defp block_refusal(socket) do
    if Authz.archived_read_only?(socket.assigns.project, :create_tasks),
      do: archived_refusal(),
      else: gettext("You don't have permission to do that here.")
  end

  # The project the block goes into — the page's own, read afresh, never
  # one a client names — when the viewer may insert into it now.
  defp block_target(socket) do
    with %Project{} = project <- Projects.get_project(socket.assigns.project.uuid),
         true <- InsertBlock.allowed?(socket.assigns[:phoenix_kit_current_scope], project) do
      project
    else
      _ -> nil
    end
  end

  # The conditions of every row the page draws (its own and the expanded
  # sub-projects' tasks), in one read, with who ticked them, which rows are
  # closed to them and which the viewer may tick (`:update_status`: the
  # project's floor, else the row's own grant to its assignee).
  defp load_checks(socket) do
    %{assignments: assignments, subproject_child_tasks: child_tasks} = socket.assigns
    child_rows = Enum.flat_map(Map.values(child_tasks), & &1)
    rows = Enum.reject(assignments ++ child_rows, &Assignment.subproject?/1)

    if rows == [],
      do: assign(socket, check_view: no_checks()),
      else: assign_checks(socket, rows)
  end

  defp no_checks, do: %{rows: %{}, names: %{}, closed: MapSet.new(), tickable: MapSet.new()}

  defp assign_checks(socket, rows) do
    %{assignments: assignments, subproject_child_tasks: child_tasks} = socket.assigns

    by_row = rows |> Enum.map(& &1.uuid) |> Checks.list_many()
    with_checks = Enum.filter(rows, &Map.has_key?(by_row, &1.uuid))

    assign(socket,
      check_view: %{
        rows: by_row,
        names: by_row |> Map.values() |> List.flatten() |> Checks.names(),
        closed:
          Enum.reduce(
            [assignments | Map.values(child_tasks)],
            MapSet.new(),
            &MapSet.union(&2, Checks.closed_uuids(&1))
          ),
        # `load_movable/1` asked the right already, for every row drawn.
        tickable: MapSet.intersection(socket.assigns.movable, MapSet.new(with_checks, & &1.uuid)),
        # The settings right, asked once for the page: the "take back the
        # system's tick" button is drawn for it (the event asks again).
        can_clear?: Authz.settings?(socket.assigns[:phoenix_kit_current_scope])
      }
    )
  end

  # The viewer's own held Dones (`QuickDone`).
  defp subscribe_held_done(actor) when is_binary(actor),
    do: ProjectsPubSub.subscribe(ProjectsPubSub.topic_done(actor))

  defp subscribe_held_done(_nobody), do: :ok

  # Whose list of conditions stands open. Where the viewer folded or opened
  # it, as they left it. Else on a row that can be worked now, from the moment
  # it has a condition the viewer may tick here: it stays open when the last
  # one is ticked, and folds when the row is no longer to be worked.
  defp load_open_checks(%{assigns: %{is_template: true}} = socket), do: socket

  defp load_open_checks(socket) do
    %{check_view: ck, checks_open: open, checks_toggled: toggled, gate_hints: hints} =
      socket.assigns

    rows =
      socket.assigns.assignments ++
        Enum.flat_map(Map.values(socket.assigns.subproject_child_tasks), & &1)

    now =
      for %{uuid: uuid} = a <- rows,
          Map.has_key?(ck.rows, uuid),
          Map.get_lazy(toggled, uuid, fn ->
            worked_now?(a, hints) and (MapSet.member?(open, uuid) or to_tick?(ck, uuid))
          end),
          into: MapSet.new(),
          do: uuid

    assign(socket, checks_open: now)
  end

  defp worked_now?(a, hints),
    do: GateHints.shown_status(gate_row(hints, a), a.status) in ["todo", "in_progress"]

  defp to_tick?(ck, uuid) do
    MapSet.member?(ck.tickable, uuid) and not MapSet.member?(ck.closed, uuid) and
      Enum.any?(ck.rows[uuid], &(is_nil(&1.checked_at) and Checks.person_may?(:tick, &1)))
  end

  # What the event interceptor will answer, asked in advance: a row of this
  # project by the page project's floor and the row's own assignee; a task of
  # an expanded sub-project by BOTH this project's floor (no record) and the
  # sub-project's own rules. The project's answer is read once per project,
  # the assignees of all its rows together (`Authz.can_each/4`).
  defp movable_rows(_socket, [], _projects), do: MapSet.new()

  defp movable_rows(socket, rows, projects) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    %{project: page, roles: roles} = socket.assigns

    page_ok? = Authz.can_with_role?(scope, page, roles[page.uuid], :update_status)

    rows
    |> Enum.group_by(& &1.project_uuid)
    |> Enum.flat_map(fn {project_uuid, group} ->
      case Map.get(projects, project_uuid) do
        %Project{} = project when project.is_template in [false, nil] ->
          if project_uuid == page.uuid or page_ok?,
            do: Authz.can_each(scope, project, :update_status, group, role: roles[project_uuid]),
            else: Authz.assignee_each(scope, project, :update_status, group)

        _ ->
          []
      end
    end)
    |> MapSet.new()
  end

  defp open_deps_up(nil, _parents, _deps, _depth), do: []
  defp open_deps_up(_uuid, _parents, _deps, depth) when depth > 100, do: []

  defp open_deps_up(uuid, parents, deps, depth) do
    own =
      deps
      |> Map.get(uuid, [])
      |> Enum.reject(&match?(%{depends_on: %{status: "done"}}, &1))

    own ++ open_deps_up(Map.get(parents, uuid), parents, deps, depth + 1)
  end

  defp scoped_assignment(socket, uuid) do
    case Projects.get_assignment(uuid) do
      %{project_uuid: pid} = a when pid == socket.assigns.project.uuid ->
        a

      %{uuid: id} = a ->
        if displayed_child_task?(socket, id), do: a, else: nil

      _ ->
        nil
    end
  end

  defp dependency_endpoints(socket, a_uuid, d_uuid) do
    page = socket.assigns.project.uuid

    with %{uuid: a, project_uuid: p} <- scoped_assignment(socket, a_uuid),
         %{uuid: d, project_uuid: ^p} <- scoped_assignment(socket, d_uuid),
         true <-
           p == page or
             child_project_allows?(
               socket.assigns[:phoenix_kit_current_scope],
               :edit_tasks,
               a
             ) do
      # The rows' own uuids: a ref resolves above, and handed on raw it
      # raised a cast error in the delete.
      {:ok, a, d}
    else
      _ -> :error
    end
  end

  defp displayed_child_task?(socket, uuid) do
    socket.assigns
    |> Map.get(:subproject_child_tasks, %{})
    |> Map.values()
    |> Enum.any?(fn tasks -> Enum.any?(tasks, &(&1.uuid == uuid)) end)
  end

  # ── Events ──────────────────────────────────────────────────────

  # Switch a tab — top-level or task view. Instant (an assign flip, no
  # navigation) and the nested LVs stay mounted, so the gantt's zoom/expand
  # and the calendar's month navigation survive. Each nested LV is
  # lazy-mounted the first time its tab opens and never unmounted. The URL
  # follows on its own through the strip's `data-url` + PkUrlMirror (router
  # mounts only) — no server push, nothing an embed can be steered into.
  # The target is VALIDATED against the feature map / the contributed tab
  # list, so a forged event can't open a tab the project doesn't have.
  #
  # ── Hub feature gating (Step 4 enforcement threading) ─────────────
  #
  # Every mutating event that belongs to a per-project-toggleable feature
  # routes through ONE fail-closed interceptor: event → owning gate in
  # @gated_events, checked against the resolved @fx map, refused with a
  # flash when off. The real handlers are `gated_handle_event/3` — a
  # forged client event can't reach them around the gate. UI hiding is
  # the courtesy; THIS is the enforcement.
  # Closing a dialog is never gated: it changes nothing, and a feature
  # switched off (in another session) while its dialog is open would
  # otherwise refuse every Cancel, Escape and backdrop click.
  @gated_events %{
    "set_status" => :tasks,
    # A condition's tick: a step of the task, under the tasks extension.
    "tick_check" => :tasks,
    "untick_check" => :tasks,
    "clear_system_tick" => :tasks,
    "complete" => :tasks,
    "skip_task" => :tasks,
    "next_up_confirm" => :tasks,
    "make_ready" => :tasks,
    "ask_ready" => :tasks,
    "make_idle" => :tasks,
    # Owned by the in-progress flag (which itself needs the tasks
    # extension): with the step off, Start is neither shown nor accepted.
    "start_task" => :in_progress,
    "reopen" => :tasks,
    # The dialog that asks why opens under the same gates as the reopen.
    "ask_reopen" => :tasks,
    "remove_assignment" => :tasks,
    "reorder_assignments" => :tasks,
    "list_drop" => :tasks,
    "review_submission" => :tasks,
    "board_move" => :view_board,
    "open_review" => :tasks,
    "edit_duration" => :estimates,
    "save_duration" => :estimates,
    "save_deadline" => :dates,
    "update_progress" => :progress,
    "toggle_tracking" => :progress,
    "remove_dependency" => :dependencies,
    "change_workflow_status" => :statuses,
    "detach_subproject" => :subprojects,
    "make_subproject" => :subprojects,
    "make_task" => :subprojects,
    # The window of templates and the insert of one as a block: the
    # sub-projects flag here, the rights in the handlers (see
    # @self_authorized_events). The window's close is never gated. A refusal
    # here, with the flag off, is the flash of every gated event, not a text
    # in the window: with the flag off there is no button to open one.
    "insert_block_open" => :subprojects,
    "insert_block" => :subprojects,
    "open_health_modal" => :lifecycle,
    "save_health" => :lifecycle,
    "open_start_modal" => :lifecycle,
    "confirm_start_project" => :lifecycle,
    "open_log_time" => :ledger,
    "save_work_entry" => :ledger,
    "generate_invoice" => :ledger,
    "open_invoices" => :ledger,
    "release_invoice_hours" => :ledger
  }

  # ── Hub permission gating ────────────────────────────────────────
  #
  # @gated_events above answers "is this feature ON for this project".
  # It says nothing about "may THIS person do it" — every mutation below
  # used to run for anyone who could open the page, which made the
  # project's own "who can do what" floors a UI-only decoration and left
  # archiving, an owner-only action, with no check whatsoever.
  #
  # Same shape as the feature gate deliberately: one table, one
  # interceptor, fail-closed. A handler that forgets to check is the
  # failure mode being designed out, so the check cannot live in the
  # handlers.
  #
  # Events NOT listed here are reads, UI state (tabs, modals, filters)
  # or already guard themselves with a record — see :log_time below.
  @event_actions %{
    "set_status" => :update_status,
    "tick_check" => :update_status,
    "untick_check" => :update_status,
    "clear_system_tick" => :update_status,
    "complete" => :update_status,
    "skip_task" => :update_status,
    "next_up_confirm" => :update_status,
    "make_ready" => :update_status,
    "ask_ready" => :update_status,
    "make_idle" => :update_status,
    "start_task" => :update_status,
    "reopen" => :update_status,
    "ask_reopen" => :update_status,
    "change_workflow_status" => :update_status,
    "update_progress" => :update_status,
    "toggle_tracking" => :update_status,
    "remove_assignment" => :delete_tasks,
    "reorder_assignments" => :edit_tasks,
    "list_drop" => :edit_tasks,
    # Adding a task through the composer is the same act as the full
    # add-task page — same floor.
    # Placing a task in the plan is the same class of decision as
    # reordering one — it changes where the work sits, not what it is.
    "review_submission" => :edit_tasks,
    # Dragging a card between columns IS a status change, so it answers to
    # the same authorization as the buttons that do it — including the rule
    # that an assignee may move their own task.
    "board_move" => :update_status,
    "save_duration" => :edit_tasks,
    "save_deadline" => :edit_tasks,
    "remove_dependency" => :edit_tasks,
    "detach_subproject" => :edit_tasks,
    # Turning a task into a sub-project and back edits the task and adds or
    # takes away a sub-project: the edit floor here, the adding one
    # (`:create_tasks`, the sub-project form's) in the handler too.
    "make_subproject" => :edit_tasks,
    "make_task" => :edit_tasks,
    "archive_project" => :archive_project,
    "unarchive_project" => :archive_project,
    # Starting is a container-level act, not work: it stamps `started_at`,
    # cements the status catalog into local rows and switches the project's
    # derived state for everyone. It sat in @gated_events with no entry here,
    # so the lifecycle FLAG was the only thing between a viewer and starting
    # somebody else's project. Same floor as archiving — the other
    # irreversible thing that happens to the container rather than to a task.
    "confirm_start_project" => :edit_settings,
    # Giving hours back from a voided invoice makes them billable and
    # editable again: the right that billed them (`generate_invoice`).
    "open_invoices" => :edit_settings,
    "release_invoice_hours" => :edit_settings
  }

  # Task-scoped events carry the task's uuid, and the task is what makes
  # a relationship grant work: the person a task is assigned to may move
  # their own task even when the floor is higher. Resolving the record
  # here (rather than passing nil) is what keeps "assignees can update
  # their own status" true through the interceptor. The project's own
  # workflow status is not a task's to give: not here, whatever uuid its
  # event carries.
  @record_param_events ~w(set_status tick_check untick_check clear_system_tick complete skip_task next_up_confirm make_ready ask_ready make_idle start_task reopen ask_reopen
                          update_progress toggle_tracking remove_assignment save_duration save_deadline
                          detach_subproject)

  # Events that are in no role table because their handler asks the right
  # itself. The insert of a block follows the template rule, which the role
  # table cannot say (a template has no members, so the table would let in
  # only a site admin): `insert_block_open` and `insert_block` ask it of the
  # project read afresh. The others were written with their own check, each in
  # its way (`save_health`, `save_work_entry`, `generate_invoice`, the Move
  # dialog's open and submit through `ProjectMove.run/4`), not necessarily on
  # a fresh read. `ProjectShowEventTablesTest` makes every event of the page
  # stand in `@event_actions`, here, or in its list of events that need no
  # right.
  @self_authorized_events ~w(insert_block_open insert_block save_health save_work_entry
                             generate_invoice move_project_open move_project_submit add_via_tab)

  @doc false
  # For the tests: the events whose handler asks the right itself.
  def __self_authorized_events__, do: @self_authorized_events

  @doc false
  # For the tests: the events checked against a record's own project.
  def __record_param_events__, do: @record_param_events

  @doc false
  # For the tests: the events that belong to a feature gate.
  def __gated_events__, do: @gated_events

  @doc false
  # For the tests: the events checked against a project-level action.
  def __event_actions__, do: @event_actions

  # The × on a "depends on" chip: it asks first (the boss, 2026-11-18 — a
  # silent removal left him not knowing what had happened), saying what
  # the change means for the task.
  attr(:task, :map, required: true)
  attr(:depends_on, :map, default: nil)
  attr(:depends_on_uuid, :string, required: true)
  attr(:class, :string, default: "hover:text-error")
  attr(:role, :string, default: nil)

  defp dependency_remove_button(assigns) do
    lang = L10n.current_content_lang()

    assigns =
      assign(assigns,
        task_label: Assignment.label(assigns.task, lang),
        dep_label:
          if(assigns.depends_on, do: Assignment.label(assigns.depends_on, lang), else: "")
      )

    ~H"""
    <button
      type="button"
      {ConfirmAction.ask("remove_dependency",
        assignment: @task.uuid,
        depends_on: @depends_on_uuid,
        title: gettext("Remove the dependency?"),
        message:
          gettext(
            "“%{task}” will no longer wait for “%{dep}”. It can then be started without “%{dep}” being done. Nobody is notified.",
            task: @task_label,
            dep: @dep_label
          ),
        confirm: gettext("Remove dependency")
      )}
      class={@class}
      role={@role}
      title={gettext("Remove this dependency")}
      aria-label={gettext("Remove the dependency on “%{task}”", task: @dep_label)}
    >
      <.icon name="hero-x-mark" class="w-3 h-3" />
    </button>
    """
  end

  attr(:task, :map, required: true)
  attr(:deps, :list, required: true)
  attr(:can_edit, :boolean, required: true)

  # What the row depends on, in its menu: where the steps go one after another
  # the row says what it waits for, and a chip beside it said the same twice.
  # Who may not remove one gets the line as an item with nothing to press, so
  # that the keys reach it.
  defp dependency_menu_items(assigns) do
    ~H"""
    <li
      :for={dep <- @deps}
      role="none"
      data-menu-dependency={dep.depends_on_uuid}
      class={["text-sm max-w-xs", @can_edit && "flex items-center gap-2 pl-3 pr-1 py-1"]}
    >
      <button
        :if={not @can_edit}
        type="button"
        role="menuitem"
        aria-disabled="true"
        class="flex items-center gap-2 px-3 py-2 rounded-lg w-full text-left cursor-default"
      >
        <.dependency_line dep={dep} />
      </button>
      <.dependency_line :if={@can_edit} dep={dep} />
      <.dependency_remove_button
        :if={@can_edit}
        task={@task}
        depends_on={dep.depends_on}
        depends_on_uuid={dep.depends_on_uuid}
        role="menuitem"
        class="btn btn-ghost btn-xs btn-square shrink-0 hover:text-error max-sm:min-h-11 max-sm:min-w-11"
      />
    </li>
    """
  end

  defp dependency_line(assigns) do
    ~H"""
    <.icon
      name={if(match?(%{depends_on: %{status: "done"}}, @dep), do: "hero-check-circle", else: "hero-arrow-right-circle")}
      class="w-4 h-4 shrink-0 opacity-70"
    />
    <span class="flex-1 min-w-0 whitespace-normal [overflow-wrap:anywhere]">
      {gettext("Depends on: %{task}", task: Assignment.label(@dep.depends_on, L10n.current_content_lang()))}
    </span>
    """
  end

  @impl true
  # A destructive action asks first through core's confirm modal
  # (`Components.ConfirmAction`); only these events may be put behind it.
  def handle_event("request_confirm", params, socket),
    do:
      {:noreply,
       ConfirmAction.request(
         socket,
         params,
         ~w(archive_project remove_assignment review_submission detach_subproject complete
            make_subproject make_task outline_purge generate_invoice remove_dependency
            toggle_tracking skip_task)
       )}

  def handle_event("confirm_action_cancel", _params, socket),
    do: {:noreply, ConfirmAction.clear(socket)}

  def handle_event("confirm_action_ok", _params, socket) do
    case ConfirmAction.take(socket) do
      {nil, socket} -> {:noreply, socket}
      {%{event: event, params: params}, socket} -> handle_event(event, params, socket)
    end
  end

  # The "Move…" dialog — this project (its ⋮ menu) or one of its
  # sub-projects (the row's). `ProjectMove.run/4` checks the mover.
  def handle_event(event, params, socket)
      when event in ~w(move_project_open move_project_change move_project_submit move_project_close),
      do: MoveProject.handle_event(event, params, socket, &after_project_move/2)

  # "Add to project… → <an extension's add>": its tab, mounted afresh with
  # `"intent" => "add"` (see `Extensions.Extension`). Only a tab that offers
  # one, and only for a viewer its write right holds for — the tab asks
  # again for itself on save.
  def handle_event("add_via_tab", %{"tab" => id}, socket) when is_binary(id) do
    case Enum.find(socket.assigns.ext_tabs, &(&1.id == id)) do
      %{add: %{}} = tab ->
        if ext_tab_can_write(socket.assigns, tab) do
          intents = Map.update(socket.assigns.ext_intent, id, 1, &(&1 + 1))
          {:noreply, socket |> assign(ext_intent: intents) |> activate_tab(id)}
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("add_via_tab", _params, socket), do: {:noreply, socket}

  # The side panel beside the list (the boss, 2026-11-18): the viewer's own
  # choice, kept on their account; nothing about the project changes.
  def handle_event("side_panel_toggle", _params, socket) do
    panel = socket.assigns[:side_panel] || %{}
    {:noreply, put_side_panel(socket, Map.put(panel, "open", panel["open"] != true))}
  end

  def handle_event("side_panel_view", %{"view" => view}, socket)
      when view in ~w(discussion activity timeline calendar) do
    panel = socket.assigns[:side_panel] || %{}
    {:noreply, put_side_panel(socket, Map.merge(panel, %{"open" => true, "view" => view}))}
  end

  def handle_event("side_panel_view", _params, socket), do: {:noreply, socket}

  # `PkpWide`: whether the screen is wide enough to show the side panel.
  def handle_event("side_panel_wide", %{"wide" => wide}, socket) when is_boolean(wide),
    do: {:noreply, assign(socket, side_panel_wide: wide)}

  def handle_event("side_panel_wide", _params, socket), do: {:noreply, socket}

  # The typed list's tick: the same act as the row's Done / Reopen buttons,
  # so it goes through them (their feature gate, their permission, their
  # history line). The reply tells the list whether a question was put
  # first — it then takes its tick back until that is answered.
  def handle_event("outline_tick", %{"id" => uuid} = params, socket) when is_binary(uuid) do
    event = if params["done"] == true, do: "complete", else: "reopen"

    # The list has no place for "Undo" beside a ticked line: it asks in the
    # dialog, `quick_done` or not.
    asks = %{"uuid" => uuid, "ask" => "1"}
    params = if params["force"] == true, do: Map.put(asks, "force", "1"), else: asks

    # A question left open by an earlier tick is not this one's, nor is a
    # refusal.
    {:noreply, socket} =
      handle_event(event, params, socket |> ConfirmAction.clear() |> assign(refusal: nil))

    asked =
      socket.assigns[:confirm_action] != nil or
        match?(%{mode: mode} when mode != :subproject, socket.assigns[:next_up])

    case socket.assigns[:refusal] do
      # Said by the list itself (the box goes back), not by a flash too.
      message when is_binary(message) ->
        {:reply, %{error: message}, socket |> assign(refusal: nil) |> clear_flash(:error)}

      _ ->
        {:reply, %{asked: asked}, socket}
    end
  end

  def handle_event("outline_" <> _ = event, params, socket) do
    if socket.assigns.fx[:tasks] do
      OutlineList.handle_event(event, params, socket, fn socket ->
        socket |> sync_project_completion() |> load_assignments()
      end)
    else
      {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    case Map.get(@gated_events, event) do
      nil ->
        authorized_handle_event(event, params, socket)

      gate ->
        if socket.assigns.fx[gate] do
          authorized_handle_event(event, params, socket)
        else
          deny(socket, gettext("This feature is turned off for this project."))
        end
    end
  end

  defp authorized_handle_event(event, params, socket) do
    params = canonical_record(event, params, socket)

    case Map.get(@event_actions, event) do
      nil ->
        run_step(event, params, socket)

      action ->
        if may_run?(event, action, params, socket),
          do: run_step(event, params, socket),
          else: deny(socket, refusal_for(action, event, params, socket))
    end
  end

  # After a sub-project finished by itself, the dialog is about its row and the
  # rows after it, in the project above, which need not be this page's: the
  # right is asked there. Each row's own is asked at the write.
  defp may_run?(
         "next_up_confirm",
         action,
         %{"uuid" => uuid},
         %{assigns: %{next_up: %{mode: :subproject, task_uuid: uuid, project_uuid: above}}} =
           socket
       ) do
    with %Assignment{} = link <- Projects.get_assignment(uuid),
         %Project{} = project <- next_up_project(socket, above) do
      Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, action, link)
    else
      _ -> false
    end
  end

  defp may_run?(event, action, params, socket) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    (Authz.can?(
       scope,
       socket.assigns.project,
       action,
       authz_record(event, params, socket)
     ) and child_task_allowed?(scope, action, event, params, socket)) or
      assignee_event?(scope, action, event, params, socket)
  end

  # Why, where there is more to say than "no": the project is archived, or
  # the viewer moves only their own tasks.
  defp refusal_for(action, event, params, socket) do
    uuid = record_param(event, params)
    row = if is_binary(uuid), do: scoped_assignment(socket, uuid)

    cond do
      Authz.archived_read_only?(socket.assigns.project, action) or
          (row && Authz.archived_read_only?(record_project(socket, row), action)) ->
        archived_refusal()

      action == :update_status and task_event?(event) and
        socket.assigns[:floor_moves] == false and
          match?(%Assignment{child_project_uuid: nil}, row) ->
        gettext("Only the people on this task can move it.")

      true ->
        gettext("You don't have permission to do that here.")
    end
  end

  defp archived_refusal,
    do: gettext("This project is archived. Unarchive it to change its tasks.")

  # A step the person took here. When it finished a sub-project by itself
  # (its last task done, `subproject_auto`), what that unlocks is offered
  # in the usual "next up" dialog — never released without it (Max,
  # 2026-10-31: "go with b"; `Projects.collect_finished_subprojects/1`).
  defp run_step(event, params, socket) do
    {{reply, finished}, held} =
      Handoffs.holding_blocks(fn ->
        Projects.collect_finished_subprojects(fn -> gated_handle_event(event, params, socket) end)
      end)

    held = with_done_note(held, event, params)

    case reply do
      {:noreply, socket} -> {:noreply, socket |> after_step(finished, held) |> refusal_alone()}
      {:reply, map, socket} -> {:reply, map, after_step(socket, finished, held)}
    end
  end

  # The comment typed in the Done dialog goes to whatever that Done let go,
  # in whichever project: the block's own write, and the completion that
  # follows it.
  defp with_done_note(held, "next_up_confirm", params) do
    case next_up_note(params["done_note"]) do
      "" -> held
      note -> Enum.map(held, &Map.put(&1, :note, note))
    end
  end

  defp with_done_note(held, _event, _params), do: held

  # What became ready with this step goes on at once, unless the dialog this
  # step opens asks about it: a waiting row asked about simply stays so.
  defp after_step(socket, finished, held) do
    asked_before = socket.assigns[:next_up]

    socket =
      if finished == [], do: socket, else: offer_subproject_next_up(socket, finished)

    next_up = socket.assigns[:next_up]

    offered =
      if next_up != nil and next_up != asked_before, do: offered_uuids(next_up), else: []

    held = Enum.reject(held, &(Map.get(&1, :step_uuid) in offered))
    Handoffs.enter(held)

    if held == [], do: socket, else: load_assignments(socket)
  end

  # The first finished sub-project whose unlocked rows are still not
  # started; a question already open on the page is not replaced.
  defp offer_subproject_next_up(%{assigns: %{next_up: %{}}} = socket, _finished), do: socket

  defp offer_subproject_next_up(socket, finished) do
    Enum.find_value(finished, socket, fn %{link_uuid: link_uuid, project_uuid: project_uuid} = f ->
      # The rows are the PARENT's (titles, assignees, who is told): offered
      # only to someone who may open that project — roles are per project,
      # and finishing a sub-project's last task needs none in its parent.
      with %Assignment{} = link <- Projects.get_assignment(link_uuid),
           %Project{} = project <- next_up_project(socket, project_uuid),
           true <- may_answer?(socket, project, link),
           rows when rows != [] <- offered_rows(f.row_uuids) do
        next_up =
          socket
          |> build_next_up(:subproject, link, rows, false, project)
          |> Map.put(:rows, if(project.uuid != socket.assigns.project.uuid, do: rows))

        assign(socket, next_up: next_up)
      else
        _ -> nil
      end
    end)
  end

  defp offered_rows(uuids),
    do: uuids |> fresh_next_up_rows() |> Enum.reject(&turn_block?/1)

  # Where the turn passes or assignees are let in, a question its viewer
  # could not confirm is not asked: where it passes the rows go on, else
  # they wait as they are.
  defp may_answer?(socket, project, link) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    asked? = not (Handoffs.passes?(project) or Authz.assignee_access?(project))

    Authz.can?(scope, project, :view) and
      (asked? or Authz.can?(scope, project, :update_status, link))
  end

  defp next_up_project(socket, project_uuid) do
    if project_uuid == socket.assigns.project.uuid,
      do: socket.assigns.project,
      else: Projects.get_project(project_uuid)
  end

  defp fresh_next_up_rows(uuids) do
    for uuid <- uuids,
        %Assignment{status: status} = row <- [Projects.get_assignment(uuid)],
        status in ["waiting", "todo"],
        do: row
  end

  # A task of an expanded sub-project that is the viewer's own through
  # `assignee_access`: the page's floor has no record for it and would
  # refuse, so the flag's grant is asked of the task and its own project.
  # Nothing but that grant passes here (`Authz.assignee_may?/4`).
  defp assignee_event?(scope, action, event, params, socket) do
    with uuid when is_binary(uuid) <- record_param(event, params),
         true <- task_event?(event),
         %Assignment{} = record <- scoped_assignment(socket, uuid) do
      Authz.assignee_may?(scope, record_project(socket, record), action, record)
    else
      _ -> false
    end
  end

  # Not a task's to give, whatever uuid the event carries: the project's own
  # workflow status, and whether a task is tracked in percent.
  @not_task_events ~w(change_workflow_status toggle_tracking)

  defp task_event?(event), do: event not in @not_task_events

  # Where the flag is on, no task's assignee grant reaches this: it asks the
  # floor alone.
  defp authz_record("toggle_tracking", %{"uuid" => uuid}, socket) do
    if Authz.assignee_access_state(socket.assigns.project) == :off,
      do: own_row(socket, uuid)
  end

  defp authz_record(event, %{"uuid" => uuid}, socket) when is_binary(uuid) do
    if event in @record_param_events do
      own_row(socket, uuid)
    end
  end

  defp authz_record("board_move", %{"moved_id" => uuid}, socket) when is_binary(uuid) do
    Enum.find(socket.assigns[:assignments] || [], &(&1.uuid == uuid))
  end

  defp authz_record(_event, _params, _socket), do: nil

  defp own_row(socket, uuid),
    do: Enum.find(socket.assigns[:assignments] || [], &(&1.uuid == uuid))

  # A task of an expanded sub-project is drawn on this page and
  # `scoped_assignment/2` accepts it, but the check above judged it under
  # THIS project's floors (and with no record). Ask its own project too, so
  # a right held here never writes to a sub-project the viewer has none in.
  defp child_task_allowed?(scope, action, event, params, socket) do
    uuid = record_param(event, params)

    cond do
      not is_binary(uuid) -> true
      Enum.any?(socket.assigns[:assignments] || [], &(&1.uuid == uuid)) -> true
      not displayed_child_task?(socket, uuid) -> true
      true -> child_project_allows?(scope, action, uuid)
    end
  end

  # Every description a row may show (each language's, the task's own),
  # its pictures read once per project — a row's pictures are its
  # project's (`InlineImages`' holder rule).
  defp row_image_urls(rows, scope) do
    rows
    |> Enum.group_by(& &1.project_uuid)
    |> Enum.reduce(%{}, fn {_project, group}, acc ->
      texts = Enum.flat_map(group, &description_texts/1)

      Map.merge(
        acc,
        PhoenixKitProjects.InlineImages.urls_for(texts, scope, holder: hd(group))
      )
    end)
  end

  defp description_texts(%Assignment{} = a) do
    task = if match?(%TaskSchema{}, a.task), do: a.task

    [a.description, task && task.description] ++
      translated_descriptions(a.translations) ++
      translated_descriptions(task && task.translations)
  end

  defp translated_descriptions(%{} = translations),
    do: for({_lang, %{"description" => d}} <- translations, do: d)

  defp translated_descriptions(_), do: []

  defp record_project(socket, %Assignment{project_uuid: pid}) when is_binary(pid) do
    if pid == socket.assigns.project.uuid,
      do: socket.assigns.project,
      else: Projects.get_project(pid) || socket.assigns.project
  end

  defp record_project(socket, _record), do: socket.assigns.project

  defp child_project_allows?(scope, action, uuid) do
    with %Assignment{} = a <- Projects.get_assignment(uuid),
         %Project{} = child <- Projects.get_project(a.project_uuid) do
      Authz.can?(scope, child, action, a)
    else
      _ -> false
    end
  end

  defp tick_check(event, check_uuid, %Assignment{uuid: uuid}, socket) do
    opts = [assignment_uuid: uuid, actor_uuid: Activity.actor_uuid(socket)]

    if event == "tick_check",
      do: Checks.tick(check_uuid, opts),
      else: Checks.untick(check_uuid, opts)
  end

  defp record_param("board_move", %{"moved_id" => uuid}), do: uuid
  defp record_param(event, %{"uuid" => uuid}) when event in @record_param_events, do: uuid
  defp record_param(_event, _params), do: nil

  # The record param as the uuid the handler will act on. The handlers
  # resolve it through `scoped_assignment/2`, which also takes a task ref
  # or an upper-case or padded uuid; the checks above compare strings, so
  # any other spelling of a sub-project's task read as "not on this page"
  # there and was then written with this project's rights. `save_duration`
  # writes the row the page holds open, whatever the event says.
  defp canonical_record("save_duration", params, socket),
    do: Map.put(params, "uuid", socket.assigns[:editing_duration_uuid])

  defp canonical_record(event, params, _socket) do
    key = if event == "board_move", do: "moved_id", else: "uuid"

    case params do
      %{^key => raw}
      when is_binary(raw) and (event == "board_move" or event in @record_param_events) ->
        Map.put(params, key, canonical_uuid(raw))

      _ ->
        params
    end
  end

  defp canonical_uuid(raw) do
    case Refs.parse(raw) do
      {:uuid, uuid} ->
        uuid

      {:task, _key, _number} ->
        case Projects.get_assignment(raw) do
          %Assignment{uuid: uuid} -> uuid
          nil -> raw
        end

      _ ->
        raw
    end
  end

  # Honour the drop position without ever renumbering from what the client
  # could see.
  #
  # The column's `ordered_ids` is a PARTIAL list, so writing it as positions
  # would shove every card in the other columns to the end of the plan. Only
  # ONE thing is taken from it — which card the moved one now sits before, or
  # after when it is the last — and the new order is then rebuilt from the
  # server's complete list. Every card the client never saw keeps its relative
  # place; exactly one moves. With no card of its project beside it the order
  # stays.
  @spec reposition_from_drop(Phoenix.LiveView.Socket.t(), Assignment.t(), term()) ::
          :moved | :kept
  defp reposition_from_drop(socket, %{uuid: uuid} = row, ordered_ids)
       when is_list(ordered_ids) do
    rows = rows_beside(socket.assigns, row.project_uuid)
    all = Enum.map(rows, & &1.uuid)

    rest = List.delete(all, uuid)

    with true <- uuid in all,
         {above, [_moved | below]} <- Enum.split_while(ordered_ids, &(&1 != uuid)),
         at when is_integer(at) <- drop_index(rest, above, below),
         reordered when reordered != all <- rest |> List.insert_at(at, uuid) |> keep_outline(rows) do
      Projects.reorder_assignments(row.project_uuid, reordered,
        actor_uuid: Activity.actor_uuid(socket),
        broadcast: false
      )

      :moved
    else
      _ -> :kept
    end
  end

  defp reposition_from_drop(_socket, _row, _ordered_ids), do: :kept

  # Before the first card below it, else after the nearest one above. Looked up
  # in the server's own list, so a uuid the client invented is not found.
  defp drop_index(rest, above, below) do
    place = &Enum.find_index(rest, fn uuid -> uuid == &1 end)

    case Enum.find_value(below, place) do
      nil ->
        with at when is_integer(at) <- above |> Enum.reverse() |> Enum.find_value(place),
             do: at + 1

      at ->
        at
    end
  end

  # The card landing somewhere other than where it was let go reads as a bug,
  # whatever the data model says. The order is the plan, though, and the drop's
  # gate is only `:update_status`: who may move a card but not edit the plan
  # (reorder_assignments' `:edit_tasks`) changes its status and nothing else.
  defp order_from_drop(socket, row, params) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    if drop_orders?(row, params["fromStatus"], params["status"]) and
         Authz.can?(scope, record_project(socket, row), :edit_tasks),
       do: reposition_from_drop(socket, row, params["ordered_ids"]),
       else: :kept
  end

  # Whether a drop says anything about the order of the steps. Within its column
  # always. Into another one not where the strict order acts: there it is the
  # plan, and a column mostly empty says nothing about it.
  defp drop_orders?(row, from, to), do: from == to or not Order.enabled?(row.project_uuid)

  # The rows of a project on the page: its own, or a block's.
  defp rows_beside(assigns, project_uuid) do
    %{project: project, assignments: rows, subproject_child_tasks: child_tasks} = assigns

    if project_uuid == project.uuid,
      do: rows,
      else:
        child_tasks
        |> Map.values()
        |> Enum.find([], &match?([%{project_uuid: ^project_uuid} | _], &1))
  end

  # What holds a card in "Waiting", stored there or not. A step is asked about
  # again: what it waited for may be done since the page was read.
  defp card_held(socket, %{uuid: uuid} = row) do
    %{locked_blocks: locked, gate_hints: hints} = socket.assigns

    case locked do
      %{^uuid => %{reasons: reasons}} ->
        reasons

      _ ->
        if row.status in ~w(waiting todo) and order_holds?(gate_row(hints, row)["in_progress"]),
          do: order_reasons(row)
    end
    |> case do
      [_ | _] = reasons -> reasons
      _ -> nil
    end
  end

  defp order_holds?(hint), do: hint != nil and hint.order != nil

  # What the strict order holds the row back for, as stored now; empty where it
  # does not act.
  defp order_reasons(%{uuid: uuid, project_uuid: project_uuid} = row),
    do: project_uuid |> Gate.order_refusals([row]) |> Map.get(uuid, [])

  # The write judges the start of a step, not that of a block which follows its
  # tasks (`Gate`): the page draws no such button.
  defp held_block_reasons(%{child_project_uuid: child, status: status} = row)
       when is_binary(child) and status in ["waiting", "todo"],
       do: order_reasons(row)

  defp held_block_reasons(_row), do: []

  # A release of a step the order holds is refused with what it waits for, as
  # its start is.
  defp release_held(socket, reasons),
    do: maybe_sync_and_reload({:error, socket, refusal_text(socket, reasons)})

  # Which step a drop into a column is. Into "can be started": a waiting
  # card is released, a started or done one reopened. Into "waiting": put
  # back to idle. A waiting card dropped into "in progress" is released
  # too, not started — "Ready to start" is where its people are told, and
  # a drag must not be the way round that.
  defp board_step(%Assignment{status: "waiting"}, to) when to in ["todo", "in_progress"],
    do: "ask_ready"

  defp board_step(_assignment, "todo"), do: "reopen"
  defp board_step(_assignment, "waiting"), do: "make_idle"
  defp board_step(_assignment, "in_progress"), do: "start_task"
  defp board_step(_assignment, "done"), do: "complete"

  # The step a status picked in the popup is. Into "can be started": a
  # waiting task is released (who to tell), a started one put back. A done
  # task goes back anywhere only through the reopen's "why".
  defp status_step(%Assignment{status: same}, same), do: nil
  defp status_step(_a, "done"), do: "complete"
  defp status_step(%Assignment{status: "waiting"}, "todo"), do: "ask_ready"
  defp status_step(%Assignment{status: "done"}, _to), do: "ask_reopen"
  defp status_step(_a, "todo"), do: "reopen"
  defp status_step(_a, "in_progress"), do: "start_task"
  defp status_step(_a, "waiting"), do: "make_idle"

  defp same_status(_a, nil), do: :ok
  defp same_status(%Assignment{status: status}, status), do: :ok
  defp same_status(_a, _from), do: :stale

  defp stale_status(socket, uuid, "done") do
    case scoped_assignment(socket, uuid) do
      %Assignment{status: "done"} = a -> already_done(socket, a)
      _ -> {:noreply, socket |> put_stale_flash() |> load_assignments()}
    end
  end

  defp stale_status(socket, _uuid, _to),
    do: {:noreply, socket |> put_stale_flash() |> load_assignments()}

  # Where a reopen goes: "can be started", unless the status menu picked
  # another the row is still offered.
  defp reopen_to(socket, a, %{"to" => to}) when to in ["waiting", "in_progress"],
    do: if(to in status_choices(socket, a), do: to, else: "todo")

  defp reopen_to(_socket, _a, _params), do: "todo"

  # The statuses the popup offers a row — the task form's own rule
  # (`AssignmentStatusBadge.choices/2`).
  defp status_choices(socket, %Assignment{} = a),
    do: AssignmentStatusBadge.choices(a, socket.assigns.fx)

  # Through `handle_event/3`, not straight to the handler: the step's own
  # feature gate and permission apply to a drag as to its button — with
  # the in-progress step off, a drop into that column starts nothing.
  defp delegate_board_move(socket, assignment, to) do
    # What this drop says, not what was said before it (`board_move`).
    socket = assign(socket, said: nil)

    case handle_event(board_step(assignment, to), %{"uuid" => assignment.uuid}, socket) do
      {:noreply, socket} -> socket
      {:reply, _reply, socket} -> socket
    end
  end

  # A held row stands in the column it reads as, not in its stored status's:
  # dropped there it is only reordered, and it does not leave that column by
  # being dragged.
  defp drop_card(socket, assignment, status, held) do
    same? = status == assignment.status and held == nil

    cond do
      same? or card_status(socket.assigns, assignment) == status -> socket
      held -> put_flash(socket, :error, refusal_text(socket, held))
      status not in status_choices(socket, assignment) -> socket
      true -> delegate_board_move(socket, assignment, status)
    end
  end

  # A gate's own refusal (feature off, no permission) is the better message, and
  # so is who closed the task or is closing it.
  defp say_why_not(socket) do
    if Phoenix.Flash.get(socket.assigns.flash, :error) || socket.assigns.said,
      do: socket,
      else: put_flash(socket, :error, gettext("This task cannot move there."))
  end

  # How a drop ended, read back rather than assumed: the card is where it
  # was dropped, or a dialog asks about it first (the release, next up, the
  # subtasks question), or the step refused or did nothing — a waiting
  # sub-project row has no "reopen" — and the card goes back.
  defp board_outcome(socket, uuid, to, held?) do
    cond do
      board_pending_uuid(socket.assigns) == uuid -> :pending
      # Held, not written yet: the card stays where it was, with its "Undo".
      to == "done" and MapSet.member?(socket.assigns.held_done, uuid) -> :pending
      landed?(socket, scoped_assignment(socket, uuid), to, held?) -> :ok
      true -> :error
    end
  end

  defp landed?(_socket, nil, _to, _held?), do: false

  # A held card was only ever written nothing: it is where it was dropped
  # only in the column it reads as. Any other may have just been written
  # into `to`, whatever the order now holds it as.
  defp landed?(socket, row, to, held?),
    do:
      card_status(socket.assigns, row) == to or
        (not held? and row.status == to)

  # A drop that did not land: the card goes back where it was picked up, or
  # to the column it stands in by now. The client moved it already, and the
  # reload alone cannot undo that — the server's columns did not change, so
  # there is no diff to patch the DOM with. `PkpBoard` puts the card back on
  # this event.
  defp put_card_back(socket, uuid), do: socket |> load_assignments() |> push_card_back(uuid)

  defp push_card_back(%{assigns: assigns} = socket, uuid) do
    card = Enum.find(board_cards(assigns), &(&1.uuid == uuid))

    push_event(socket, "pkp-board:revert", %{
      uuid: uuid,
      column: card && card_status(assigns, card)
    })
  end

  # Whether a drag may do anything: the row is this page's, no Done of this
  # person's is held on it, and it was picked up where it still stands.
  defp card_drag(_socket, nil, _from), do: :gone

  defp card_drag(%{assigns: assigns}, row, from) do
    cond do
      held_done?(assigns.held_done, row) -> :held_done
      card_status(assigns, row) == from -> :ok
      true -> :stale
    end
  end

  # The task a dialog of this page is asking about, if any: its card on
  # the board is marked as waiting for the answer.
  defp board_pending_uuid(assigns) do
    case assigns do
      %{next_up: %{task_uuid: uuid}} -> uuid
      %{confirm_action: %{params: %{"uuid" => uuid}}} -> uuid
      %{reopen_uuid: uuid} when is_binary(uuid) -> uuid
      _ -> nil
    end
  end

  # Lens changes are READS — they narrow what is drawn and write nothing —
  # so they are deliberately absent from @gated_events and @event_actions.
  # Whoever may see the list may narrow it.
  #
  # Every value is whitelisted in the guard rather than trusted: these
  # reach a comparison and an atom, and `String.to_existing_atom/1` on
  # unfiltered input is how a client picks the atom table apart.
  # A card dropped into another column, or elsewhere in its own: the status,
  # then the place (`reposition_from_drop/3`).
  #
  # `fromStatus` is the column the card was picked up in. Where it stands
  # now is the server's to say (`card_status/2`); the two differ when the row
  # was moved while the card was in the hand, and then nothing is written.
  defp gated_handle_event(
         "board_move",
         %{"moved_id" => uuid, "status" => status} = params,
         socket
       )
       when status in ["waiting", "todo", "in_progress", "done"] do
    assignment = scoped_assignment(socket, uuid)

    case card_drag(socket, assignment, params["fromStatus"]) do
      :gone ->
        {:noreply, put_card_back(socket, uuid)}

      :stale ->
        {:noreply, socket} = stale_status(socket, uuid, status)
        {:noreply, push_card_back(socket, uuid)}

      :held_done ->
        socket = if status == "done", do: socket, else: say_why_not(socket)
        {:noreply, put_card_back(socket, uuid)}

      :ok ->
        # Status first, through the very handlers the buttons use rather
        # than a naked `status` write: completing also sets progress to
        # 100, the actor and the timestamp; reopening clears all three.
        # Only where the status popup would let it go: a sub-project that
        # follows its tasks is released or held back by hand, the rest is
        # its tasks' doing.
        held = card_held(socket, assignment)
        socket = drop_card(socket, assignment, status, held)

        case board_outcome(socket, uuid, status, held != nil) do
          :ok ->
            # Then WHERE it was dropped.
            order = order_from_drop(socket, assignment, params)

            # Nothing was written: the page has no change that would take the
            # card back.
            if order == :kept and params["fromStatus"] == status,
              do: {:noreply, put_card_back(socket, uuid)},
              else:
                {:noreply,
                 socket
                 |> push_event("sortable:flash", %{uuid: uuid, status: "ok"})
                 |> load_assignments()}

          # A dialog asks first; the card waits in its old column, marked.
          :pending ->
            {:noreply, put_card_back(socket, uuid)}

          # Said, not flashed green: nothing was written.
          :error ->
            socket = say_why_not(socket)

            {:noreply,
             socket
             |> push_event("sortable:flash", %{uuid: uuid, status: "error"})
             |> put_card_back(uuid)}
        end
    end
  end

  # An out-of-vocabulary destination, or a payload missing its pieces. The
  # columns can only emit the three, so this is a forged event: reload so
  # the optimistic DOM move is undone.
  defp gated_handle_event("board_move", params, socket) do
    case params do
      %{"moved_id" => uuid} when is_binary(uuid) -> {:noreply, put_card_back(socket, uuid)}
      _ -> {:noreply, load_assignments(socket)}
    end
  end

  defp gated_handle_event("open_review", _params, socket) do
    # Opens on the first one already expanded. With a single submission
    # waiting — the common case — that removes a click that told nobody
    # anything.
    first = socket.assigns[:pending_reviews] |> List.first() |> then(&(&1 && &1.uuid))
    {:noreply, assign(socket, review_open?: true, review_selected: first)}
  end

  defp gated_handle_event("select_review", %{"uuid" => uuid}, socket) do
    # Toggle: clicking the open one closes it, so the dialog can be read
    # back down to a list without reaching for the chevron again.
    selected = if socket.assigns[:review_selected] == uuid, do: nil, else: uuid
    {:noreply, assign(socket, review_selected: selected)}
  end

  defp gated_handle_event("close_review", _params, socket) do
    {:noreply, assign(socket, review_open?: false)}
  end

  defp gated_handle_event("review_submission", %{"uuid" => uuid, "decision" => decision}, socket)
       when decision in ["accepted", "rejected"] do
    # Scoped to THIS project's queue rather than looked up by uuid alone:
    # the uuid arrives from the client, and `list_assignments/1` no longer
    # contains pending rows, so `scoped_assignment/2` cannot vouch for it.
    pending = socket.assigns[:pending_reviews] || []

    if Enum.any?(pending, &(&1.uuid == uuid)) do
      Projects.review_assignment(uuid, String.to_existing_atom(decision),
        actor_uuid: Activity.actor_uuid(socket)
      )

      socket = load_assignments(socket)

      # Close on the last one rather than leaving an empty dialog open.
      {:noreply, assign(socket, review_open?: socket.assigns.pending_reviews != [])}
    else
      {:noreply, socket}
    end
  end

  defp gated_handle_event("list_filter_status", %{"tab" => status}, socket)
       when status in ["active", "done", "all"] do
    {:noreply, socket |> assign(list_status: status) |> apply_list_lens()}
  end

  defp gated_handle_event("list_sort", %{"sort" => sort}, socket)
       when sort in ["position", "newest", "recent"] do
    {:noreply,
     socket
     |> assign(list_sort: String.to_existing_atom(sort))
     |> apply_list_lens()}
  end

  # The All comments filter — a read: which task, and whether the project's
  # own thread is mixed in.
  defp gated_handle_event("all_comments_filter", params, socket) do
    task = params["task"] || ""

    task =
      if task == "" or Enum.any?(socket.assigns.assignments, &(&1.uuid == task)),
        do: task,
        else: ""

    {:noreply,
     socket
     |> assign(all_comments_task: task, all_comments_project?: params["project"] == "true")
     |> load_all_comments()}
  end

  defp gated_handle_event("switch_tab", %{"tab" => tab}, socket) do
    # The URL follows on its own: the page carries the canonical address
    # of the active tab in `data-url` and core's PkUrlMirror hook replaces
    # the browser's (router mounts only — `@tab_url_sync?`).
    {:noreply, activate_tab(socket, resolve_switch_target(tab, socket))}
  end

  defp gated_handle_event("complete", %{"uuid" => uuid} = params, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      %Assignment{status: "done"} = a ->
        already_done(socket, a)

      a ->
        complete_or_ask(socket, a, params)
    end
  end

  # Whose Done it is, `QuickDone` asks; of a step below this page only, since
  # the uuid is the browser's and the answer tells whether it is done.
  defp gated_handle_event("undo_done", %{"uuid" => uuid}, socket) when is_binary(uuid) do
    socket =
      with [_] <- rows_below(socket, [uuid]),
           :too_late <- QuickDone.undo(uuid, Activity.actor_uuid(socket)),
           text when is_binary(text) <- HeldDone.too_late_text(uuid, Activity.actor_uuid(socket)) do
        say(socket, text)
      else
        _ -> socket
      end

    {:noreply, load_quick_done(socket)}
  end

  # "Not needed" on an optional step, confirmed. The write refuses what may
  # not be skipped. No target user: the assignee is sent no notification.
  defp gated_handle_event("skip_task", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      a ->
        attrs = %{
          status: "done",
          skipped: true,
          progress_pct: 100,
          completed_by_uuid: Activity.actor_uuid(socket),
          completed_at: DateTime.utc_now()
        }

        socket
        |> update_assignment_with_activity(a, attrs, "projects.assignment_skipped",
          target_uuid: nil,
          metadata: %{"task" => Assignment.label(a), "project" => socket.assigns.project.name}
        )
        |> maybe_sync_and_reload()
    end
  end

  defp gated_handle_event("start_task", %{"uuid" => uuid}, socket) do
    a = scoped_assignment(socket, uuid)

    case a && held_block_reasons(a) do
      nil ->
        {:noreply, socket}

      [_ | _] = reasons ->
        release_held(socket, reasons)

      [] ->
        new_pct = if a.progress_pct == 100, do: 0, else: a.progress_pct

        attrs = %{
          status: "in_progress",
          progress_pct: new_pct,
          started_by_uuid: Activity.actor_uuid(socket),
          started_by_key_uuid: nil
        }

        # Done work started again is no longer done.
        attrs =
          if a.status == "done",
            do: Map.merge(attrs, %{completed_by_uuid: nil, completed_at: nil}),
            else: attrs

        socket
        |> update_assignment_with_activity(a, attrs, "projects.assignment_started",
          metadata: %{"task" => Assignment.label(a)}
        )
        |> maybe_sync_and_reload()
    end
  end

  # ── Change status (the boss, 2026-10-30; a side menu in ⋮ since 10-31) ──
  #
  # The pick runs as the step that status is, through
  # `handle_event/3` again — that step's own feature gate, permission and
  # `expect:` stale guard apply, and its dialogs still ask first:
  #
  #   * to Done — "next up";
  #   * from Waiting to Can be started — the release, "who to tell";
  #   * from Done back to any other — the reopen's "why" (`to` is the status
  #     that was picked).

  # `from` is the status the menu showed: a pick made against a status the
  # task has since left is refused (said, and the page reloaded), not
  # replayed from wherever the task is now.
  defp gated_handle_event("set_status", %{"uuid" => uuid, "status" => to} = params, socket)
       when to in ~w(waiting todo in_progress done) do
    with %Assignment{} = a <- scoped_assignment(socket, uuid),
         :ok <- same_status(a, params["from"]),
         true <- to in status_choices(socket, a),
         step when is_binary(step) <- status_step(a, to) do
      case handle_event(step, %{"uuid" => uuid, "to" => to}, socket) do
        {:noreply, socket} -> {:noreply, socket}
        {:reply, _reply, socket} -> {:noreply, socket}
      end
    else
      :stale -> stale_status(socket, uuid, to)
      _ -> {:noreply, socket}
    end
  end

  # A status the menu never offers (a crafted event): nothing, not a crash.
  defp gated_handle_event("set_status", _params, socket), do: {:noreply, socket}

  # Reopen asks why (the panel, 2026-10-25): the dialog's reason is posted
  # to the task's thread and quoted by the reopen's notice and history line,
  # so the person whose work came back reads ONE message that says what is
  # wrong. The typed list's tick and a board drag reopen without asking.
  # The status menu's "waiting" and "in progress" come through here too:
  # the dialog keeps the status picked.
  defp gated_handle_event("ask_reopen", %{"uuid" => uuid} = params, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      # Kept whole: a task inside an expanded sub-project is not in
      # `@assignments`, and the dialog must open for it too.
      a ->
        {:noreply,
         assign(socket,
           reopen_uuid: uuid,
           reopen_task: a,
           reopen_to: reopen_to(socket, a, params)
         )}
    end
  end

  defp gated_handle_event("close_reopen", _params, socket),
    do: {:noreply, assign(socket, reopen_uuid: nil)}

  # Cancel: nothing was written, so there is nothing to undo.
  defp gated_handle_event("next_up_close", _params, socket),
    do: {:noreply, assign(socket, next_up: nil)}

  # "Keep idle" only marks the task in the dialog; nothing is written
  # until it is confirmed.
  defp gated_handle_event("next_up_toggle_idle", %{"uuid" => uuid}, socket) do
    case socket.assigns.next_up do
      %{mode: mode, idle: idle, can: can} = next_up
      when mode in [:complete, :subproject] and is_binary(uuid) ->
        cond do
          uuid in idle ->
            {:noreply, assign(socket, next_up: %{next_up | idle: idle -- [uuid]})}

          get_in(can, [uuid, :keep]) == true ->
            {:noreply, assign(socket, next_up: %{next_up | idle: [uuid | idle]})}

          true ->
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # After a sub-project finished by itself: its row is done already.
  defp gated_handle_event(
         "next_up_confirm",
         %{"uuid" => uuid} = params,
         %{assigns: %{next_up: %{mode: :subproject, task_uuid: uuid} = next_up}} = socket
       ) do
    if additions_refused?(socket, next_up) do
      keep_next_up(socket, next_up, params, gettext("You may not assign people here."))
    else
      confirm_subproject_next_up(socket, next_up, params)
    end
  end

  defp gated_handle_event("next_up_confirm", %{"uuid" => uuid} = params, socket) do
    with %{task_uuid: ^uuid} = next_up <- socket.assigns.next_up,
         %Assignment{status: status} = a when status != "done" <- scoped_assignment(socket, uuid) do
      held = if next_up.mode == :release, do: order_reasons(a), else: []

      cond do
        # Asked again: the step may have been made to wait while the dialog stood.
        held != [] ->
          socket |> assign(next_up: nil) |> release_held(held)

        additions_refused?(socket, next_up) ->
          keep_next_up(socket, next_up, params, gettext("You may not assign people here."))

        # Judged again: a subtask may have been added while the dialog stood.
        next_up.mode == :complete and closes_others?(socket, a) ->
          message = gettext("You don't have permission to do that here.")
          keep_next_up(socket, next_up, params, message)

        true ->
          next_up = Map.put(next_up, :done_note, next_up_note(params["done_note"]))
          socket = assign(socket, next_up: nil)

          case confirm_next_up(socket, a, next_up, params["notes"]) do
            {:ok, socket, released} ->
              {socket, sent} = post_next_up_comments(socket, next_up, params["notes"])
              {socket, done_sent} = after_done(socket, a, next_up)

              socket
              |> next_up_flash(released, sent + done_sent)
              |> next_up_written(next_up, released)
              |> maybe_sync_and_reload()

            {:error, socket, :stale} ->
              next_up_overtaken(socket, uuid, next_up, params)

            # Refused by what holds the task, or not written.
            {:error, socket, message} when next_up.mode == :complete ->
              keep_next_up(socket, next_up, params, message)

            error ->
              maybe_sync_and_reload(error)
          end
      end
    else
      %Assignment{} ->
        next_up =
          Map.put(socket.assigns.next_up, :done_note, next_up_note(params["done_note"]))

        socket |> assign(next_up: nil) |> next_up_overtaken(uuid, next_up, params)

      _ ->
        {:noreply, socket |> assign(next_up: nil) |> load_assignments()}
    end
  end

  # "Ready to start" on a waiting task: the dialog for that one task — who
  # is told, a comment — and nothing written until it is confirmed.
  defp gated_handle_event("ask_ready", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      %Assignment{status: "waiting"} = a ->
        case order_reasons(a) do
          [] -> {:noreply, assign(socket, next_up: release_dialog(socket, a))}
          reasons -> release_held(socket, reasons)
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Released without the dialog (kept for callers that do not ask; the
  # page's own button opens "Ready to start"): its people are told.
  defp gated_handle_event("make_ready", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      %Assignment{status: "waiting", child_project_uuid: nil} = a ->
        case order_reasons(a) do
          [] -> {:noreply, readiness_reload(socket, set_readiness(socket, a, "todo"))}
          reasons -> release_held(socket, reasons)
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Back to idle — from "can be started", or (a board drag) from started or
  # done work, which reopens it as waiting.
  defp gated_handle_event("make_idle", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      %Assignment{status: "todo"} = a ->
        {:noreply, readiness_reload(socket, set_readiness(socket, a, "waiting"))}

      %Assignment{status: status} = a
      when status in ["in_progress", "done"] and
             (is_nil(a.child_project_uuid) or socket.assigns.fx.subproject_auto != true) ->
        attrs = %{status: "waiting", progress_pct: 0, completed_by_uuid: nil, completed_at: nil}

        socket
        |> update_assignment_with_activity(a, attrs, "projects.assignment_reopened",
          # `to`: back to Waiting, which the history words as such
          metadata: %{"task" => Assignment.label(a), "from" => a.status, "to" => "waiting"}
        )
        |> maybe_sync_and_reload()

      _ ->
        {:noreply, socket}
    end
  end

  defp gated_handle_event("reopen", %{"uuid" => uuid} = params, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      # Not started (a stale tab, a second click): nothing to reopen, and
      # nobody to tell that it was.
      %Assignment{status: status} when status in ["waiting", "todo"] ->
        {:noreply, assign(socket, reopen_uuid: nil)}

      a ->
        reason = reopen_reason(params["reason"])
        to = reopen_to(socket, a, params)

        attrs = %{
          status: to,
          progress_pct: 0,
          completed_by_uuid: nil,
          completed_at: nil
        }

        attrs =
          if to == "in_progress",
            do:
              Map.merge(attrs, %{
                started_by_uuid: Activity.actor_uuid(socket),
                started_by_key_uuid: nil
              }),
            else: attrs

        meta =
          if reason == "",
            do: %{"task" => Assignment.label(a)},
            else: %{"task" => Assignment.label(a), "reason" => reason}

        # Back to Waiting is worded as such by the history.
        meta =
          if to == "waiting",
            do: Map.merge(meta, %{"from" => a.status, "to" => to}),
            else: meta

        # The reopen first, the reason's comment only once it happened: a
        # refused reopen must not leave a reason under a task still done.
        socket
        |> assign(reopen_uuid: nil)
        |> update_assignment_with_activity(a, attrs, "projects.assignment_reopened",
          metadata: meta
        )
        |> then(fn
          {:ok, socket} -> {:ok, post_reopen_reason(socket, a, reason)}
          other -> other
        end)
        |> maybe_sync_and_reload()
    end
  end

  defp gated_handle_event("edit_duration", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      a ->
        # Just flip the assign — the template sources the prefilled
        # values directly from the assignment row via the `:for=` loop
        # variable, so there's nothing to stage into a form here.
        {:noreply, assign(socket, editing_duration_uuid: a.uuid)}
    end
  end

  # The row's deadline popover: a day and a typed time in the viewer's zone
  # ("17", "1730", "17:30", "5:30 pm"), or Clear.
  defp gated_handle_event("save_deadline", %{"uuid" => uuid} = params, socket) do
    with %Assignment{} = a <- scoped_assignment(socket, uuid),
         {:ok, deadline} <- posted_deadline(params) do
      case Projects.update_assignment_form(a, %{deadline: deadline}) do
        {:ok, updated} ->
          changes = PhoenixKitProjects.Changes.assignment(a, updated)

          Activity.log("projects.assignment_updated",
            actor_uuid: Activity.actor_uuid(socket),
            resource_type: "assignment",
            resource_uuid: uuid,
            tell: false,
            metadata: %{"changes" => changes}
          )

          {:noreply, load_assignments(socket)}

        {:error, cs} ->
          {:noreply,
           put_flash(socket, :error, error_summary(cs, gettext("Could not change the deadline.")))}
      end
    else
      :bad_time -> {:noreply, put_flash(socket, :error, gettext("That time could not be read."))}
      _ -> {:noreply, socket}
    end
  end

  defp gated_handle_event("cancel_edit_duration", _params, socket) do
    {:noreply, assign(socket, editing_duration_uuid: nil)}
  end

  defp gated_handle_event(
         "save_duration",
         %{"estimated_duration" => dur, "estimated_duration_unit" => unit},
         socket
       ) do
    uuid = socket.assigns.editing_duration_uuid

    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      a ->
        old_dur = "#{a.estimated_duration} #{a.estimated_duration_unit}"
        attrs = %{estimated_duration: dur, estimated_duration_unit: unit}

        case Projects.update_assignment_form(a, attrs) do
          {:ok, _} ->
            Activity.log("projects.assignment_duration_changed",
              actor_uuid: Activity.actor_uuid(socket),
              resource_type: "assignment",
              resource_uuid: uuid,
              metadata: %{
                "task" => Assignment.label(a),
                "from" => old_dur,
                "to" => "#{dur} #{unit}"
              }
            )

            recompute_owning_subproject(socket, a)

            {:noreply,
             socket
             |> assign(editing_duration_uuid: nil)
             |> load_assignments()}

          {:error, cs} ->
            Activity.log_failed("projects.assignment_duration_changed",
              actor_uuid: Activity.actor_uuid(socket),
              resource_type: "assignment",
              resource_uuid: uuid,
              metadata: %{
                "task" => Assignment.label(a),
                "from" => old_dur,
                "to" => "#{dur} #{unit}"
              }
            )

            {:noreply,
             socket
             |> assign(editing_duration_uuid: nil)
             |> put_flash(:error, error_summary(cs, gettext("Could not update duration.")))}
        end
    end
  end

  defp gated_handle_event("remove_assignment", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      %Assignment{child_project_uuid: nil} = a ->
        if Projects.subproject_below?(a),
          do: {:noreply, put_flash(socket, :error, subproject_below_message())},
          else: do_remove_assignment(socket, a)

      a ->
        do_remove_assignment(socket, a)
    end
  end

  # ── Sub-projects (V127) ──────────────────────────────────────────

  defp gated_handle_event("toggle_subproject", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      %Assignment{uuid: uuid, child_project_uuid: child_uuid} when is_binary(child_uuid) ->
        # Keyed on the row's own uuid, never the posted spelling (a ref or an
        # upper-case uuid resolves too): two spellings of one row would
        # subscribe twice and leave one behind on collapse.
        expanded = socket.assigns.expanded_subprojects
        socket = update(socket, :folded_by_hand, &MapSet.put(&1, uuid))

        if MapSet.member?(expanded, uuid) do
          {:noreply,
           socket
           |> assign(expanded_subprojects: MapSet.delete(expanded, uuid))
           |> hear_blocks()}
        else
          {:noreply, expand_subproject(socket, %{uuid: uuid, child_project_uuid: child_uuid})}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # No menu renders this any more ("Move…" replaced it), but the event is
  # kept for embeds and old clients. Taking a sub-project out of its parent
  # moves it, so it goes through `ProjectMove.run/4` — the same rights as
  # the Move… dialog (`:edit_settings` on the sub-project, an owner's) and
  # the host's move lock — never just `:edit_tasks` on the parent.
  defp gated_handle_event("detach_subproject", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      %Assignment{child_project_uuid: child_uuid} when is_binary(child_uuid) ->
        detach_subproject(socket, child_uuid)

      _ ->
        {:noreply, socket}
    end
  end

  # A task made a sub-project and back, in place (`TaskConversion`, the
  # panel of 2026-10-31): the row keeps everything that hangs off it.
  defp gated_handle_event("make_subproject", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      %Assignment{child_project_uuid: nil} = a ->
        convert(socket, a, :to_subproject)

      _ ->
        {:noreply, socket}
    end
  end

  defp gated_handle_event("make_task", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      %Assignment{child_project_uuid: child_uuid} = a when is_binary(child_uuid) ->
        # The project is archived on the way: a host's move lock holds it
        # here as it holds a detach.
        case child_uuid |> Projects.get_project() |> locked_reason() do
          nil -> convert(socket, a, :to_task)
          locked -> {:noreply, put_flash(socket, :error, locked)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # The slider moves progress; a status change it implies follows the same
  # rules as the status buttons. 100 on an open task is a completion
  # (`complete_or_ask/3`: the subtask question, "next up"); the in-progress
  # step only where the project has it; a waiting task is never released
  # here (that is "Ready to start", which asks who to tell).
  defp gated_handle_event("update_progress", %{"uuid" => uuid, "progress_pct" => pct_str}, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      %Assignment{status: status} = a when status != "done" ->
        case parse_pct(pct_str) do
          100 -> complete_or_ask(socket, a, %{})
          pct -> do_update_progress(socket, a, pct)
        end

      a ->
        do_update_progress(socket, a, parse_pct(pct_str))
    end
  end

  # A condition ticked (or the tick taken back). The row comes through
  # `scoped_assignment/2` and the tick is written for THAT row: a condition of
  # another task answers `:stale` and nothing is written (`Checks.tick/2`).
  # Who may is `:update_status`, asked before this runs.
  defp gated_handle_event(event, %{"uuid" => uuid, "check_uuid" => check_uuid}, socket)
       when event in ~w(tick_check untick_check) do
    with %Assignment{} = a <- scoped_assignment(socket, uuid),
         {:ok, _check} <- tick_check(event, check_uuid, a, socket) do
      {:noreply, load_assignments(socket)}
    else
      nil ->
        {:noreply, put_flash(socket, :error, Checks.error_message(:stale))}

      {:error, reason} when is_atom(reason) ->
        {:noreply, put_flash(socket, :error, Checks.error_message(reason))}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Could not save the tick."))}
    end
  end

  defp gated_handle_event(event, _params, socket) when event in ~w(tick_check untick_check),
    do: {:noreply, socket}

  # The system's tick taken back by someone who may change the module's
  # settings, where the check is switched off or not offered (a "yes" that
  # was wrong, a payment reversed); `:update_status` was asked before this
  # runs, the right to the settings is asked here.
  defp gated_handle_event(
         "clear_system_tick",
         %{"uuid" => uuid, "check_uuid" => check_uuid},
         socket
       ) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    with true <- Authz.settings?(scope) or {:error, :system_rights},
         %Assignment{} = a <- scoped_assignment(socket, uuid),
         {:ok, _check} <-
           Checks.clear_system_tick(check_uuid,
             assignment_uuid: a.uuid,
             actor_uuid: Activity.actor_uuid(socket),
             system_rights?: true
           ) do
      {:noreply, load_assignments(socket)}
    else
      nil ->
        {:noreply, put_flash(socket, :error, Checks.error_message(:stale))}

      {:error, reason} when is_atom(reason) ->
        {:noreply, put_flash(socket, :error, Checks.error_message(reason))}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Could not save the tick."))}
    end
  end

  defp gated_handle_event("clear_system_tick", _params, socket), do: {:noreply, socket}

  # The window of templates to insert as a block, and the insert. Neither is
  # in @event_actions: a template has no members, so the role table would let
  # in only a site admin, where adding a sub-project to a template in the form
  # asks the projects module. The rights are asked here (`InsertBlock`), of
  # the page's own project read afresh; the template is the one parameter,
  # and `Projects.insert_template_copy/3` judges it.
  defp gated_handle_event("insert_block_open", _params, socket) do
    case block_target(socket) do
      %Project{} = target ->
        {:noreply, assign(socket, insert_block: InsertBlock.state(target))}

      nil ->
        {:noreply, put_block_error(socket, block_refusal(socket))}
    end
  end

  defp gated_handle_event("insert_block", %{"template" => template}, socket)
       when is_binary(template) do
    case block_target(socket) do
      %Project{uuid: uuid} ->
        case Projects.insert_template_copy(uuid, template,
               actor_uuid: Activity.actor_uuid(socket)
             ) do
          {:ok, _block} ->
            {:noreply,
             socket
             |> assign(insert_block: nil)
             |> put_flash(:info, gettext("Block inserted."))
             |> load_assignments()}

          {:error, reason} ->
            {:noreply, put_block_error(socket, InsertBlock.error_text(reason))}
        end

      nil ->
        {:noreply, put_block_error(socket, block_refusal(socket))}
    end
  end

  defp gated_handle_event("insert_block", _params, socket), do: {:noreply, socket}

  defp gated_handle_event("insert_block_close", _params, socket),
    do: {:noreply, assign(socket, insert_block: nil)}

  defp gated_handle_event("toggle_checks", %{"uuid" => uuid}, socket) do
    %{checks_open: open, checks_toggled: toggled, check_view: ck} = socket.assigns

    if Map.has_key?(ck.rows, uuid) do
      open? = not MapSet.member?(open, uuid)
      open = if open?, do: MapSet.put(open, uuid), else: MapSet.delete(open, uuid)

      {:noreply, assign(socket, checks_open: open, checks_toggled: Map.put(toggled, uuid, open?))}
    else
      {:noreply, socket}
    end
  end

  defp gated_handle_event("toggle_tracking", %{"uuid" => uuid}, socket) do
    case scoped_assignment(socket, uuid) do
      nil ->
        {:noreply, socket}

      a ->
        new_value = not a.track_progress

        case Projects.update_assignment_form(a, %{track_progress: new_value}) do
          {:ok, _} ->
            Activity.log("projects.assignment_tracking_toggled",
              actor_uuid: Activity.actor_uuid(socket),
              resource_type: "assignment",
              resource_uuid: uuid,
              metadata: %{"task" => Assignment.label(a), "track_progress" => new_value}
            )

            recompute_owning_subproject(socket, a)
            {:noreply, load_assignments(socket)}

          {:error, _} ->
            Activity.log_failed("projects.assignment_tracking_toggled",
              actor_uuid: Activity.actor_uuid(socket),
              resource_type: "assignment",
              resource_uuid: uuid,
              metadata: %{"task" => Assignment.label(a), "track_progress" => new_value}
            )

            {:noreply, put_flash(socket, :error, gettext("Could not toggle tracking."))}
        end
    end
  end

  defp gated_handle_event(
         "remove_dependency",
         %{"assignment" => a_uuid, "depends_on" => d_uuid},
         socket
       ) do
    # Both endpoints must be rows this page shows — its own, or a task of an
    # expanded sub-project (the inset draws the × too, and a check against
    # this project only made that × do nothing) — and of ONE project. A
    # sub-project's edge also needs `:edit_tasks` in that sub-project: the
    # dispatcher asked it of this one. Anything else is a silent no-op.
    # An actual `remove_dependency/2` failure is rare but logged via
    # `log_failed` so a Postgres outage doesn't erase the click.
    case dependency_endpoints(socket, a_uuid, d_uuid) do
      {:ok, a_uuid, d_uuid} ->
        case Projects.remove_dependency(a_uuid, d_uuid) do
          {:ok, _} ->
            Activity.log("projects.dependency_removed",
              actor_uuid: Activity.actor_uuid(socket),
              resource_type: "assignment",
              resource_uuid: a_uuid,
              metadata: %{"depends_on_uuid" => d_uuid}
            )

            {:noreply,
             socket
             |> load_assignments()
             |> put_flash(:info, gettext("Dependency removed."))}

          {:error, _} ->
            Activity.log_failed("projects.dependency_removed",
              actor_uuid: Activity.actor_uuid(socket),
              resource_type: "assignment",
              resource_uuid: a_uuid,
              metadata: %{"depends_on_uuid" => d_uuid}
            )

            {:noreply, put_flash(socket, :error, gettext("Could not remove dependency."))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Opens the start-project modal pre-filled with today's date. The
  # actual DB write happens in `confirm_start_project` so users can
  # backdate (project was already running before the system was set up)
  # or future-date (preparing the project but actual start is later).
  # Falls through to a no-op for projects already started — defensive
  # against double-clicks racing the LV's render of the now-hidden
  # button.
  # ── Health (P2b — the hub's manual "Needle") ─────────────────────

  defp gated_handle_event("open_health_modal", _params, socket) do
    {:noreply, assign(socket, health_modal_open: true)}
  end

  defp gated_handle_event("close_invoices", _params, socket),
    do: {:noreply, assign(socket, invoices_open: false, invoice_confirm: nil)}

  defp gated_handle_event("ask_release_invoice", %{"invoice" => uuid}, socket)
       when is_binary(uuid),
       do: {:noreply, assign(socket, invoice_confirm: uuid)}

  defp gated_handle_event("cancel_release_invoice", _params, socket),
    do: {:noreply, assign(socket, invoice_confirm: nil)}

  defp gated_handle_event("close_health_modal", _params, socket) do
    {:noreply, assign(socket, health_modal_open: false)}
  end

  defp gated_handle_event("save_health", %{"status" => status} = params, socket) do
    if Authz.can?(socket.assigns[:phoenix_kit_current_scope], socket.assigns.project, :set_health) do
      case Health.set(socket.assigns.project, status, Map.get(params, "note"),
             actor_uuid: Activity.actor_uuid(socket)
           ) do
        {:ok, project} ->
          {:noreply,
           assign(socket,
             project: project,
             health: Health.get(project),
             health_modal_open: false
           )}

        {:error, :invalid_status} ->
          {:noreply, put_flash(socket, :error, gettext("Pick a health status."))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not update the health."))}
      end
    else
      message =
        if Authz.archived_read_only?(socket.assigns.project, :set_health),
          do: archived_refusal(),
          else: gettext("You don't have permission to set the health.")

      {:noreply, put_flash(socket, :error, message)}
    end
  end

  # ── Work ledger (Step 10) ────────────────────────────────────────
  #
  # Modal open/close is flag-gated (@gated_events); the WRITE also runs
  # the authz resolver — `:log_time` floors at manager, with the
  # assignee relationship grant when the entry targets a task.

  # A task's time is the ledger's; time on the project as a whole is its
  # own switch (`project_time`, off unless the site or the project turns
  # it on — the boss, 2026-10-30).
  defp gated_handle_event("open_log_time", params, socket) do
    uuid = Map.get(params, "uuid")

    if is_nil(uuid) and socket.assigns.fx[:project_time] != true do
      {:noreply,
       put_flash(socket, :error, gettext("This feature is turned off for this project."))}
    else
      {:noreply, assign(socket, log_time_open: true, log_time_uuid: uuid)}
    end
  end

  defp gated_handle_event("close_log_time", _params, socket) do
    {:noreply, assign(socket, log_time_open: false, log_time_uuid: nil)}
  end

  defp gated_handle_event("save_work_entry", params, socket) do
    record =
      case socket.assigns.log_time_uuid do
        nil -> nil
        uuid -> scoped_assignment(socket, uuid)
      end

    cond do
      socket.assigns.log_time_uuid == nil and socket.assigns.fx[:project_time] != true ->
        {:noreply,
         socket
         |> assign(log_time_open: false)
         |> put_flash(:error, gettext("This feature is turned off for this project."))}

      socket.assigns.log_time_uuid != nil and is_nil(record) ->
        {:noreply,
         socket
         |> assign(log_time_open: false, log_time_uuid: nil)
         |> put_flash(:error, gettext("That task is no longer in this project."))}

      # A sub-project's task (expanded here) is judged by its own project.
      not Authz.can?(
        socket.assigns[:phoenix_kit_current_scope],
        record_project(socket, record),
        :log_time,
        record
      ) ->
        {:noreply,
         put_flash(socket, :error, gettext("You don't have permission to log time here."))}

      true ->
        do_save_work_entry(socket, params, record)
    end
  end

  # The ledger→invoice bridge (Phase E): owner-level money action; the
  # heavy lifting + all guards live in Invoicing.
  defp gated_handle_event("generate_invoice", _params, socket) do
    authorized? =
      Authz.can?(
        socket.assigns[:phoenix_kit_current_scope],
        socket.assigns.project,
        :edit_settings
      )

    if authorized? do
      case Invoicing.generate_draft(socket.assigns.project,
             actor_uuid: Activity.actor_uuid(socket)
           ) do
        {:ok, %{line_count: count, total_cents: cents}} ->
          {:noreply,
           put_flash(
             socket,
             :info,
             ngettext(
               "Draft invoice created: 1 line, %{total}. Review it in Billing.",
               "Draft invoice created: %{count} lines, %{total}. Review it in Billing.",
               count,
               total: format_cents(cents)
             )
           )}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, invoice_error(reason))}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You don't have permission to invoice this project."))}
    end
  end

  # The invoices this project's refs point at, each with what Billing says
  # of it now (one read per invoice, on open only), and "Release hours"
  # where Billing says it is void or has no such invoice (D11).
  defp gated_handle_event("open_invoices", _params, socket) do
    {:noreply,
     assign(socket,
       invoices_open: true,
       invoice_confirm: nil,
       invoices_rows: invoice_rows(socket.assigns.project)
     )}
  end

  defp gated_handle_event("release_invoice_hours", %{"invoice" => invoice_uuid}, socket)
       when is_binary(invoice_uuid) do
    project = socket.assigns.project

    socket =
      case Invoicing.release(project, invoice_uuid, actor_uuid: Activity.actor_uuid(socket)) do
        {:ok, %{entries: count, minutes: minutes}} ->
          socket
          |> put_flash(
            :info,
            ngettext(
              "1 entry (%{time}) is billable again.",
              "%{count} entries (%{time}) are billable again.",
              count,
              time: HoursFormat.duration(minutes)
            )
          )
          |> load_ledger()

        {:error, reason} ->
          put_flash(socket, :error, release_error(reason))
      end

    {:noreply, assign(socket, invoice_confirm: nil, invoices_rows: invoice_rows(project))}
  end

  defp gated_handle_event("open_start_modal", _params, socket) do
    if socket.assigns.project.started_at do
      {:noreply, socket}
    else
      {:noreply,
       assign(socket,
         start_modal_open: true,
         start_form: to_form(%{"start_at" => default_start_at_local()})
       )}
    end
  end

  defp gated_handle_event("close_start_modal", _params, socket) do
    {:noreply, assign(socket, start_modal_open: false)}
  end

  defp gated_handle_event("confirm_start_project", %{"start_at" => _} = params, socket) do
    # The day and the site's clock (`TimeInput`), folded back into the
    # `YYYY-MM-DDTHH:mm` the browser's own input posted.
    %{"start_at" => datetime_str} = TimeInput.normalize(params, ["start_at"])

    case parse_start_at(datetime_str) do
      {:ok, started_at} ->
        do_start_project(socket, started_at)

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  defp gated_handle_event("change_workflow_status", %{"status_slug" => slug}, socket) do
    slug = if slug in [nil, ""], do: nil, else: slug
    project = socket.assigns.project
    previous = project.current_status_slug

    case Statuses.set_current_status(project, slug, actor_uuid: Activity.actor_uuid(socket)) do
      {:ok, updated} ->
        Activity.log("projects.project_status_changed",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: updated.uuid,
          metadata: %{
            "name" => updated.name,
            "status_slug" => slug,
            "previous_status_slug" => previous
          }
        )

        {:noreply, socket |> assign(project: updated) |> refresh_status_state()}

      {:error, _reason} ->
        Activity.log_failed("projects.project_status_changed",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata: %{"status_slug" => slug}
        )

        {:noreply, put_flash(socket, :error, gettext("Could not change the status."))}
    end
  end

  defp gated_handle_event("archive_project", _params, socket) do
    case Projects.archive_project(socket.assigns.project) do
      {:ok, project} ->
        Activity.log("projects.project_archived",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata: %{"name" => project.name}
        )

        {:noreply,
         assign(socket, project: project) |> put_flash(:info, gettext("Project archived."))}

      {:error, _} ->
        Activity.log_failed("projects.project_archived",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: socket.assigns.project.uuid,
          metadata: %{"name" => socket.assigns.project.name}
        )

        {:noreply, put_flash(socket, :error, gettext("Could not archive project."))}
    end
  end

  defp gated_handle_event(
         "reorder_assignments",
         _params,
         %{assigns: %{list_manual?: false}} = socket
       ) do
    {:noreply,
     put_flash(
       socket,
       :error,
       gettext("Switch the sort back to Manual order before reordering tasks.")
     )}
  end

  # A drag that may change a row's level (`PkpListDrag`, Max and the panel,
  # 2026-11-25): the hook works out where the branch lands — the parent and
  # the sibling after which it goes, or "last" into a folded parent — and
  # the move is one `Outline.move/3` (branch together, depth first, the
  # cycle and sub-project refusals). Only in the manual order, and only for
  # rows of this project; anything else snaps back.
  defp gated_handle_event("list_drop", _params, %{assigns: %{list_manual?: false}} = socket) do
    {:noreply,
     socket
     |> put_flash(
       :error,
       gettext("Switch the sort back to Manual order before reordering tasks.")
     )
     |> load_assignments()}
  end

  defp gated_handle_event("list_drop", %{"id" => id} = params, socket) when is_binary(id) do
    own = fn uuid -> Enum.find(socket.assigns.assignments, &(&1.uuid == uuid)) end
    # The typed list's write rights, as `outline_nest` asks them (edit AND
    # create tasks, a live project); a change of level also needs subtasks
    # switched on and the whole list on screen, which is what the hook
    # offers it under (the panel, 2026-11-25: the handler alone was looser).
    # Asked of the live scope, as the typed list's own events are: the
    # `outline_can` assign is only as fresh as the last list load.
    can = OutlineList.rights(socket)

    whole? =
      socket.assigns[:list_whole?] != false and
        length(socket.assigns[:visible_assignments] || []) == length(socket.assigns.assignments)

    with true <- can[:edit] == true,
         %Assignment{} = a <- own.(id),
         {:ok, parent} <- drop_parent(params["parent"], own),
         true <- parent == a.parent_uuid or (can[:nest] == true and whole?),
         {:ok, after_uuid} <- drop_after(params["after"], own),
         {:ok, moved} <- Outline.move(a, parent, after_uuid) do
      Activity.log("projects.assignment_moved",
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "assignment",
        resource_uuid: a.uuid,
        # `from_parent`: History tells a reorder from a move under another
        # task (codex, 2026-11-27).
        metadata: %{"parent" => moved.parent_uuid, "from_parent" => a.parent_uuid}
      )

      # The new parent and everything above it unfold: a row moved into a
      # folded branch would otherwise vanish behind the success flash.
      shown =
        if parent,
          do: [
            parent
            | socket.assigns.assignments |> Outline.ancestors(parent) |> Enum.map(& &1.uuid)
          ],
          else: []

      folded = Enum.reduce(shown, assigns_folded(socket), &MapSet.delete(&2, &1))

      {:noreply,
       socket
       |> assign(:outline_folded, folded)
       |> push_event("sortable:flash", %{uuid: id, status: "ok"})
       |> load_assignments()}
    else
      _ ->
        Activity.log_failed("projects.assignment_moved",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "assignment",
          resource_uuid: id
        )

        {:noreply,
         socket
         |> put_flash(:error, gettext("The task cannot go there."))
         |> push_event("pkp-list:revert", %{uuid: id})
         |> load_assignments()}
    end
  end

  defp gated_handle_event("reorder_assignments", %{"ordered_ids" => ordered_ids} = params, socket)
       when is_list(ordered_ids) do
    moved_id = params["moved_id"]
    project_uuid = socket.assigns.project.uuid

    # The hook sends the rows on screen; the write wants the whole plan.
    full_order =
      socket.assigns.assignments
      |> Enum.map(& &1.uuid)
      |> merge_visible_order(ordered_ids)
      |> keep_outline(socket.assigns.assignments)

    case Projects.reorder_assignments(project_uuid, full_order,
           actor_uuid: Activity.actor_uuid(socket)
         ) do
      :ok ->
        {:noreply,
         socket
         |> push_event("sortable:flash", %{uuid: moved_id, status: "ok"})
         |> load_assignments()}

      {:error, :too_many_uuids} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Too many tasks to reorder at once."))
         |> push_event("sortable:flash", %{uuid: moved_id, status: "error"})
         |> load_assignments()}

      {:error, :not_in_project} ->
        # Stale view — a concurrent change moved an assignment out of
        # this project. Snap back to the persisted state.
        {:noreply,
         socket
         |> put_flash(:error, gettext("Tasks have changed; please try again."))
         |> push_event("sortable:flash", %{uuid: moved_id, status: "error"})
         |> load_assignments()}

      {:error, _reason} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Could not reorder tasks."))
         |> push_event("sortable:flash", %{uuid: moved_id, status: "error"})
         |> load_assignments()}
    end
  end

  defp gated_handle_event("unarchive_project", _params, socket) do
    case Projects.unarchive_project(socket.assigns.project) do
      {:ok, project} ->
        Activity.log("projects.project_unarchived",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: project.uuid,
          metadata: %{"name" => project.name}
        )

        {:noreply,
         assign(socket, project: project) |> put_flash(:info, gettext("Project unarchived."))}

      {:error, _} ->
        Activity.log_failed("projects.project_unarchived",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: socket.assigns.project.uuid,
          metadata: %{"name" => socket.assigns.project.name}
        )

        {:noreply, put_flash(socket, :error, gettext("Could not unarchive project."))}
    end
  end

  # An event this page does not know, or a known one with parameters it does
  # not take (a value off a whitelist, a missing uuid): nothing happens. A
  # crash here would restart the page and lose open dialogs and typed text.
  defp gated_handle_event(event, _params, socket) do
    Logger.debug("[ProjectShowLive] ignored event #{inspect(event)}")
    {:noreply, socket}
  end

  # ── Helpers ─────────────────────────────────────────────────────

  # The start's day and time arrive as `YYYY-MM-DDTHH:mm` (no
  # seconds, no timezone): the wall clock where the viewer is, read in their
  # zone (`L10n.from_wall/1`) — the page shows every time in that zone too.
  # Pad seconds when missing so `NaiveDateTime` accepts it.
  defp parse_start_at(value) when is_binary(value) do
    with_seconds = if String.length(value) == 16, do: value <> ":00", else: value

    with {:ok, ndt} <- NaiveDateTime.from_iso8601(with_seconds),
         %DateTime{} = at <- L10n.from_wall(ndt) do
      {:ok, at}
    else
      _ -> {:error, gettext("Invalid date — please pick a valid date and time.")}
    end
  end

  defp parse_start_at(_),
    do: {:error, gettext("Invalid date — please pick a valid date and time.")}

  # The "Use as description" offer: only when the task has no description
  # of its own and a note has a summary to give it.
  # SortableGrid drop handler. Validates the new order against the
  # project's assignments, applies positions atomically, and pushes a
  # `sortable:flash` back so the dragged card flashes green/red. This
  # session reloads explicitly (immediate feedback); OTHER open views
  # (and gantt charts) reload off the `:assignment_reordered` broadcast.
  # Refused unless the manual order is on screen: under "Newest first" a
  # drop describes nothing. The drag handles are already hidden then, but
  # hiding a control has never been the control. (A drop under a STATUS
  # lens is fine — `merge_visible_order/2` folds it into the whole plan.)

  @reason_max 2_000

  # What a reopen's reason may be: text, trimmed, at most @reason_max
  # characters (anything else — a crafted map, a number — is no reason).
  defp reopen_reason(reason) when is_binary(reason),
    do: reason |> String.trim() |> String.slice(0, @reason_max)

  defp reopen_reason(_), do: ""

  # The reason, as a comment on the task — only where the project has its
  # discussions on and the person may comment there; the reopen's own row
  # carries it either way, so the notice quotes it regardless.
  defp post_reopen_reason(socket, _a, ""), do: socket

  defp post_reopen_reason(socket, a, reason) do
    actor = Activity.actor_uuid(socket)

    # The task's own project: an expanded sub-project's task is commented
    # on under that project's rights, not the page's.
    if socket.assigns.comments_enabled and is_binary(actor) and
         Authz.can?(
           socket.assigns[:phoenix_kit_current_scope],
           record_project(socket, a),
           :comment,
           a
         ) do
      case "assignment"
           |> PhoenixKitComments.create_comment(a.uuid, actor, %{
             content: PhoenixKitProjects.RefText.expand(reason),
             metadata: %{"reopen_reason" => true}
           })
           |> notify_mentions(actor) do
        {:ok, _} -> load_comment_counts(socket)
        _ -> socket
      end
    else
      socket
    end
  end

  # A dialog's comment is posted here, not through the comments box, so its
  # `@` mentions are synced and their people told here, as the box does it
  # (the boss, 2026-11-18: a mention notifies, never assigns). Never fails
  # the post it follows.
  defp notify_mentions({:ok, comment} = result, actor) do
    with true <- Code.ensure_loaded?(PhoenixKit.Mentions),
         {:ok, new} <-
           PhoenixKit.Mentions.sync("comment", comment.uuid, comment.content,
             field: "content",
             actor_uuid: actor
           ) do
      PhoenixKit.Mentions.notify(new,
        source_type: comment.resource_type,
        source_uuid: comment.resource_uuid,
        preview: comment.content
      )
    end

    result
  rescue
    _ -> result
  end

  defp notify_mentions(result, _actor), do: result

  defp comments_available? do
    Code.ensure_loaded?(PhoenixKitComments) and PhoenixKitComments.enabled?()
  end

  # Refreshes both the project-level and per-assignment comment
  # counts. Called from mount + after `:comments_updated` so the
  # button badges stay in sync with reality. Cheap: project count is
  # one query, assignment counts are one batched query keyed by
  # uuid — no N+1 even with long timelines.
  defp load_comment_counts(socket) do
    if socket.assigns[:comments_enabled] do
      project_uuid = socket.assigns.project.uuid

      # Rescue narrowed to the shapes we actually expect: comments are
      # optional (UndefinedFunctionError when the module is absent
      # mid-install / mid-Hex-bump) and DB transients shouldn't break
      # the badge. Anything else surfaces and gets fixed.
      project_count =
        try do
          PhoenixKitComments.count_comments("project", project_uuid, status: "published")
        rescue
          UndefinedFunctionError -> 0
          Postgrex.Error -> 0
          DBConnection.OwnershipError -> 0
        catch
          :exit, _reason -> 0
        end

      assignment_uuids = Enum.map(socket.assigns.assignments, & &1.uuid)
      assignment_counts = Projects.comment_counts_for_assignments(assignment_uuids)

      assign(socket,
        project_comment_count: project_count,
        assignment_comment_counts: assignment_counts,
        assignment_note_counts: TaskNotes.count_for_assignments(assignment_uuids)
      )
    else
      socket
    end
  end

  # Every comment on the project's tasks, newest first (the All comments
  # tab): one read over the rows' uuids, narrowed to one task when the
  # filter names one, with the project's own thread when asked. Capped —
  # the tab is for reading what was said lately; each task's view holds
  # its whole thread.
  @all_comments_limit 200

  defp load_all_comments(socket) do
    if socket.assigns[:all_comments?] do
      %{assignments: rows, project: project} = socket.assigns
      task = socket.assigns[:all_comments_task] || ""
      uuids = if task == "", do: Enum.map(rows, & &1.uuid), else: [task]
      project? = socket.assigns[:all_comments_project?] == true and task == ""

      comments =
        from(c in PhoenixKitComments.Comment,
          where: c.status == "published",
          where:
            (c.resource_type == "assignment" and c.resource_uuid in ^uuids) or
              (^project? and c.resource_type == "project" and c.resource_uuid == ^project.uuid),
          # uuid second: v7, so it keeps the order within one second.
          order_by: [desc: c.inserted_at, desc: c.uuid],
          limit: @all_comments_limit,
          preload: [:user]
        )
        |> PhoenixKit.RepoHelper.repo().all()

      assign(socket, all_comments: comments)
    else
      assign(socket, all_comments: [])
    end
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError, UndefinedFunctionError] ->
      Logger.warning("[ProjectShowLive] all comments failed: #{Exception.message(e)}")
      assign(socket, all_comments: [])
  end

  # A comment's words for the list: plain text (a rich comment's tags
  # dropped, a mention by its label); the task's view shows it as written.
  defp comment_text(content) when is_binary(content) do
    content
    |> String.replace(~r/<br\s*\/?>|<\/p>/i, "\n")
    |> String.replace(~r/<[^>]*>/, "")
    |> String.replace(~r/&nbsp;/, " ")
    |> Token.to_plain_text()
    |> String.trim()
  end

  defp comment_text(_), do: ""

  # Label chips per displayed assignment (Phase C). Loaded only when the
  # labels flag resolves on; keyed by assignment uuid over the displayed
  # set (parent rows + expanded children), like the ledger chips.
  defp load_labels(socket) do
    %{project: project, is_template: is_template, fx: fx} = socket.assigns

    if (not is_template and fx[:labels]) && project.uuid do
      displayed =
        Enum.map(socket.assigns.assignments, & &1.uuid) ++
          (socket.assigns.subproject_child_tasks
           |> Map.values()
           |> List.flatten()
           |> Enum.map(& &1.uuid))

      assign(socket, assignment_labels: Labels.labels_for_assignments(displayed))
    else
      assign(socket, assignment_labels: %{})
    end
  end

  # Effort totals + per-task logged-time map (Step 10). Loaded only when
  # the `ledger` flag resolves on for a real project — nil/empty otherwise
  # so the render gates have one thing to check.
  defp load_ledger(socket) do
    %{project: project, is_template: is_template, fx: fx} = socket.assigns

    if (not is_template and fx[:ledger]) && project.uuid do
      # Chips key off the DISPLAYED assignment set (parent rows + expanded
      # child tasks) rather than the project, because child-task entries
      # attribute to the CHILD project. The strip totals stay strictly
      # this project's own effort.
      displayed =
        Enum.map(socket.assigns.assignments, & &1.uuid) ++
          (socket.assigns.subproject_child_tasks
           |> Map.values()
           |> List.flatten()
           |> Enum.map(& &1.uuid))

      per_task = Ledger.totals_for_assignments(displayed)
      owner? = Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :edit_settings)
      billing_on? = Extensions.enabled?(project, "billing_customer")

      assign(socket,
        ledger_totals: Ledger.totals_for_project(project.uuid),
        ledger_minutes: Map.new(per_task, fn {uuid, t} -> {uuid, t.minutes} end),
        # An agent's share of those minutes: the row says the two apart.
        ledger_ai_minutes: Ledger.ai_minutes_for_assignments(displayed),
        ledger_tokens: Map.new(per_task, fn {uuid, t} -> {uuid, t.tokens} end),
        # Cheap availability probe for the Invoice-effort button — the
        # click re-runs the FULL guard chain (authz + profile + rate).
        invoice_ready?: billing_on? and owner?,
        # The Invoices dialog stays reachable while any ref names the
        # project, so hours on a voided invoice can be given back after
        # the billing extension was switched off.
        invoices_menu?: owner? and (billing_on? or Invoicing.any_invoiced?(project.uuid))
      )
    else
      assign(socket,
        ledger_totals: nil,
        ledger_minutes: %{},
        ledger_ai_minutes: %{},
        ledger_tokens: %{},
        invoice_ready?: false,
        invoices_menu?: false
      )
    end
  end

  # Default value for the start's day and time: now on the viewer's wall
  # clock, formatted `YYYY-MM-DDTHH:mm` (what `TimeInput.parts/1` reads) —
  # `parse_start_at/1` reads it back in the same zone.
  defp default_start_at_local do
    DateTime.utc_now()
    |> DateTime.truncate(:second)
    |> L10n.local()
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  # The active tab, derived from the route's live_action. `:gantt` is the gantt
  # tab, `:calendar` the calendar tab; `:show`, `:show_template`, and the
  # embedded (nil live_action) mount all default to the list. Templates never
  # expose the alternate views, so they pin to `:list` even on the `/gantt` /
  # `/calendar` routes (the tab bar + both nested LVs are `not @is_template`).
  # Health labels through this module's gettext backend.
  defp health_label("on_track"), do: gettext("On track")
  defp health_label("some_risk"), do: gettext("Some risk")
  defp health_label("concerned"), do: gettext("Concerned")
  defp health_label(other), do: other

  # A tab whose view flag is off resolves to :list — applied to the mount's
  # route-derived tab (a bookmarked /gantt URL on a timeline-off project) and
  # on live gate changes.
  defp gate_tab(:board, fx), do: if(fx.view_board, do: :board, else: :list)
  defp gate_tab(:gantt, fx), do: if(fx.view_timeline, do: :gantt, else: :list)
  defp gate_tab(:calendar, fx), do: if(fx.view_calendar, do: :calendar, else: :list)
  # History tells the work: a project with no tasks (only a discussion, only
  # whiteboards) keeps its one-tab page and its ⋮ → Activity log.
  defp gate_tab(:history, fx), do: if(fx.tasks, do: :history, else: :list)
  defp gate_tab(tab, _fx), do: tab

  # A `/comments` deep link on a project whose Discussions extension is off
  # (or without the comments package) lands like the bare page.
  defp gate_comments_tab(:comments, {false, _all?}), do: :list
  defp gate_comments_tab(:all_comments, {_thread?, false}), do: :list
  defp gate_comments_tab(tab, _tabs), do: tab

  # The two comment tabs, `{the project's own thread?, all comments?}`:
  # each its own flag, both under Discussions.
  defp comment_tabs(comments?, fx),
    do: {comments? and fx[:project_comments] == true, comments? and fx[:all_comments] == true}

  # With tasks OFF the :list landing has no task surface — land on the first
  # contributed extension tab instead, or on Comments when that is the only
  # thing on (the empty state shows only when there is truly nothing).
  defp resolve_landing_tab(:list, %{tasks: false}, [%{id: first} | _], _comments?), do: first
  defp resolve_landing_tab(:list, %{tasks: false}, [], true), do: :comments
  defp resolve_landing_tab(tab, _fx, _ext_tabs, _comments?), do: tab

  # Contributed tabs from every effectively-enabled extension, flattened to
  # renderable entries. String ids are namespaced ("ext:<ext>:<tab>") so
  # they can never collide with the :list/:gantt/:calendar atoms.
  defp ext_tabs_for(_project, true, _scope), do: []

  defp ext_tabs_for(project, _is_template, scope) do
    project.uuid
    |> Extensions.enabled_for_project()
    |> Enum.filter(fn {ext, _row} ->
      # Sibling-module tabs require that module's permission on the
      # viewer (final panel, Grok — the Registry gate existed unwired).
      # A nil scope is an EMBED mount: the host authorized the surface
      # (the documented embed trust model), so keep current behavior
      # there rather than blanking every tab.
      is_nil(scope) or ExtRegistry.visible_for_scope?(ext, scope)
    end)
    |> Enum.flat_map(fn {ext, row} ->
      ext.tabs
      # A tab that names a feature flag is offered only while the flag
      # resolves on (the Tasks extension's Hours tab and the work ledger).
      |> Enum.filter(&tab_flag_on?(&1, project))
      |> Enum.map(fn tab ->
        %{
          id: "ext:#{ext.key}:#{tab.key}",
          # The URL segment of the tab (`/projects/:id/whiteboards`).
          slug: to_string(tab.key),
          # The declared label is a msgid (`gettext_noop/1` where the tab is
          # declared) — translated where the strip draws it, never here.
          label: tab.label,
          icon: tab.icon || ext.icon,
          lv: tab.lv,
          ext_key: ext.key,
          config: (row && row.config) || %{},
          write_action: write_action(ext),
          # Its entry in "Add to project…", if it offers one.
          add: Map.get(tab, :add)
        }
      end)
    end)
  rescue
    e ->
      Logger.warning("[Projects] ext_tabs_for failed: #{Exception.message(e)}")
      []
  end

  defp tab_flag_on?(%{requires_flag: flag}, project) when is_binary(flag),
    do: Features.on?(project, flag)

  defp tab_flag_on?(_tab, _project), do: true

  # The extension's declared mutating action (its first non-:view
  # permission_action) — resolved by the HOST into the tab session's
  # "can_write" (the host has the scope; the tab doesn't). nil = the
  # extension declares no writes; its tab gets can_write false.
  defp write_action(ext) do
    Enum.find(ext.permission_actions, &(&1 not in [:view, "view"]))
  end

  # Host-side write authorization for a contributed tab: the HOST holds
  # the scope, so it resolves the extension's declared write action and
  # hands the tab a boolean — mutating tabs (whiteboards, events) honor
  # it. A nil scope is an embed mount: host-authorized, per the
  # documented trust model. No declared write action = no writes.
  # A nil scope used to mean "can write" — the embed case, where no on_mount
  # runs, was handed write access to every contributed tab. Fail CLOSED: an
  # unidentified viewer gets read-only. (The mount gate now refuses an
  # unidentified embed outright, so this is the second line rather than the
  # first, but a fail-open authz branch should not exist at all.)
  defp ext_tab_can_write(assigns, tab) do
    case {assigns[:phoenix_kit_current_scope], tab.write_action} do
      {_, nil} -> false
      {nil, _} -> false
      {scope, action} -> Authz.can?(scope, assigns.project, action)
    end
  end

  # Would the viewer have that right, were the archived project restored? The
  # hub answers by the role the viewer acts under; a tab, which knows only the
  # account, could answer more.
  defp ext_tab_can_write_restored(%{project: %{archived_at: nil}}, _tab), do: false

  defp ext_tab_can_write_restored(%{project: project} = assigns, tab),
    do: ext_tab_can_write(%{assigns | project: %{project | archived_at: nil}}, tab)

  defp ext_initial_mounted(active_tab) when is_binary(active_tab), do: MapSet.new([active_tab])
  defp ext_initial_mounted(_), do: MapSet.new()

  defp valid_ext_tab?(socket, id), do: Enum.any?(socket.assigns.ext_tabs, &(&1.id == id))

  # The view tabs are feature-gated: a client event naming a gated-off tab
  # (stale DOM, forged payload) falls back to the list. Extension tab ids
  # are validated against the CURRENT ext_tabs set — an id for a
  # since-disabled extension falls back too.
  # Make a (validated) tab the active one. Every nested surface is
  # lazy-mounted the first time its tab opens and never unmounted — the
  # extension LV, the gantt and the calendar each keep their state across
  # switches. Shared by the switch event and the live re-gate, which used
  # to skip the mount marks and land on an extension tab with no pane
  # (codex, 2026-09-05).
  defp activate_tab(socket, active) do
    ext_mounted =
      if is_binary(active),
        do: MapSet.put(socket.assigns.ext_mounted, active),
        else: socket.assigns.ext_mounted

    socket
    |> assign(active_tab: active, ext_mounted: ext_mounted)
    |> remember_task_view(active)
    |> assign(gantt_mounted?: socket.assigns.gantt_mounted? or active == :gantt)
    |> assign(calendar_mounted?: socket.assigns.calendar_mounted? or active == :calendar)
    |> assign(history_mounted?: socket.assigns.history_mounted? or active == :history)
    |> then(&if(active == :all_comments, do: load_all_comments(&1), else: &1))
  end

  defp resolve_switch_target(tab, socket) do
    %{fx: fx, ext_tabs: ext_tabs} = socket.assigns
    comments? = socket.assigns[:project_thread?] == true

    target =
      case tab do
        "tasks" ->
          gate_tab(socket.assigns.task_view, fx)

        "board" when :erlang.map_get(:view_board, fx) ->
          :board

        "gantt" when :erlang.map_get(:view_timeline, fx) ->
          :gantt

        "calendar" when :erlang.map_get(:view_calendar, fx) ->
          :calendar

        "comments" when comments? ->
          :comments

        "all_comments" ->
          gate_comments_tab(:all_comments, {comments?, socket.assigns[:all_comments?] == true})

        "history" when not socket.assigns.is_template and :erlang.map_get(:tasks, fx) ->
          :history

        "ext:" <> _ ->
          if valid_ext_tab?(socket, tab), do: tab, else: :list

        _ ->
          :list
      end

    # The same landing rule as mount (codex, 2026-09-05): with tasks off a
    # forged "tasks" / unknown tab must land on the first thing that IS on,
    # never on a :list whose pane the project does not render.
    resolve_landing_tab(target, fx, ext_tabs, comments?)
  end

  # The task view that the Tasks top tab reopens: the last one shown.
  defp remember_task_view(socket, tab) when tab in [:list, :board, :gantt, :calendar],
    do: assign(socket, task_view: tab)

  defp remember_task_view(socket, _tab), do: socket

  @doc """
  The TOP-LEVEL tab a view belongs to: the four task views (`:list`,
  `:board`, `:gantt`, `:calendar`) are `:tasks`; everything else — a
  contributed extension tab (`"ext:<ext>:<tab>"`), `:comments` — is itself.
  """
  @spec top_tab_of(atom() | String.t()) :: atom() | String.t()
  def top_tab_of(tab) when tab in [:list, :board, :gantt, :calendar], do: :tasks
  def top_tab_of(tab), do: tab

  # The tab a route names: `live_action` + the `:tab` segment of the
  # extension-tab catch-all. Templates never leave the list.
  defp tab_for_action(_action, _slug, true, _ext_tabs), do: :list

  defp tab_for_action(action, slug, _is_template, ext_tabs) do
    case action do
      :board -> :board
      :gantt -> :gantt
      :calendar -> :calendar
      :comments -> :comments
      :history -> :history
      # `/projects/:id/<tab>` — a contributed extension tab by its key;
      # an unknown segment lands on the first tab like the bare page.
      :ext_tab -> ext_tab_for_slug(ext_tabs, slug) || :list
      _ -> :list
    end
  end

  defp ext_tab_for_slug(ext_tabs, slug) when is_binary(slug) do
    case Enum.find(ext_tabs, &(&1.slug == slug)) do
      %{id: id} -> id
      nil -> nil
    end
  end

  defp ext_tab_for_slug(_ext_tabs, _slug), do: nil

  @doc """
  The canonical address of a tab — what the page hands core's `PkUrlMirror`
  so the browser's URL follows a switch (router mounts only). The task
  views live under `/tasks` (`/tasks/board|timeline|calendar`), Comments at
  `/comments`, a contributed extension tab at `/<its key>`; an unknown tab
  (unreachable after resolution) falls back to the bare project page.
  """
  @spec tab_url(atom() | String.t(), map(), [map()]) :: String.t()
  def tab_url(:list, project, _ext_tabs), do: Paths.project_tasks(project)
  def tab_url(:board, project, _ext_tabs), do: Paths.project_board(project)
  def tab_url(:gantt, project, _ext_tabs), do: Paths.project_gantt(project)
  def tab_url(:calendar, project, _ext_tabs), do: Paths.project_calendar(project)
  def tab_url(:comments, project, _ext_tabs), do: Paths.project_comments(project)
  def tab_url(:history, project, _ext_tabs), do: Paths.project_history(project)

  def tab_url("ext:" <> _ = id, project, ext_tabs) do
    case Enum.find(ext_tabs, &(&1.id == id)) do
      %{slug: slug} -> Paths.project_ext_tab(project, slug)
      nil -> Paths.project(project)
    end
  end

  def tab_url(_tab, project, _ext_tabs), do: Paths.project(project)

  defp do_start_project(socket, started_at) do
    case Projects.start_project(socket.assigns.project, started_at) do
      {:ok, project} ->
        started_now(socket, project, started_at)

      {:error, _} ->
        Activity.log_failed("projects.project_started",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: socket.assigns.project.uuid,
          metadata: %{
            "name" => socket.assigns.project.name,
            "started_at" => DateTime.to_iso8601(started_at)
          }
        )

        {:noreply, put_flash(socket, :error, gettext("Could not start project."))}
    end
  end

  # Already started (another tab, a stale dialog): nothing was written, so
  # nothing is logged; the page shows the start as it stands.
  defp started_now(socket, %{started_at: %DateTime{} = was} = project, started_at) do
    if DateTime.compare(DateTime.truncate(was, :second), DateTime.truncate(started_at, :second)) !=
         :eq do
      {:noreply, assign(socket, project: project, start_modal_open: false)}
    else
      log_started(socket, project, started_at)
    end
  end

  defp started_now(socket, project, started_at), do: log_started(socket, project, started_at)

  defp log_started(socket, project, started_at) do
    Activity.log("projects.project_started",
      actor_uuid: Activity.actor_uuid(socket),
      resource_type: "project",
      resource_uuid: project.uuid,
      metadata: %{
        "name" => project.name,
        "started_at" => DateTime.to_iso8601(started_at)
      }
    )

    {:noreply,
     socket
     |> assign(project: project, start_modal_open: false)
     |> put_flash(:info, gettext("Project started!"))}
  end

  # A slider posts a string; a number or anything else from a crafted event
  # is clamped or read as 0, never a crash of the page.
  defp parse_pct(n) when is_integer(n), do: max(0, min(n, 100))

  defp parse_pct(pct_str) when is_binary(pct_str) do
    case Integer.parse(pct_str) do
      {n, _} -> max(0, min(n, 100))
      :error -> 0
    end
  end

  defp parse_pct(_), do: 0

  # Only reached for an open task below 100, or a done one (100 on an open
  # task completes through `complete_or_ask/3`). The status follows the
  # slider only along the steps the project has: started (`in_progress`)
  # where that step is on, reopened when a done task is pulled back, back
  # to "can be started" at 0 for a started one. A waiting task keeps
  # waiting — releasing it is "Ready to start"'s, which asks who to tell.
  defp progress_attrs(100, %Assignment{status: "done"}, _socket), do: %{progress_pct: 100}

  defp progress_attrs(pct, %Assignment{status: status}, socket) do
    in_progress? = socket.assigns.fx[:in_progress] == true

    to =
      cond do
        status == "waiting" -> "waiting"
        pct == 0 and status in ["in_progress", "done"] -> "todo"
        pct > 0 and in_progress? -> "in_progress"
        status == "done" -> "todo"
        true -> status
      end

    if to == "done" or to == status,
      do: %{progress_pct: pct},
      else: %{progress_pct: pct, status: to, completed_by_uuid: nil, completed_at: nil}
  end

  defp progress_action(%{status: "in_progress"}, _prev), do: "projects.assignment_started"

  defp progress_action(%{status: "todo"}, prev) when prev in ["in_progress", "done"],
    do: "projects.assignment_reopened"

  defp progress_action(_attrs, _prev_status), do: "projects.assignment_progress_updated"

  defp do_update_progress(socket, a, pct) do
    attrs = progress_attrs(pct, a, socket)

    # The server-trusted path, because a reopen clears `completed_by_uuid` /
    # `completed_at`; `expect:` refuses the write when the row's status moved
    # since this page drew it.
    case Projects.update_assignment_status(a, attrs, expect: a.status) do
      {:ok, _} ->
        Activity.log(progress_action(attrs, a.status),
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "assignment",
          resource_uuid: a.uuid,
          metadata: %{"task" => Assignment.label(a), "progress_pct" => pct}
        )

        recompute_owning_subproject(socket, a)

        socket =
          if Map.get(attrs, :status, a.status) != a.status,
            do: sync_project_completion(socket),
            else: socket

        {:noreply, load_assignments(socket)}

      {:error, :stale} ->
        # Someone moved it since the page drew it: show what is there now.
        {:noreply, load_assignments(socket)}

      # Kept where it is (a condition, the order): said, and the slider is
      # drawn again at the value it had.
      {:error, {:refused, reasons}} ->
        {:noreply,
         socket |> put_flash(:error, refusal_text(socket, reasons)) |> load_assignments()}

      {:error, cs} ->
        Activity.log_failed(progress_action(attrs, a.status),
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "assignment",
          resource_uuid: a.uuid,
          metadata: %{"task" => Assignment.label(a), "progress_pct" => pct}
        )

        {:noreply,
         put_flash(socket, :error, error_summary(cs, gettext("Could not update progress.")))}
    end
  end

  # Which kind of assignee a row has, from the fields — only ever asked
  # whether there is one; the name is shown by `assignee_shown/1`.
  defp assignee_type(a) do
    case PhoenixKitProjects.People.assignee_keys(a) do
      [] -> nil
      [{kind, _}] -> String.to_existing_atom(kind)
      _several -> :team
    end
  end

  # The action row's workflow-status select renders under exactly these
  # conditions; the header badge yields to it (one status, not two).
  defp workflow_select?(assigns) do
    assigns.fx.statuses and assigns.statuses_available and assigns.status_options != [] and
      offer?(assigns.rights, assigns.project.uuid, :update_status)
  end

  attr(:project, :map, required: true)
  attr(:embed_mode, :atom, default: nil)
  attr(:link?, :boolean, default: true)

  # "∞ Ongoing" beside the name: a project's popup, opened on the control
  # that makes it so ("Has an end | Ongoing", right under the name).
  defp ongoing_badge(%{link?: false} = assigns) do
    ~H"""
    <span
      class="badge badge-outline badge-info h-8 px-3 text-sm gap-1 whitespace-nowrap max-sm:hidden"
      title={gettext("Ongoing — this project ends only when someone ends it")}
    >
      <span aria-hidden="true">∞</span> {gettext("Ongoing")}
    </span>
    """
  end

  defp ongoing_badge(assigns) do
    ~H"""
    <.smart_link
      navigate={Paths.edit_project(@project.uuid)}
      emit={
        {PhoenixKitProjects.Web.ProjectFormLive,
         %{"live_action" => "edit", "id" => @project.uuid, "pane" => "project"}}
      }
      embed_mode={@embed_mode}
      class="badge badge-outline badge-info h-8 px-3 text-sm gap-1 whitespace-nowrap no-underline max-sm:hidden"
      title={gettext("Ongoing — this project ends only when someone ends it")}
      data-id={"project-ongoing-#{@project.uuid}"}
    >
      <span aria-hidden="true">∞</span> {gettext("Ongoing")}
    </.smart_link>
    """
  end

  attr(:project, :map, required: true)
  attr(:fx, :map, required: true)
  attr(:schedule, :map, default: nil)
  attr(:ledger_totals, :map, default: nil)
  attr(:open_tasks, :integer, default: 0)
  attr(:header, :map, default: %{})
  attr(:can_start?, :boolean, default: true)
  attr(:can_log?, :boolean, default: true)

  defp header_progress(assigns) do
    project = assigns.project

    assigns =
      assign(assigns,
        lifecycle?: assigns.fx[:lifecycle] == true,
        ongoing?: Project.ongoing?(project),
        running?: project.started_at != nil and is_nil(project.completed_at),
        # Ongoing work has no start to press — unless it still waits for a
        # scheduled one, which this brings forward.
        startable?:
          is_nil(project.started_at) and is_nil(project.completed_at) and
            (not Project.ongoing?(project) or project.start_mode == "scheduled"),
        logged?: project_time?(assigns),
        ai?:
          assigns.fx[:ledger] == true and assigns.ledger_totals != nil and
            (assigns.ledger_totals.tokens > 0 or assigns.ledger_totals.cost_cents > 0 or
               assigns.ledger_totals.ai_minutes > 0)
      )

    ~H"""
    <%= if @lifecycle? do %>
      <%!-- "since …" and "N open tasks" are off unless switched on
           (Settings → Header; the boss, 2026-11-02): the start is on the
           Hours tab and in History. --%>
      <span
        :if={@running? and @header["since"] == true}
        class="text-sm text-base-content/70 whitespace-nowrap max-sm:hidden"
        data-since
        title={gettext("Started %{when}", when: L10n.format_datetime(@project.started_at))}
      >
        {gettext("since %{date}", date: L10n.format_short_date(@project.started_at))}
      </span>
      <%!-- Ongoing work has no plan to be ahead of or behind, and no
           finish: what is open now is what it says. --%>
      <span
        :if={@ongoing? and is_nil(@project.completed_at) and @open_tasks > 0 and @header["open_tasks"] == true}
        class="text-sm text-base-content/70 whitespace-nowrap max-sm:hidden"
      >
        {ngettext("%{count} open task", "%{count} open tasks", @open_tasks)}
      </span>
      <%!-- On a phone it has a line of its own, under this one. --%>
      <% mark = plan_mark(@project, @fx, @schedule) %>
      <.mark_badge
        :if={mark}
        mark={mark}
        class="whitespace-nowrap max-sm:hidden"
        title={@schedule.expected_pct && gettext("%{actual}% done vs %{expected}% expected", actual: @schedule.actual_pct, expected: @schedule.expected_pct)}
        data-schedule-mark={@schedule.mark}
      />
      <%= if @startable? and @can_start? do %>
        <span
          :if={@project.start_mode == "scheduled"}
          class="text-sm text-base-content/70 whitespace-nowrap max-sm:hidden"
        >
          {gettext("Scheduled for %{when}", when: L10n.format_datetime(@project.scheduled_start_date))}
        </span>
        <button
          type="button"
          phx-click="open_start_modal"
          class="btn btn-success btn-sm gap-1 max-sm:min-h-11 max-sm:shrink max-sm:min-w-0"
        >
          <.icon name="hero-play" class="w-3.5 h-3.5 shrink-0" />
          <span class="truncate">{if @project.start_mode == "scheduled", do: gettext("Start now"), else: gettext("Start project")}</span>
        </button>
      <% end %>
    <% end %>
    <span :if={@logged? and not @can_log?} class="badge badge-outline h-8 px-3 text-sm gap-1 whitespace-nowrap max-sm:hidden">
      <.icon name="hero-clock" class="w-3 h-3" />
      {format_minutes(@ledger_totals.time_minutes)}
    </span>
    <button
      :if={@logged? and @can_log?}
      type="button"
      phx-click="open_log_time"
      id={"project-logged-#{@project.uuid}"}
      class="badge badge-outline h-8 px-3 text-sm gap-1 cursor-pointer whitespace-nowrap hover:bg-primary hover:text-primary-content hover:border-primary max-sm:hidden"
      title={gettext("Time logged on this project — click to log more")}
    >
      <.icon name="hero-clock" class="w-3 h-3" />
      {format_minutes(@ledger_totals.time_minutes)}
      <span :if={@fx[:billable] and @ledger_totals.billable_minutes > 0} class="opacity-70">
        {gettext("(%{amount} billable)", amount: format_minutes(@ledger_totals.billable_minutes))}
      </span>
    </button>
    <span
      :if={@ai?}
      class="badge badge-ghost h-8 px-3 text-sm gap-1 whitespace-nowrap max-sm:hidden"
      title={gettext("What AI agents reported on this project")}
    >
      <.icon name="hero-cpu-chip" class="w-3 h-3" />
      <span :if={@ledger_totals.ai_minutes > 0}>{format_minutes(@ledger_totals.ai_minutes)}</span>
      <span :if={@ledger_totals.tokens > 0}>{format_tokens(@ledger_totals.tokens)}</span>
      <span :if={@ledger_totals.cost_cents > 0} class="opacity-70">({format_cents(@ledger_totals.cost_cents)})</span>
    </span>
    """
  end

  defp project_time?(assigns),
    do:
      assigns.fx[:ledger] == true and assigns.fx[:project_time] == true and
        assigns[:ledger_totals] != nil

  defp schedule_mark(%{mark: :overdue, delta_label: delta}),
    do: {"badge-error", "hero-exclamation-triangle", gettext("%{delta} overdue", delta: delta)}

  defp schedule_mark(%{mark: :ahead, delta_label: delta}),
    do: {"badge-success", "hero-arrow-trending-up", gettext("%{delta} ahead", delta: delta)}

  defp schedule_mark(%{mark: :behind, delta_label: delta}),
    do: {"badge-error", "hero-arrow-trending-down", gettext("%{delta} behind", delta: delta)}

  # How a running project stands against its plan. Ongoing work has none.
  defp plan_mark(project, fx, schedule) do
    if fx[:lifecycle] == true and project.started_at != nil and is_nil(project.completed_at) and
         not Project.ongoing?(project) and schedule != nil and schedule.mark != nil,
       do: schedule_mark(schedule)
  end

  attr(:mark, :any, required: true)
  attr(:class, :string, default: nil)
  attr(:rest, :global)

  defp mark_badge(%{mark: {color, icon, text}} = assigns) do
    assigns = assign(assigns, color: color, icon: icon, text: text)

    ~H"""
    <span class={["badge h-8 px-3 text-sm gap-1", @color, @class]} {@rest}>
      <.icon name={@icon} class="w-3 h-3 shrink-0" />
      <span class="truncate">{@text}</span>
    </span>
    """
  end

  attr(:class, :string, default: nil)
  attr(:rest, :global)

  defp archived_badge(assigns) do
    ~H"""
    <span class={["badge badge-ghost badge-sm gap-1 shrink-0", @class]} {@rest}>
      <.icon name="hero-archive-box" class="w-3.5 h-3.5" /> {gettext("Archived")}
    </span>
    """
  end

  # The forecast has the colour of the mark, and none without one.
  defp forecast_color(%{mark: nil}), do: nil
  defp forecast_color(%{mark: :ahead}), do: "text-success"
  defp forecast_color(_schedule), do: "text-error"

  attr(:project, :map, required: true)
  attr(:embedded, :boolean, default: false, doc: "inside a host page, not the project's own page")

  # The link out (V26), as the project's Settings → Header says (the boss,
  # 2026-11-02): shown always, never, or — the default — only on the
  # project's own page, since inside a host page it points where the reader
  # already is; with the external-link icon, a back or left arrow to match
  # the host's own button, or none; in a new tab, or here — a path on this
  # site then navigates without a reload, like the host's tab does.
  defp project_link(%{project: %{external_url: url}} = assigns)
       when is_binary(url) and url != "" do
    assigns = link_assigns(assigns)

    ~H"""
    <%= if @shown? and (@local? or @web?) do %>
      <.link
        :if={@here? and @local?}
        navigate={@url}
        class="btn btn-sm btn-outline gap-1 max-sm:hidden"
        data-project-link
      >
        <.link_icon icon={@icon} before />{@label}<.link_icon icon={@icon} />
      </.link>
      <a
        :if={not (@here? and @local?)}
        href={@url}
        target={if not @here?, do: "_blank"}
        rel={if not @here?, do: "noopener noreferrer"}
        class="btn btn-sm btn-outline gap-1 max-sm:hidden"
        data-project-link
      >
        <.link_icon icon={@icon} before />{@label}<.link_icon icon={@icon} />
      </a>
    <% end %>
    """
  end

  defp project_link(assigns), do: ~H""

  # The same way out in the header's menu, for a phone.
  defp project_link_item(%{project: %{external_url: url}} = assigns)
       when is_binary(url) and url != "" do
    assigns = link_assigns(assigns)

    ~H"""
    <.table_row_menu_link
      :if={@shown? and @here? and @local?}
      navigate={@url}
      icon="hero-arrow-left"
      label={@label}
    />
    <.table_row_menu_link
      :if={@shown? and not (@here? and @local?) and (@local? or @web?)}
      href={@url}
      target={if not @here?, do: "_blank"}
      rel={if not @here?, do: "noopener noreferrer"}
      icon="hero-arrow-top-right-on-square"
      label={@label}
    />
    """
  end

  defp project_link_item(assigns), do: ~H""

  defp link_assigns(%{project: %{external_url: url}} = assigns) do
    header = Project.header(assigns.project)

    # Read again, not trusted from the row: only a path on this site or a
    # web address is ever an href (a row written before the changeset
    # checked, or by hand, renders no button).
    assign(assigns,
      url: url,
      local?: Routes.local_path?(url),
      web?:
        match?(
          %URI{scheme: s, host: h} when s in ["http", "https"] and h not in [nil, ""],
          URI.parse(url)
        ),
      label: present_or(assigns.project.external_label, gettext("Open link")),
      shown?:
        case header["link_show"] do
          "always" -> true
          "never" -> false
          _auto -> not assigns.embedded
        end,
      here?: header["link_target"] == "here",
      icon: header["link_icon"]
    )
  end

  attr(:icon, :string, required: true)
  attr(:before, :boolean, default: false)

  # The arrows that point back sit before the label, the external-link icon
  # after it. The external-link icon is drawn 1px higher: its arrow is thin,
  # so on the text's centre it reads low (the boss, 2026-11-02).
  defp link_icon(%{icon: "back", before: true} = assigns),
    do: ~H|<.icon name="hero-arrow-up-left" class="w-4 h-4 shrink-0" />|

  defp link_icon(%{icon: "left", before: true} = assigns),
    do: ~H|<.icon name="hero-arrow-left" class="w-4 h-4 shrink-0" />|

  defp link_icon(%{icon: "external", before: false} = assigns),
    do:
      ~H|<.icon name="hero-arrow-top-right-on-square" class="w-4 h-4 shrink-0 -translate-y-px" />|

  defp link_icon(assigns), do: ~H""

  defp present_or(text, fallback) do
    case is_binary(text) && String.trim(text) do
      t when is_binary(t) and t != "" -> t
      _ -> fallback
    end
  end

  # On a phone a strip of tabs is one line that scrolls sideways.
  defp one_line_tabs,
    do:
      "max-sm:flex-nowrap max-sm:overflow-x-auto max-sm:overflow-y-hidden [scrollbar-width:none] " <>
        "max-sm:[&_.tab]:shrink-0 max-sm:[&_.tab]:whitespace-nowrap max-sm:[&_.tab]:flex-nowrap max-sm:[&_.tab]:min-h-11"

  # Does the standalone page's header have anything to show? Badges
  # (Completed / Archived / the read-only status fallback) or a
  # description. Without any, the header renders nothing at all rather
  # than an empty box above the tabs.
  defp header_face?(assigns, desc) do
    not is_nil(desc) or not is_nil(assigns.project.completed_at) or
      not is_nil(assigns.project.archived_at) or
      (assigns.statuses_available and not workflow_select?(assigns))
  end

  # ── Priority display (Phase C) ───────────────────────────────────

  defp priority_class("urgent"), do: "badge-error"
  defp priority_class("high"), do: "badge-warning"
  defp priority_class("low"), do: "badge-ghost"
  defp priority_class(_), do: "badge-ghost"

  defp priority_label("urgent"), do: gettext("Urgent")
  defp priority_label("high"), do: gettext("High")
  defp priority_label("low"), do: gettext("Low")
  defp priority_label(other), do: other

  defp invoice_error(:billing_unavailable),
    do: gettext("The Billing module isn't available on this site.")

  defp invoice_error(:extension_disabled),
    do: gettext("Enable the Customer billing extension for this project first.")

  defp invoice_error(:no_rate),
    do: gettext("Set the hourly rate in the Customer billing extension's settings.")

  defp invoice_error(:no_profile),
    do: gettext("Link a billing profile in the Customer billing extension's settings.")

  defp invoice_error(:profile_not_found),
    do: gettext("The linked billing profile no longer exists.")

  defp invoice_error(:nothing_to_bill),
    do: gettext("No uninvoiced billable time to bill.")

  defp invoice_error(_), do: gettext("Could not create the draft invoice.")

  defp release_error(:trashed),
    do: gettext("The invoice is in Billing's trash. Restore it there, then void it.")

  defp release_error(:open), do: gettext("The invoice is not void. Void it in Billing first.")

  defp release_error(:billing_unavailable),
    do: gettext("Billing could not be asked about the invoice, so nothing was changed.")

  defp release_error(:nothing_to_release), do: gettext("Those hours were already given back.")
  defp release_error(_), do: gettext("Could not give the hours back.")

  # One line per invoice: the refs' figures and Billing's word on it.
  defp invoice_rows(project) do
    project.uuid
    |> Invoicing.invoices()
    |> Enum.map(fn row ->
      state =
        case Invoicing.invoice_state(row.invoice_uuid) do
          {:ok, state} -> state
          {:error, _} -> :unknown
        end

      Map.merge(row, %{
        state: state,
        releasable?: state != :unknown and match?({:ok, _}, Invoicing.releasable(state))
      })
    end)
  end

  defp invoice_state_label(:missing), do: gettext("Not found in Billing")
  defp invoice_state_label(:unknown), do: gettext("Billing unavailable")
  defp invoice_state_label(%{trashed?: true}), do: gettext("In Billing's trash")
  defp invoice_state_label(%{status: "draft"}), do: gettext("Draft")
  defp invoice_state_label(%{status: "sent"}), do: gettext("Sent")
  defp invoice_state_label(%{status: "overdue"}), do: gettext("Overdue")
  defp invoice_state_label(%{status: "paid"}), do: gettext("Paid")
  defp invoice_state_label(%{status: "void"}), do: gettext("Void")
  defp invoice_state_label(%{status: other}), do: other

  defp invoice_hint(:missing),
    do: gettext("Billing has no such invoice. Its hours can be given back.")

  defp invoice_hint(:unknown), do: gettext("Billing could not be asked. Try again later.")

  defp invoice_hint(%{trashed?: true}),
    do: gettext("Restore it in Billing, then void it: voiding gives its hours back.")

  defp invoice_hint(%{status: "void"}),
    do: gettext("Void. Its hours can be billed again.")

  defp invoice_hint(_),
    do: gettext("Its hours stay invoiced. Void it in Billing to give them back.")

  defp invoice_title(%{state: %{number: number}}) when is_binary(number) and number != "",
    do: number

  defp invoice_title(row), do: gettext("Invoice %{id}", id: String.slice(row.invoice_uuid, 0, 8))

  defp billing_invoice_path(uuid) do
    paths = Module.concat(Invoicing.billing_module(), Paths)

    if Code.ensure_loaded?(paths) and function_exported?(paths, :invoice_detail, 1) do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(paths, :invoice_detail, [uuid])
    end
  rescue
    _ -> nil
  end

  # This project moved: its trail and its place changed, so the page is
  # opened afresh (an embed just reloads its plan). A sub-project moved
  # out of this one: its row is gone.
  defp after_project_move(socket, %{project: %{uuid: uuid}}) do
    if uuid == socket.assigns.project.uuid and socket.assigns[:embed_mode] != :emit do
      push_navigate(socket, to: Paths.project(uuid))
    else
      socket |> sync_project_completion() |> load_assignments()
    end
  end

  defp locked_reason(nil), do: nil
  defp locked_reason(%Project{} = project), do: MoveLock.reason(project)

  defp convert(socket, %Assignment{} = a, way) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    actor = Activity.actor_uuid(socket)
    label = Assignment.label(a, L10n.current_content_lang())

    action =
      if way == :to_subproject,
        do: "projects.assignment_made_subproject",
        else: "projects.assignment_made_task"

    # The audit row names the task in its primary language (audit trails
    # are locale-agnostic); the flash uses the viewer's.
    meta = %{"task" => Assignment.label(a), "project_uuid" => a.project_uuid}

    result =
      if conversion_allowed?(scope, a, way) do
        if way == :to_subproject,
          do: TaskConversion.to_subproject(a, actor_uuid: actor),
          else: TaskConversion.to_task(a, actor_uuid: actor)
      else
        {:error, :forbidden}
      end

    case result do
      {:ok, %{project: child, moved: moved}} ->
        Activity.log(action,
          actor_uuid: actor,
          resource_type: "assignment",
          resource_uuid: a.uuid,
          metadata: Map.merge(meta, %{"child_project_uuid" => child.uuid, "moved" => moved})
        )

        {:noreply,
         socket
         |> put_flash(:info, convert_done(way, label))
         |> sync_project_completion()
         |> load_assignments()}

      {:error, reason} ->
        Activity.log_failed(action,
          actor_uuid: actor,
          resource_type: "assignment",
          resource_uuid: a.uuid,
          metadata: meta
        )

        {:noreply, put_flash(socket, :error, convert_error(reason))}
    end
  end

  # Asked of the project the row sits in — a task of an expanded
  # sub-project is converted there, not on this page's project. A task made
  # a sub-project needs the rights to edit and to add tasks there. A
  # sub-project made a task again needs the right to edit tasks in BOTH the
  # project the row sits in and the sub-project (Max, 2026-10-31: "Go with
  # B"): its tasks move into the list, and archiving it is part of the
  # conversion under that rule, not the owner-level archive right.
  defp conversion_allowed?(scope, %Assignment{} = a, :to_subproject) do
    case Projects.get_project(a.project_uuid) do
      %Project{} = home ->
        Authz.can?(scope, home, :edit_tasks) and Authz.can?(scope, home, :create_tasks)

      nil ->
        false
    end
  end

  defp conversion_allowed?(scope, %Assignment{} = a, :to_task) do
    with %Project{} = home <- Projects.get_project(a.project_uuid),
         %Project{} = child <- Projects.get_project(a.child_project_uuid) do
      Authz.can?(scope, home, :edit_tasks) and Authz.can?(scope, child, :edit_tasks)
    else
      _ -> false
    end
  end

  defp convert_done(:to_subproject, label),
    do: gettext("“%{task}” is a sub-project now.", task: label)

  defp convert_done(:to_task, label),
    do: gettext("“%{task}” is a task now; its project is archived.", task: label)

  defp convert_error(:forbidden), do: gettext("You do not have permission to do that.")

  defp convert_error(:has_subprojects),
    do: gettext("It holds sub-projects of its own, which cannot sit under a task.")

  defp convert_error(:subtask),
    do: gettext("A subtask cannot become a sub-project. Move it to the top of the list first.")

  defp convert_error(:too_deep),
    do: gettext("There is no room for another level of sub-projects.")

  defp convert_error(:has_checks),
    do:
      gettext("A task with conditions cannot become a sub-project. Remove its conditions first.")

  defp convert_error(_), do: gettext("Could not change it.")

  defp detach_subproject(socket, child_uuid) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    case child_uuid |> Projects.get_project() |> detach_move(scope, socket) do
      {:ok, _} ->
        Activity.log("projects.subproject_detached",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: child_uuid,
          metadata: %{"parent_project_uuid" => socket.assigns.project.uuid}
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Sub-project is now a standalone project."))
         |> sync_project_completion()
         |> load_assignments()}

      {:locked, reason} ->
        {:noreply, put_flash(socket, :error, reason)}

      :forbidden ->
        {:noreply,
         put_flash(socket, :error, gettext("You don't have permission to do that here."))}

      {:error, _} ->
        Activity.log_failed("projects.subproject_detached",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "project",
          resource_uuid: child_uuid,
          metadata: %{"parent_project_uuid" => socket.assigns.project.uuid}
        )

        {:noreply, put_flash(socket, :error, gettext("Could not detach the sub-project."))}
    end
  end

  defp detach_move(%Project{} = child, scope, socket) do
    case ProjectMove.run(child, :top, scope, actor_uuid: Activity.actor_uuid(socket)) do
      {:error, {:locked, reason}} -> {:locked, reason}
      {:error, :forbidden} -> :forbidden
      other -> other
    end
  end

  defp detach_move(_child, _scope, _socket), do: {:error, :not_found}

  # ── Work-ledger helpers (Step 10) ────────────────────────────────

  defp do_save_work_entry(socket, params, record) do
    # Attribute to the project that OWNS the assignment: an expanded
    # sub-project child task belongs to the CHILD project, not the parent
    # page it was logged from (panel round, Grok). No record = the viewed
    # project itself.
    target_project_uuid = if record, do: record.project_uuid, else: socket.assigns.project.uuid

    with {:ok, minutes} <- parse_total_minutes(params),
         {:ok, times} <- work_entry_times(params["date"]) do
      target_project_uuid
      |> Ledger.log_time(
        minutes,
        [
          assignment_uuid: record && record.uuid,
          note: blank_to_nil(params["note"]),
          # Off, nothing is marked billable — whatever a stale form sends.
          billable: socket.assigns.fx[:billable] == true and params["billable"] in ["true", "on"],
          actor_uuid: Activity.actor_uuid(socket)
        ] ++ times
      )
      |> case do
        {:ok, _entry} ->
          {:noreply,
           socket
           |> assign(log_time_open: false, log_time_uuid: nil)
           |> load_ledger()
           |> put_flash(:info, gettext("Time logged."))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not log the time."))}
      end
    else
      {:error, :future} ->
        {:noreply, put_flash(socket, :error, gettext("The day cannot be in the future."))}

      {:error, :date} ->
        {:noreply, put_flash(socket, :error, gettext("Pick the day the work was done."))}

      :error ->
        {:noreply, put_flash(socket, :error, gettext("Enter a positive amount of time."))}
    end
  end

  # The day the work was done (the modal's date, the viewer's own calendar).
  # Today — or a form without the field — is "now", as before; an earlier day
  # is stamped at that day's noon in the viewer's zone, the Hours page's rule
  # for an entry with a day only, so it lands on the day meant.
  defp work_entry_times(value) when value in [nil, ""], do: {:ok, []}

  defp work_entry_times(value) when is_binary(value) do
    today = L10n.local_date(DateTime.utc_now())

    with {:ok, date} <- Date.from_iso8601(value),
         :ok <- not_future(date, today) do
      if date == today, do: {:ok, []}, else: noon_of(date)
    else
      {:error, :future} -> {:error, :future}
      _ -> {:error, :date}
    end
  end

  defp work_entry_times(_value), do: {:error, :date}

  defp not_future(date, today),
    do: if(Date.compare(date, today) == :gt, do: {:error, :future}, else: :ok)

  defp noon_of(date) do
    case L10n.from_wall(NaiveDateTime.new!(date, ~T[12:00:00])) do
      %DateTime{} = noon -> {:ok, [ended_at: DateTime.truncate(noon, :second)]}
      _ -> {:error, :date}
    end
  end

  # The number and unit (`DurationInput`) -> whole minutes.
  defp parse_total_minutes(params), do: DurationInput.to_minutes(params["duration"])

  defp blank_to_nil(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  # The figures as the Hours page writes them (`ListUI`).
  defp format_minutes(m), do: ListUi.format_minutes(m)
  defp format_tokens(t), do: ListUi.format_tokens(t)
  defp format_cents(cents), do: ListUi.format_cents(cents)

  # Modal subtitle: the targeted task's title, or nil for a project-level
  # entry. Searches the same displayed set `scoped_assignment/2` accepts.
  defp log_time_task_label(assigns) do
    case assigns.log_time_uuid do
      nil ->
        nil

      uuid ->
        (assigns.assignments ++
           (assigns.subproject_child_tasks |> Map.values() |> List.flatten()))
        |> Enum.find(&(&1.uuid == uuid))
        |> case do
          nil -> nil
          a -> TaskSchema.localized_title(a.task, L10n.current_content_lang())
        end
    end
  end

  defp format_duration(a) do
    dur = a.estimated_duration
    unit = a.estimated_duration_unit

    if dur && unit do
      TaskSchema.format_duration(dur, unit)
    else
      TaskSchema.format_duration(a.task.estimated_duration, a.task.estimated_duration_unit)
    end
  end

  defp duration_unit_options do
    [
      {gettext("Minutes"), "minutes"},
      {gettext("Hours"), "hours"},
      {gettext("Days"), "days"},
      {gettext("Weeks"), "weeks"},
      {gettext("Fortnights"), "fortnights"},
      {gettext("Months"), "months"},
      {gettext("Years"), "years"}
    ]
  end

  # ── Render ──────────────────────────────────────────────────────

  @impl true
  def render(%{refused?: true} = assigns), do: WebHelpers.refused_frame(assigns)

  def render(assigns) do
    ~H"""
    <div
      id={"project-page-#{@project.uuid}"}
      class={[@wrapper_class, WebHelpers.phone_width()]}
      phx-hook="PkpTabStay"
      data-tab={@active_tab}
    >
      <%!-- Header. The standalone admin page drops the back-link + h1 row —
           the site breadcrumb carries "Templates|Projects / <name>" (and the
           way back) and, beside it, the status picker + ⋮ (`page_toolbar`).
           What is left here is the project's face: the lifecycle badges and
           the description — and when it has neither, nothing: the tabs start
           right under the site header. Embedded mounts have no admin
           breadcrumb, so they keep the full original header. --%>
      <% desc = Project.localized_description(@project, L10n.current_content_lang()) %>
      <%!-- No "← Projects" line above an embed's title (the boss,
           2026-10-30): on the host's page (an order) it was one word on a
           row of its own, and the module's list is not where that page
           leads. --%>
      <%!-- An embed has no app layout to draw a flash: what was refused, and
           what became of a Done, is said on the page, in sight wherever the
           list is scrolled (a held Done answers seconds later). --%>
      <div
        :if={not @router_mounted? and Phoenix.Flash.get(@flash, :error)}
        id={"project-flash-#{@project.uuid}"}
        class="alert alert-error text-sm cursor-pointer sticky top-2 max-sm:top-[var(--pkp-sticky-top,4.5rem)] z-30"
        phx-click="lv:clear-flash"
        phx-value-key="error"
        role="alert"
      >
        {Phoenix.Flash.get(@flash, :error)}
      </div>
      <div
        :if={not @router_mounted? and @said != nil and Phoenix.Flash.get(@flash, :info) == @said}
        id={"project-said-#{@project.uuid}"}
        class="alert alert-info text-sm cursor-pointer sticky top-2 max-sm:top-[var(--pkp-sticky-top,4.5rem)] z-30 [overflow-wrap:anywhere]"
        phx-click="lv:clear-flash"
        phx-value-key="info"
        role="status"
      >
        {@said}
      </div>
      <% mark = not @is_template && plan_mark(@project, @fx, @schedule) %>
      <div
        :if={not @router_mounted? or header_face?(assigns, desc) or mark}
        class={@router_mounted? and not header_face?(assigns, desc) && "sm:hidden"}
      >
        <div class="flex flex-col gap-2">
          <%!-- Title (embeds only) + lifecycle/status badges. Min-width: 0
               lets the h1 truncate instead of pushing siblings around. --%>
          <%!-- One line, centred: the name, then the key, the link, the
               status picker and ⋮ (an embed has no site header for
               those), then the lifecycle badges. --%>
          <div class="flex flex-wrap items-center gap-2 min-w-0">
            <%= if not @router_mounted? do %>
              <h1 class="text-2xl font-bold break-words min-w-0 max-sm:text-lg max-sm:w-full max-sm:truncate">
                {Project.localized_name(@project, L10n.current_content_lang())}
              </h1>
              <span :if={@is_template} class="badge badge-info badge-sm">{gettext("Template")}</span>
            <% end %>
            <%!-- On a phone the key and the controls are one line under the
                 name, the menu at its end. --%>
            <div
              id={"project-head-#{@project.uuid}"}
              class="contents max-sm:flex max-sm:flex-nowrap max-sm:items-center max-sm:gap-2 max-sm:w-full max-sm:min-w-0"
            >
            <%!-- Archived is part of the name's line, not a row after the
                 controls (the walk-through, 2026-10-31). --%>
            <.archived_badge :if={@project.archived_at} class="max-sm:hidden" data-archived />
            <%= if not @router_mounted? do %>
              {header_toolbar(assigns)}
            <% end %>
            </div>
            <%!-- A phone's first line has the key and the menu on it always;
                 how the project stands is said under them. --%>
            <div
              id={"project-stands-#{@project.uuid}"}
              class={[
                "contents max-sm:flex max-sm:items-center max-sm:gap-2 max-sm:w-full max-sm:min-w-0 max-sm:[&:not(:has(*))]:hidden",
                # One line with a mark, which is cut where it does not fit.
                !mark && "max-sm:flex-wrap"
              ]}
            >
            <.mark_badge
              :if={mark}
              id={"project-mark-#{@project.uuid}"}
              mark={mark}
              class="sm:hidden max-w-full min-w-0"
              title={elem(mark, 2)}
            />
            <.archived_badge :if={@project.archived_at} class="sm:hidden" />
            <%= if @project.completed_at do %>
              <span class="badge badge-success badge-sm gap-1 shrink-0">
                <.icon name="hero-check-circle" class="w-3.5 h-3.5" /> {gettext("Completed")}
              </span>
            <% end %>
            <%!-- Ongoing work never completes on its own: every task done
                 is "all caught up", said here. That it IS ongoing is not
                 said on the page at all — it is the project's status on
                 the list, and nothing here depends on it (Max, 2026-10-13:
                 "no reason for Ongoing to take up a whole row"). --%>
            <span
              :if={Project.ongoing?(@project) and is_nil(@project.completed_at) and @total_tasks > 0 and @done_tasks == @total_tasks}
              class="badge badge-success badge-outline badge-sm gap-1 shrink-0"
            >
              <.icon name="hero-check" class="w-3.5 h-3.5" /> {gettext("All caught up")}
            </span>
            <%!-- User-defined workflow status (entities-backed), alongside
                 the computed lifecycle badges above — but ONLY when the
                 action row's status select is not there to show it: the
                 same "In Progress" twice, as a badge and as the select's
                 value, was the header's one visible defect (Max,
                 2026-09-05). The select is the control; the badge is the
                 read-only fallback (no list, or the statuses flag off). --%>
            <.workflow_status_badge
              :if={@statuses_available and not workflow_select?(assigns)}
              status={@current_status}
            />
            </div>
          </div>
          <%!-- Description sits directly under the title (embeds) or the
               badges — the project's subtitle. --%>
          <.rich_text
            :if={desc}
            text={desc}
            scope={@phoenix_kit_current_scope}
            holder={@project}
            class="text-sm text-base-content/60 max-sm:line-clamp-2"
          />
        </div>
      </div>



      <%!-- Access-request dialog: opened by a redacted mention anywhere on
           this page. Renders nothing until one is clicked. --%>
      <.access_request_dialog request={assigns[:pk_access_request]} />

      <%!-- Review queue. A stranger's submission is a request, not work —
           so the decision happens here, in one place, with the text and the
           images the person actually sent. Accepting is what turns it into
           a task; until then it is in no list, no board and no count. --%>
      <.modal :if={@review_open? and @pending_reviews != []} show on_close="close_review" id={"project-review-#{@project.uuid}"} max_width="2xl">
        <:title>{gettext("Submissions to review")}</:title>
            <p class="text-sm text-base-content/70 mt-1">
              {gettext("Sent from the public board. Accepting adds it to the project; rejecting keeps a record and shows nobody.")}
            </p>

            <div class="flex flex-col gap-2 mt-4">
              <div
                :for={a <- @pending_reviews}
                class={[
                  "rounded-box border transition-colors",
                  if(@review_selected == a.uuid,
                    do: "border-info bg-base-200",
                    else: "border-base-200"
                  )
                ]}
              >
                <%!-- The whole header is the toggle. A submission is mostly
                     unreadable at a glance — the title is a stranger's one
                     line and the substance is underneath it — so opening one
                     has to be the cheapest thing on this dialog. --%>
                <div class="flex items-start justify-between gap-3 p-3">
                  <button
                    type="button"
                    phx-click="select_review"
                    phx-value-uuid={a.uuid}
                    class="flex items-start gap-2 min-w-0 text-left flex-1 cursor-pointer"
                    aria-expanded={to_string(@review_selected == a.uuid)}
                  >
                    <.icon
                      name={
                        if(@review_selected == a.uuid,
                          do: "hero-chevron-down",
                          else: "hero-chevron-right"
                        )
                      }
                      class="w-4 h-4 mt-0.5 shrink-0 opacity-60"
                    />
                    <span class="min-w-0">
                      <span class="font-medium break-words block">
                        {TaskSchema.localized_title(a.task, L10n.current_content_lang())}
                      </span>
                      <span class="text-xs opacity-60 flex items-center gap-2">
                        <.time_ago datetime={a.inserted_at} />
                        <span :if={review_detail(@review_details, a.uuid).images != []} class="flex items-center gap-1">
                          <.icon name="hero-photo" class="w-3 h-3" />
                          {length(review_detail(@review_details, a.uuid).images)}
                        </span>
                      </span>
                    </span>
                  </button>

                  <div class="flex items-center gap-2 shrink-0">
                    <button
                      type="button"
                      phx-click="review_submission"
                      phx-value-uuid={a.uuid}
                      phx-value-decision="accepted"
                      phx-disable-with={gettext("Accepting…")}
                      class="btn btn-success btn-xs"
                    >
                      <.icon name="hero-check" class="w-3.5 h-3.5" /> {gettext("Accept")}
                    </button>
                    <button
                      type="button"
                      {ConfirmAction.ask("review_submission",
                        uuid: a.uuid,
                        decision: "rejected",
                        title: gettext("Reject “%{title}”?", title: TaskSchema.localized_title(a.task, L10n.current_content_lang())),
                        confirm: gettext("Reject")
                      )}
                      class="btn btn-ghost btn-xs"
                    >
                      {gettext("Reject")}
                    </button>
                  </div>
                </div>

                <%!-- Everything the person actually sent. Rendered only for
                     the open one: the images are signed URLs, and drawing
                     every submission's attachments to decide on one of them
                     is bandwidth nobody asked for. --%>
                <div :if={@review_selected == a.uuid} class="px-3 pb-3 flex flex-col gap-3">
                  <p
                    :if={a.description not in [nil, ""]}
                    class="text-sm whitespace-pre-wrap break-words opacity-80"
                  >
                    {a.description}
                  </p>
                  <p :if={a.description in [nil, ""]} class="text-sm italic opacity-50">
                    {gettext("No description was given.")}
                  </p>

                  <div :if={review_detail(@review_details, a.uuid).images != []} class="flex flex-wrap gap-2">
                    <a
                      :for={image <- review_detail(@review_details, a.uuid).images}
                      href={image.url}
                      target="_blank"
                      rel="noopener noreferrer nofollow"
                      title={gettext("Open full size")}
                    >
                      <img
                        src={image.url}
                        alt={gettext("Submitted attachment")}
                        loading="lazy"
                        class="h-32 w-32 rounded-lg border border-base-300 object-cover hover:opacity-90"
                      />
                    </a>
                  </div>

                  <%!-- Only say "anonymous" when it is true. The portal
                       takes submissions from signed-in people too, and
                       telling a reviewer that a colleague's report came
                       from nobody is worse than saying nothing. --%>
                  <p class="text-xs opacity-50">
                    <%= case review_detail(@review_details, a.uuid).submitted_by do %>
                      <% nil -> %>
                        {gettext("Sent anonymously from the public board. Images are re-encoded on arrival.")}
                      <% name -> %>
                        {gettext("Sent from the public board by %{name}. Images are re-encoded on arrival.",
                          name: name
                        )}
                    <% end %>
                  </p>
                </div>
              </div>
            </div>

            <div class="modal-action">
              <button type="button" phx-click="close_review" class="btn btn-ghost btn-sm">
                {gettext("Close")}
              </button>
            </div>
      </.modal>

      <%!-- The templates to insert as a block (`Web.InsertBlock`). --%>
      <InsertBlock.window :if={@insert_block} id={insert_window_id(assigns)} state={@insert_block} />

      <%!-- Health modal --%>
      <.modal :if={@health_modal_open} show on_close="close_health_modal" id={"project-health-#{@project.uuid}"} max_width="md" close_guard={:input}>
        <:title>{gettext("Project health")}</:title>
            <p class="text-sm text-base-content/70 mt-1">
              {gettext("Your judgment, not a computed number — how does this project feel right now?")}
            </p>
            <form id={"health-form-#{@project.uuid}"} phx-submit="save_health" class="flex flex-col gap-3 mt-4">
              <div class="flex flex-col gap-2">
                <label
                  :for={status <- Health.statuses()}
                  class="flex items-center gap-3 cursor-pointer rounded-lg border border-base-200 px-3 py-2 hover:bg-base-200"
                >
                  <input
                    type="radio"
                    name="status"
                    value={status}
                    checked={@health && @health["status"] == status}
                    class="radio radio-primary radio-sm"
                    required
                  />
                  <span class="text-sm font-medium">{health_label(status)}</span>
                </label>
              </div>
              <.textarea
                id={"health-note-#{@project.uuid}"}
                name="note"
                value={@health && @health["note"]}
                label={gettext("Note")}
                rows="2"
                class="textarea-sm"
                placeholder={gettext("What's behind this call?")}
              />
              <div class="modal-action">
                <button type="button" phx-click="close_health_modal" class="btn btn-ghost btn-sm">
                  {gettext("Cancel")}
                </button>
                <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-primary btn-sm">
                  {gettext("Save")}
                </button>
              </div>
            </form>
      </.modal>

      <%!-- Invoices (D11): the drafts "Invoice effort" made from this
           project, what Billing says of each, and "Release hours" for one
           Billing voided (or has no record of). A draft in Billing's trash
           is restored and voided there first: trash can be undone. --%>
      <.modal :if={@invoices_open and @fx.ledger} show on_close="close_invoices" id={"project-invoices-#{@project.uuid}"} max_width="lg">
        <:title>{gettext("Invoices")}</:title>
        <p class="text-sm text-base-content/70 mt-1">
          {gettext("Drafts made from this project's billable time. Hours on an invoice stay locked until the invoice is voided in Billing.")}
        </p>
        <p :if={@invoices_rows == []} class="text-sm text-base-content/60 mt-4">
          {gettext("No hours of this project are on an invoice.")}
        </p>
        <ul :if={@invoices_rows != []} class="flex flex-col gap-2 mt-4">
          <li
            :for={row <- @invoices_rows}
            id={"project-invoice-#{@project.uuid}-#{row.invoice_uuid}"}
            class="rounded-lg border border-base-200 px-3 py-2"
          >
            <div class="flex flex-wrap items-center gap-2">
              <%= if path = billing_invoice_path(row.invoice_uuid) do %>
                <.link navigate={path} class="link link-hover font-medium">{invoice_title(row)}</.link>
              <% else %>
                <span class="font-medium">{invoice_title(row)}</span>
              <% end %>
              <span class="badge badge-ghost badge-sm">{invoice_state_label(row.state)}</span>
              <span class="text-sm text-base-content/70 tabular-nums ml-auto">
                {HoursFormat.duration(row.minutes)} ·
                {ngettext("1 entry", "%{count} entries", row.entries)}
              </span>
            </div>
            <p class="text-xs text-base-content/60 mt-1">{invoice_hint(row.state)}</p>
            <div :if={row.releasable? and @invoice_confirm != row.invoice_uuid} class="mt-2">
              <button
                type="button"
                phx-click="ask_release_invoice"
                phx-value-invoice={row.invoice_uuid}
                class="btn btn-outline btn-xs"
              >
                {gettext("Release hours")}
              </button>
            </div>
            <div :if={row.releasable? and @invoice_confirm == row.invoice_uuid} role="alert" class="alert alert-warning alert-soft mt-2 flex flex-col items-start gap-2">
              <p class="text-sm">
                {gettext("Its hours become billable and editable again, and the next “Invoice effort” bills them. Use this when the work should be billed again.")}
              </p>
              <div class="flex gap-2">
                <button type="button" phx-click="cancel_release_invoice" class="btn btn-ghost btn-xs">
                  {gettext("Cancel")}
                </button>
                <button
                  type="button"
                  phx-click="release_invoice_hours"
                  phx-value-invoice={row.invoice_uuid}
                  phx-disable-with={gettext("Saving…")}
                  class="btn btn-warning btn-xs"
                >
                  {gettext("Release hours")}
                </button>
              </div>
            </div>
          </li>
        </ul>
        <div class="modal-action">
          <button type="button" phx-click="close_invoices" class="btn btn-ghost btn-sm">
            {gettext("Close")}
          </button>
        </div>
      </.modal>

      <%!-- Log-time modal (Step 10). Render-gated on the same flag the
           events check; @log_time_uuid scopes the entry to a task. --%>
      <.modal :if={@log_time_open and @fx.ledger} show on_close="close_log_time" id={"project-log-time-#{@project.uuid}"} max_width="sm" close_guard={:input}>
        <:title>{gettext("Log time")}</:title>
            <p class="text-sm text-base-content/70 mt-1">
              <%= if label = log_time_task_label(assigns) do %>
                {gettext("On task: %{task}", task: label)}
              <% else %>
                {gettext("On the project overall")}
              <% end %>
            </p>
            <form id={"work-entry-form-#{@project.uuid}"} phx-submit="save_work_entry" class="flex flex-col gap-3 mt-4">
              <.duration_input
                id={"log-time-duration-#{@project.uuid}"}
                name="duration"
                label={gettext("How long")}
                minutes={30}
                required
              />
              <%!-- The day the work was done: today unless changed, never
                   later (the viewer's own calendar). --%>
              <% today = L10n.local_date(DateTime.utc_now()) |> Date.to_iso8601() %>
              <.input
                id={"log-time-date-#{@project.uuid}"}
                type="date"
                name="date"
                value={today}
                max={today}
                label={gettext("Day")}
                class="input-sm"
                required
              />
              <.input
                id={"log-time-note-#{@project.uuid}"}
                name="note"
                value=""
                label={gettext("Note")}
                class="input-sm"
                placeholder={gettext("What was the time spent on?")}
              />
              <.checkbox
                :if={@fx.billable}
                id={"log-time-billable-#{@project.uuid}"}
                name="billable"
                label={gettext("Billable")}
                class="checkbox-primary checkbox-sm"
                wrapper_class="gap-2"
              />
              <div class="modal-action">
                <button type="button" phx-click="close_log_time" class="btn btn-ghost btn-sm">
                  {gettext("Cancel")}
                </button>
                <button
                  type="submit"
                  phx-disable-with={gettext("Logging…")}
                  class="btn btn-primary btn-sm"
                >
                  {gettext("Log time")}
                </button>
              </div>
            </form>
      </.modal>


      <%!-- ── The top-level tabs (the boss, 2026-09-05) ──
           Tasks holds everything about tasks; every enabled extension and
           Comments are its peers, so each can stand alone in an otherwise
           empty project (a class leader who only uses whiteboards). Files,
           Members, Activity, Modules stay in the ⋮ menu: project chrome,
           not places you live in. Templates get no strip (Tasks only).
           A hidden element carries the active tab's canonical address in
           `data-url` (present whether or not a strip shows — a lone Tasks
           tab still has /tasks/board); the PkpUrlMirror hook (core's
           PkUrlMirror keeping the drawer's ?task=) replaces the browser's
           URL with it on router mounts (`@tab_url_sync?`) so
           copy / reload / deep links land on the tab — an embed never
           touches its host's URL. --%>
      <% top_tab = top_tab_of(@active_tab) %>
      <% top_tabs =
        if(@fx.tasks, do: [%{id: "tasks", label: gettext("Tasks"), icon: "hero-clipboard-document-list"}], else: []) ++
          Enum.map(@ext_tabs, &%{id: &1.id, label: WebHelpers.translate_catalog(&1.label), icon: &1.icon}) ++
          if(@project_thread?,
            do: [
              %{
                id: "comments",
                label: gettext("Comments"),
                icon: "hero-chat-bubble-left-right",
                badge: if(@project_comment_count > 0, do: @project_comment_count)
              }
            ],
            else: []
          ) ++
          if(@all_comments?,
            do: [%{id: "all_comments", label: gettext("All comments"), icon: "hero-chat-bubble-bottom-center-text"}],
            else: []
          ) ++
          if(@is_template or not @fx.tasks,
            do: [],
            else: [%{id: "history", label: gettext("History"), icon: "hero-clock"}]
          ) %>
      <div
        :if={@tab_url_sync? and not @is_template}
        id={"project-url-#{@project.uuid}"}
        phx-hook="PkpUrlMirror"
        data-url={tab_url(@active_tab, @project, @ext_tabs)}
        class="hidden"
      >
      </div>
      <%!-- The tab icons 1px lower: centred on the capitals' height, they
           read high beside mostly-lowercase words (measured on tim-dev,
           the boss, 2026-11-02: "they aren't centered vertically"). --%>
      <div
        :if={not @is_template and length(top_tabs) > 1}
        id={"project-tabs-#{@project.uuid}"}
        class="[&_.tab>span:first-child]:translate-y-px"
      >
        <.nav_tabs active_tab={to_string(top_tab)} on_change="switch_tab" tabs={top_tabs} class={one_line_tabs()} />
      </div>

      <%!-- Nothing turned on at all: the one state where the page has no
           tab to show. Data is preserved — flipping anything on restores
           its tab. --%>
      <%= if top_tabs == [] do %>
        <.empty_state icon="hero-squares-plus" title={gettext("Nothing is turned on for this project yet.")}>
          <:cta>
            <.smart_link
              navigate={Paths.modules(@project.uuid)}
              emit={{PhoenixKitProjects.Web.ProjectModulesLive, %{"id" => @project.uuid}}}
              embed_mode={@embed_mode}
              popup={false}
              class="link link-primary text-sm"
            >
              {gettext("Manage this project's modules & features")}
            </.smart_link>
          </:cta>
        </.empty_state>
      <% end %>

      <%!-- A Done held where this view draws no row for it, on every tab of the
           project. In sight wherever a phone's page is scrolled: it is there
           for a few seconds. --%>
      <div
        id={"held-strips-#{@project.uuid}"}
        class="empty:hidden flex flex-col gap-2 max-sm:sticky max-sm:top-[var(--pkp-sticky-top,4.5rem)] max-sm:z-20"
      ><div
          :for={a <- held_elsewhere(assigns)}
          id={"held-elsewhere-#{dom(@project, a)}"}
          class="flex flex-wrap items-center gap-2 rounded-lg bg-base-200 px-3 py-2 text-sm min-w-0"
        >
          <span class="min-w-0 [overflow-wrap:anywhere]">{Assignment.label(a, L10n.current_content_lang())}</span>
          <.held_done a={a} id={"strip-held-#{dom(@project, a)}"} />
        </div></div>

      <%!-- ── The Tasks tab ──
           Everything task-derived lives here: the add actions, the lifecycle
           bar, health, the schedule / progress / effort card, and the task
           views behind their own, subordinate strip. A tasks-off project
           has no Tasks tab and none of this. --%>
      <div :if={@fx.tasks} class={["flex flex-col gap-4", top_tab != :tasks && "hidden"]}>

      <%!-- Everything above the list shares the list's column: centred, the
           list's width, and with the side panel open a spacer of the panel's
           width beside it, so the controls stay over the list (Max,
           2026-11-24: the list sat left with Add task at the far right). --%>
      <div
        id={"project-task-chrome-#{@project.uuid}"}
        class="mx-auto w-full max-w-6xl 2xl:max-w-none 2xl:flex 2xl:justify-center 2xl:items-start 2xl:gap-6"
      >
      <div id={"project-task-chrome-col-#{@project.uuid}"} class="min-w-0 flex-1 max-w-6xl flex flex-col gap-4">
      <%!-- The template bar: how to USE a template. A project's start,
           its "since" and how it stands against its plan sit on the header
           line (`header_progress/1`) instead of a full-width bar. --%>
      <div
        :if={@is_template}
        class="flex flex-wrap items-center gap-3 bg-base-200 rounded-lg px-4 py-3"
      >
        <.icon name="hero-document-duplicate" class="w-5 h-5 text-info" />
        <span class="text-sm">{gettext("This is a template — set up tasks, then create projects from it.")}</span>
        <div class="ml-auto flex flex-wrap items-center gap-2">
          <InsertBlock.insert_button
            :if={@fx.subprojects and @block_allowed?}
            id={insert_button_id(assigns)}
            class="btn btn-outline btn-xs gap-1 max-sm:min-h-11"
          />
          <.smart_link
            navigate={Paths.new_project() <> "?template=#{@project.uuid}"}
            emit={{PhoenixKitProjects.Web.ProjectFormLive, %{"live_action" => "new", "template" => @project.uuid}}}
            embed_mode={@embed_mode}
            class="btn btn-primary btn-xs max-sm:min-h-11"
          >
            <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Create project from this template")}
          </.smart_link>
        </div>
      </div>

      <%!-- Health strip — the hub's manual "Needle" (P2b): a human judgment
           with a note, never auto-computed. Click-through opens the modal. --%>
      <div
        :if={not @is_template and @health && @fx.lifecycle}
        class={["alert py-2 px-4", Health.color_class(@health["status"])]}
      >
        <.icon name="hero-heart" class="w-4 h-4" />
        <div class="flex flex-wrap items-baseline gap-2 min-w-0">
          <span class="font-medium text-sm">{health_label(@health["status"])}</span>
          <span :if={@health["note"]} class="text-sm opacity-80 truncate">{@health["note"]}</span>
        </div>
        <button
          :if={offer?(@rights, @project.uuid, :set_health)}
          type="button"
          class="btn btn-ghost btn-xs ml-auto"
          phx-click="open_health_modal"
        >
          {gettext("Update")}
        </button>
      </div>

      <%!-- Schedule summary + progress as ONE card: the progress bar is the
           card's bottom edge (a thin flush strip), so the two read as a unit. --%>
      <% show_schedule = @fx.scheduling and @project.started_at != nil and @schedule != nil %>
      <%!-- Ongoing work has no finish line, so no bar towards one (Max,
           2026-10-05); the start bar's badges say Ongoing / All caught up. --%>
      <%!-- The bar is the schedule row's bottom edge. On its own, with
           nothing done yet, it was a thin empty dark strip under the add
           buttons (the walk-through, 2026-10-31) — so alone it shows only
           once something is done. --%>
      <% show_progress =
        @fx.tasks and @total_tasks > 0 and not @is_template and not Project.ongoing?(@project) and
          (show_schedule or @done_tasks > 0) %>
      <%!-- Every block around the list carries an id: a block that appears
           (this one, with the first task) must be inserted, not matched
           against the next block by position — that rebuilt the typed list
           under the cursor and lost the line just begun. --%>
      <%= if show_schedule or show_progress do %>
        <div id={"project-summary-#{@project.uuid}"} class="bg-base-200/50 rounded-t-lg overflow-hidden">
          <%= if show_schedule do %>
            <%!-- One line on a phone: how much is left, and the forecast. --%>
            <div
              class="flex flex-wrap items-center gap-3 px-4 py-2 text-xs max-sm:flex-nowrap max-sm:gap-2 max-sm:px-3 max-sm:whitespace-nowrap"
              data-summary-line
            >
              <%= if @project.completed_at do %>
                <div class="flex items-center gap-2 max-sm:gap-1 min-w-0">
                  <.icon name="hero-check-circle" class="w-4 h-4 text-success" />
                  <span class="text-base-content/60">{gettext("Finished:")}</span>
                  <span class="font-medium">{L10n.format_datetime(@schedule.projected_end)}</span>
                </div>
              <% else %>
                <div class="flex items-center gap-2 max-sm:gap-1 min-w-0">
                  <.icon name="hero-clock" class="w-4 h-4 text-base-content/60" />
                  <span class="text-base-content/60 max-sm:sr-only">{gettext("Remaining:")}</span>
                  <span class="font-medium">{WorkAmount.text(@schedule.remaining, @project.counts_weekends)}</span>
                </div>
                <span class="text-base-content/40">·</span>
                <div class="flex items-center gap-2 max-sm:gap-1 min-w-0">
                  <.icon name="hero-arrow-trending-up" class={"w-4 h-4 #{forecast_color(@schedule) || "text-base-content/60"}"} />
                  <span class="text-base-content/60 max-sm:sr-only">{gettext("ETA:")}</span>
                  <span class={["font-medium min-w-0 truncate", forecast_color(@schedule)]}>
                    {L10n.format_datetime(@schedule.projected_end)}
                  </span>
                  <span class="text-base-content/40 max-sm:hidden">{gettext("at planned pace")}</span>
                </div>
              <% end %>
            </div>
          <% end %>
          <%!-- Progress bar — the card's bottom border (not for templates). --%>
          <div :if={show_progress} class="w-full bg-base-300 h-1.5" title={gettext("%{done}/%{total} done", done: @done_tasks, total: @total_tasks)}>
            <div class="bg-success h-1.5 transition-all duration-300" style={"width: #{@progress_pct}%"}>
            </div>
          </div>
        </div>
      <% end %>

      <%!-- The task views: List / Board / Timeline / Calendar, each behind
           its feature flag. A single view needs no strip. --%>
      <% task_tabs =
        [%{id: "list", label: gettext("List"), icon: "hero-list-bullet"}] ++
          if(@fx.view_board,
            do: [%{id: "board", label: gettext("Board"), icon: "hero-view-columns"}],
            else: []
          ) ++
          if(@fx.view_timeline,
            do: [%{id: "gantt", label: gettext("Timeline"), icon: "hero-chart-bar-square"}],
            else: []
          ) ++
          if(@fx.view_calendar,
            do: [%{id: "calendar", label: gettext("Calendar"), icon: "hero-calendar-days"}],
            else: []
          ) %>
      <%!-- The views and the add buttons share one row, the buttons at its
           right end (the boss, 2026-11-02: a row of their own was wasted);
           on a narrow screen the buttons wrap above the views, full size. --%>
      <div
        :if={not @is_template or length(task_tabs) > 1}
        class="flex flex-wrap-reverse max-sm:flex-nowrap items-center gap-x-4 gap-y-2"
      >
      <div
        :if={not @is_template and length(task_tabs) > 1}
        id={"project-task-views-#{@project.uuid}"}
        class="min-w-0 [&_.tab>span:first-child]:translate-y-px"
      >
        <.nav_tabs
          active_tab={to_string(@active_tab)}
          on_change="switch_tab"
          tabs={task_tabs}
          variant={:border}
          class={one_line_tabs()}
        />
      </div>
        <%!-- On a narrow screen the add buttons are one "+" menu, so the list
             starts on the first screen (a popup's too). --%>
        <% can_add? = offer?(@rights, @project.uuid, :create_tasks) %>
        <% adds = project_adds(assigns) %>
        <div :if={not @is_template and (can_add? or @block_allowed? or adds.any?)} class="ml-auto shrink-0 sm:hidden">
          <.row_menu
            id={"project-add-menu-phone-#{@project.uuid}"}
            label={gettext("Add")}
            trigger_class="btn btn-primary btn-square size-11 min-h-11"
          >
            <:trigger><.icon name="hero-plus" class="w-5 h-5" /></:trigger>
            <.smart_menu_link
              :if={can_add?}
              navigate={Paths.new_assignment(@project.uuid)}
              emit={{PhoenixKitProjects.Web.AssignmentFormLive, %{"live_action" => "new", "project_id" => @project.uuid}}}
              embed_mode={@embed_mode}
              icon="hero-plus"
              label={gettext("Add task")}
            />
            <.add_to_project_items project={@project} adds={adds} embed_mode={@embed_mode} />
            <.table_row_menu_button
              :if={@fx.subprojects and @block_allowed?}
              id={"project-add-menu-block-#{@project.uuid}"}
              phx-click="insert_block_open"
              icon="hero-square-3-stack-3d"
              label={gettext("Insert a block")}
            />
          </.row_menu>
        </div>
        <div :if={not @is_template} class="ml-auto hidden sm:flex flex-wrap items-center gap-2">
            <.smart_link
              :if={can_add?}
              navigate={Paths.new_assignment(@project.uuid)}
              emit={{PhoenixKitProjects.Web.AssignmentFormLive, %{"live_action" => "new", "project_id" => @project.uuid}}}
              embed_mode={@embed_mode}
              class="btn btn-primary btn-sm"
              data-id="add-task-sheet"
            >
              <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add task")}
            </.smart_link>
            <%!-- Add a sub-project via the same add page tasks use
                 (`AssignmentFormLive` in sub-project mode, V127) — name +
                 assignee + dependencies. Template sub-projects deep-clone on
                 instantiation. --%>
            <%!-- "Add to project…" (the panel's next slice, 2026-10-05):
                 everything else a project takes, in one menu — a
                 sub-project, an event, time on the project, and whatever an
                 extension's tab offers (`add:` on the tab). --%>
            <.add_to_project_menu project={@project} adds={adds} embed_mode={@embed_mode} />
            <InsertBlock.insert_button :if={@fx.subprojects and @block_allowed?} id={insert_button_id(assigns)} />
        </div>
      </div>
      </div>
      <div
        :if={not @is_template and @active_tab == :list and @side_panel["open"] == true}
        id={"project-task-chrome-spacer-#{@project.uuid}"}
        class="hidden 2xl:block w-[30rem] shrink-0"
        aria-hidden="true"
      ></div>
      </div>

      <%!-- Tabs never jump (the panel, 2026-10-31): the views are ONE
           scroll area under their strip, filling the window from where it
           starts, so the strip stays put whatever height a view has; it
           goes back to the top only when the view changes (`PkpTabScroll`). --%>
      <div
        id={"project-views-#{@project.uuid}"}
        phx-hook="PkpTabScroll"
        data-pkp-fill
        data-active={@active_tab}
        class="min-h-0 sm:overflow-y-auto sm:overscroll-contain"
      >
      <%!-- List tab. The list keeps a readable width (the boss, 2026-11-18:
           on a wide screen the title sat at one edge and its buttons at the
           other, and the eye lost the row); beside it, on a wide screen,
           an optional side panel — collapsed until the viewer opens it. --%>
      <div id={"project-list-tab-#{@project.uuid}"} class={if(@active_tab != :list, do: "hidden")}>
      <div class="mx-auto w-full max-w-6xl 2xl:max-w-none 2xl:flex 2xl:justify-center 2xl:items-start 2xl:gap-6">
      <div class="min-w-0 flex-1 max-w-6xl">
      <div :if={not @is_template} class="hidden 2xl:flex justify-end mb-1">
        <button
          type="button"
          phx-click="side_panel_toggle"
          aria-pressed={to_string(@side_panel["open"] == true)}
          class="btn btn-ghost btn-xs gap-1 text-base-content/60"
          title={gettext("Show a panel beside the list")}
        >
          <.icon name="hero-view-columns" class="w-4 h-4" />
          {if @side_panel["open"] == true, do: gettext("Hide side panel"), else: gettext("Side panel")}
        </button>
      </div>
      <%!-- Timeline --%>
      <%!-- The lens bar. Every count is drawn from the FULL set and every
           one of them is a link into its own slice: filtering the list is
           fine, but a project that quietly looks like 47 tasks when it
           holds 947 is not. The number is the honesty; the rows are just
           what you happen to be reading. --%>
      <div
        :if={@assignments != [] and (@list_controls? or @pending_reviews != [])}
        id={"project-list-lens-#{@project.uuid}"}
        class="flex flex-wrap items-center gap-2 mb-4"
      >
        <%!-- Active and Done partition the project exactly — Active means
             "not done", so nothing is in both and nothing is in neither,
             including a row carrying a status we do not model. The earlier
             strip listed Active AND To do AND In progress side by side,
             which looked like slices of one pie whose numbers then refused
             to add up, because Active contained the other two. --%>
        <%!-- One frame for the lens AND the sort (core's `:trailing` slot):
             two controls over the same list read as one bar, not two
             unrelated boxes sharing a row (Max, 2026-09-05). --%>
        <.nav_tabs
          :if={@list_controls?}
          active_tab={@list_status}
          on_change="list_filter_status"
          class={"max-sm:max-w-full " <> one_line_tabs()}
          tabs={[
            %{id: "active", label: pgettext("task filter", "Active"), badge: @assignment_counts.active},
            %{id: "done", label: pgettext("task filter", "Done"), badge: @assignment_counts.done},
            %{id: "all", label: pgettext("task filter", "All"), badge: @assignment_counts.total}
          ]}
        >
          <:trailing>
            <%!-- A form, not a bare select: LiveView refuses a phx-change
                 on an input outside a form ("form events require the
                 input to be inside a form"), so the bare version changed
                 the control and never the list. The sweep, 2026-09-05. --%>
            <form id={"project-list-sort-#{@project.uuid}"} phx-change="list_sort">
              <.select
                id={"project-list-sort-select-#{@project.uuid}"}
                name="sort"
                value={to_string(@list_sort)}
                class="select-sm"
                aria-label={gettext("Sort tasks")}
                options={[
                  {gettext("Manual order"), "position"},
                  {gettext("Newest first"), "newest"},
                  {gettext("Recently updated"), "recent"}
                ]}
              />
            </form>

            <%!-- Says why the handles vanished. A control that disappears
                 without explanation reads as a bug. --%>
            <span
              :if={not @list_manual?}
              class="text-xs opacity-60"
              title={gettext("Dragging rearranges the manual order — switch the sort back to Manual order to reorder.")}
            >
              {gettext("Reordering off")}
            </span>
          </:trailing>
        </.nav_tabs>

        <%!-- Not a filter. Public submissions are not in the list at all —
             they are requests nobody has agreed to yet, and mixing them
             into the plan meant every count, filter and drag treated a
             stranger's message as work. This opens the decision instead. --%>
        <button
          :if={@pending_reviews != [] and offer?(@rights, @project.uuid, :edit_tasks)}
          type="button"
          phx-click="open_review"
          class="btn btn-sm btn-info gap-1"
        >
          <.icon name="hero-inbox-arrow-down" class="w-4 h-4" />
          {gettext("Review submissions")}
          <span class="badge badge-sm">{length(@pending_reviews)}</span>
        </button>

      </div>

      <%!-- The typed list (`OutlineList.text_list/1`): the whole project as
           one text field — one line a task, an indent a subtask. Drawn when
           nothing the project has switched on needs a row of its own, or
           when the project chose it (settings → "How the list looks"). --%>
      <%= if @outline_style == :text and not @is_template do %>
        <OutlineList.text_list
          id={@outline_dom_id}
          lines={@outline_lines}
          can={@outline_can}
          project={@project}
        />
      <% else %>
      <%= if @assignments != [] and @visible_assignments == [] do %>
        <.empty_state icon="hero-funnel" title={gettext("Nothing matches this filter.")}>
          <:cta>
            <button
              type="button"
              phx-click="list_filter_status"
              phx-value-tab="all"
              class="link link-primary text-sm"
            >
              {gettext("Show all %{count} tasks", count: @assignment_counts.total)}
            </button>
          </:cta>
        </.empty_state>
      <% end %>

        <%!-- The quick-add line at the top (the boss, 2026-11-18): quiet
             until clicked; Enter adds and keeps the cursor for the next
             title; tasks land where the list's order puts them. --%>
        <div
          :if={
            @fx.tasks and not @is_template and @outline_can.edit and
              (@visible_assignments != [] or @assignments == [])
          }
          id={"project-quick-top-#{@project.uuid}"}
          phx-hook="PkpQuickTop"
          phx-update="ignore"
          data-added={
            # Filled in by the hook: each placeholder bound to itself, so
            # the translation keeps them for the browser to replace.
            gettext("Added: %{title} · %{count} added", title: "%{title}", count: "%{count}")
          }
          class="mb-2"
        >
          <button
            type="button"
            data-quick-open
            class="btn btn-ghost btn-sm justify-start gap-2 w-full text-base-content/60"
          >
            <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add a task")}
          </button>
          <div data-quick-field class="hidden flex flex-col gap-1">
            <input
              type="text"
              maxlength="500"
              autocomplete="off"
              placeholder={gettext("Type a task and press Enter")}
              aria-label={gettext("New task")}
              class="input input-sm w-full"
            />
            <p data-quick-note class="text-xs text-base-content/60 min-h-4" aria-live="polite"></p>
          </div>
        </div>
      <%= if @assignments == [] do %>
        <.empty_state icon="hero-rectangle-stack" title={gettext("No tasks in this project yet.")}>
          <:cta>
            <.smart_link
              :if={offer?(@rights, @project.uuid, :create_tasks)}
              navigate={Paths.new_assignment(@project.uuid)}
              emit={{PhoenixKitProjects.Web.AssignmentFormLive, %{"live_action" => "new", "project_id" => @project.uuid}}}
              embed_mode={@embed_mode}
              class="link link-primary text-sm inline-flex items-center gap-1"
            >
              <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add the first task")}
            </.smart_link>
          </:cta>
        </.empty_state>
      <% else %>
        <%!-- `PkpLinks`: hover a connected task for a light hint of what
             it waits on and unlocks; its trace button marks the whole chain
             and stays while scrolling (the button again, Escape or a click
             outside the list ends it). All in the browser, from the pairs
             below. No rail down the side: a line through every row claimed
             "these run one after another", which a project's dependencies
             rarely are. The arrows come only with the hover / trace, in the
             left gutter (kept only when there are connections), and the
             tasks outside it fade. --%>
        <div
          :if={@visible_assignments != []}
          id={"project-task-links-#{@project.uuid}"}
          class={["relative", @fx.dependencies and @link_pairs != [] && "pl-8 max-sm:pl-0 pkp-links-gutter"]}
          phx-hook={if @fx.dependencies, do: "PkpLinks"}
          data-links={JSON.encode!(@link_pairs)}
          data-labels={
            JSON.encode!(%{
              before: gettext("Waits on"),
              after: gettext("Unlocks"),
              earlier: gettext("Earlier"),
              later: gettext("Later"),
              trace: gettext("Trace everything before and after it"),
              stop: gettext("Stop tracing")
            })
          }
        >
          <svg
            :if={@fx.dependencies}
            id={"project-task-arrows-#{@project.uuid}"}
            data-pkp-arrows
            phx-update="ignore"
            class="absolute inset-0 w-full h-full pointer-events-none z-[2] overflow-visible"
            aria-hidden="true"
          >
          </svg>
          <%!-- SortableGrid hook lives on the inner flex container —
               the absolute-positioned vertical line is a sibling
               outside it so it doesn't get included in the sortable
               item set. The drag handle on each card's title row is
               the only initiator (`.pk-drag-handle`), so clicks
               anywhere else on the card still trigger the existing
               status / duration / dep handlers. --%>
          <% drag? = @list_manual? and offer?(@rights, @project.uuid, :edit_tasks) %>
          <div
            id={"project-show-timeline-#{@project.uuid}"}
            class="flex flex-col gap-0"
            phx-hook={if drag?, do: "PkpListDrag"}
            data-sortable={to_string(drag?)}
            data-sortable-event="reorder_assignments"
            data-drop-event="list_drop"
            data-nest={
              to_string(
                @outline_can.edit and @outline_can.nest and assigns[:list_whole?] != false and
                  length(@visible_assignments) == length(@assignments)
              )
            }
            data-sortable-items=".sortable-item"
            data-sortable-handle=".pk-drag-handle"
          >
            <% ol_folded = assigns[:outline_folded] || MapSet.new() %>
            <% ol_depths = if @list_manual?, do: Outline.depths(@visible_assignments), else: %{} %>
            <%!-- Only while the whole list shows, as the drag's level change
                 (`data-nest`): under a lens the row above on screen is not the
                 row above in the plan, and the item nested under a hidden one. --%>
            <% ol_nest_in =
              if assigns[:list_whole?] != false and
                   length(@visible_assignments) == length(@assignments),
                 do: OutlineList.nest_in_set(@assignments),
                 else: %{} %>
            <%= for a <- OutlineList.unfolded(@visible_assignments, ol_folded) do %>
              <%!-- The row a link named (`focus_task/2`) takes focus as the
                   page mounts, which is what scrolls it into view: the
                   URL's fragment is gone by then (the tab sync rewrites
                   the address) and LiveView has no scroll command. --%>
              <%!-- No numbered circle beside the card (the boss,
                   2026-10-30): the number changed with every reorder, so
                   it named nothing, and nothing could be done with it.
                   The ref chip is the task's name; the status badge says
                   where it is. `py-1`: the rows kept the circle's 1.5rem of
                   air between cards after it went; half a rem is the
                   spacing of every other card list (the walk-through,
                   2026-10-31). --%>
              <div
                id={"task-#{dom(@project, a)}"}
                class="relative flex py-1 scroll-mt-24 max-sm:scroll-mt-[calc(var(--pkp-sticky-top,4.5rem)+1.5rem)] focus:outline-none sortable-item"
                style={"margin-left: #{Map.get(ol_depths, a.uuid, 0) * 2}rem"}
                data-id={a.uuid}
                data-depth={Map.get(ol_depths, a.uuid, 0)}
                data-sub={to_string(Assignment.subproject?(a))}
                data-folded={to_string(MapSet.member?(ol_folded, a.uuid))}
                tabindex={assigns[:focus_task] == a.uuid && "-1"}
                phx-mounted={assigns[:focus_task] == a.uuid && JS.focus()}
              >
                <%!-- Card --%>
                <%!-- `min-w-0`: a flex child is as wide as its content unless told
                     otherwise, and one long line inside (an expanded
                     sub-project's task) pushed the page sideways. --%>
                <%!-- A top-level card reaches over the arrows' gutter while no
                     arrows show, and slides back when they do (`PkpLinks`;
                     the boss, 2026-10-31: the gutter read as a gap). Its
                     contents stay where they are. --%>
                <div class={[
                  "flex-1 min-w-0 card bg-base-100 shadow-sm border transition-colors hover:border-primary/50 hover:bg-base-200/40",
                  # Every level has the arrows' gutter built in (Max,
                  # 2026-11-25): a subtask's card without it started its
                  # handle and title left of its parent's, so nesting read
                  # as "the same place" and a drop one level in barely moved.
                  "pkp-row-card",
                  if(not @is_template and a.status == "done", do: "border-success/30 opacity-75", else: "border-base-200"),
                  # A brief highlight of the row a link named, fading by
                  # itself: as a lasting ring it stayed on the card after
                  # its popup closed (Max, 2026-11-27).
                  assigns[:focus_task] == a.uuid && "pkp-focus-ring"
                ]}>
                  <%= if Assignment.subproject?(a) do %>
                    <%!-- A sub-project row has what a task row has (the boss,
                         2026-10-30): the statuses, Waiting included, the
                         connections (hover and trace, `PkpLinks`), the
                         deadline, the assignee's faces, ⋮ Change status… and
                         next up on done. --%>
                    <%!-- The task row's shape (the boss, 2026-11-02): the
                         handle the card's full height, row 1 the name with
                         the ref and the actions at its end, row 2 the
                         status, the sub-project chip, progress and who has
                         it. --%>
                    <div class="card-body relative py-3 px-4 gap-3 max-sm:py-1 max-sm:pr-1 max-sm:gap-2 flex-row rounded-[inherit]" data-pkp-card={a.uuid}>
                      <span data-pkp-rel={a.uuid}></span>
                      <span :if={offer?(@rights, @project.uuid, :edit_tasks)} class="pk-drag-handle cursor-grab self-stretch -my-3 max-sm:-my-1 -ml-2 px-1 flex items-center text-base-content/40 hover:text-base-content hover:bg-base-200/60 rounded-l-[inherit] shrink-0" title={gettext("Drag to reorder")}>
                        <.icon name="hero-bars-3" class="w-4 h-4" />
                      </span>
                      <div class="flex flex-col gap-2 max-sm:gap-0 min-w-0 flex-1">
                      <% sp_lang = L10n.current_content_lang() %>
                      <% child = a.child_project %>
                      <% sp_summary = Map.get(@subproject_summaries, a.uuid) %>
                      <% sp_expanded? = MapSet.member?(@expanded_subprojects, a.uuid) %>

                      <%!-- In a route a done block is one line: its name, "done", the day. --%>
                      <% sp_line? = a.status == "done" and MapSet.member?(@strict_projects, a.project_uuid) %>

                      <%!-- Sub-project title row --%>
                      <div class="flex items-center justify-between gap-1 sm:gap-2" data-row-title>
                        <div class="flex items-center gap-2 max-sm:gap-0 min-w-0">
                          <button
                            type="button"
                            phx-click="toggle_subproject"
                            phx-value-uuid={a.uuid}
                            class="btn btn-ghost btn-xs btn-circle shrink-0 max-sm:min-h-11 max-sm:min-w-11 max-sm:-ml-3"
                            title={
                              if sp_expanded?,
                                do: gettext("Hide sub-project tasks"),
                                else: gettext("Show sub-project tasks")
                            }
                            aria-label={
                              if sp_expanded?,
                                do: gettext("Hide sub-project tasks"),
                                else: gettext("Show sub-project tasks")
                            }
                            aria-expanded={to_string(sp_expanded?)}
                          >
                            <.icon name={if sp_expanded?, do: "hero-chevron-down", else: "hero-chevron-right"} class="w-4 h-4" />
                          </button>
                          <%!-- On a phone the name is whole and a done block's
                               day goes under it where they do not both fit. --%>
                          <div class="min-w-0 max-sm:flex max-sm:flex-wrap max-sm:items-center max-sm:gap-x-2 sm:contents">
                            <%!-- Name opens the child project, same as the
                                 row's Open action. --%>
                            <.smart_link
                              navigate={Paths.project(child.uuid)}
                              emit={{PhoenixKitProjects.Web.ProjectShowLive, %{"id" => child.uuid}}}
                              embed_mode={@embed_mode}
                              popup={false}
                              class={[
                                "font-medium min-w-0 text-left link link-hover sm:truncate",
                                "break-words max-sm:leading-snug",
                                not sp_line? && "max-sm:line-clamp-2"
                              ]}
                            >
                              {Project.localized_name(child, sp_lang)}
                            </.smart_link>
                            <span :if={sp_line?} class="flex items-center gap-2 shrink-0 text-xs text-base-content/70" data-block-done>
                              <.assignment_status_badge status="done" skipped={a.skipped} subproject />
                              {L10n.format_short_date(a.completed_at)}
                            </span>
                          </div>
                        </div>

                        <div class="flex items-center gap-1 shrink-0 max-sm:justify-end max-sm:[&_.btn]:min-h-11 max-sm:[&_.btn]:min-w-11">
                          <%!-- A sub-project is known by its OWN key, not by
                               the number its row has in this list. --%>
                          <.ref_chip :if={not @is_template} ref={child.key} class="opacity-70 max-sm:hidden" />
                          <button
                            :if={not @is_template and @fx.dependencies and MapSet.member?(@linked_uuids, a.uuid)}
                            type="button"
                            data-pkp-trace={a.uuid}
                            aria-pressed="false"
                            class="btn btn-ghost btn-xs btn-square text-base-content/50 max-sm:hidden"
                            aria-label={gettext("Trace the chain of “%{task}”", task: Project.localized_name(child, sp_lang))}
                            title={gettext("Trace everything before and after it")}
                          >
                            <.icon name="hero-share" class="w-4 h-4" />
                          </button>
                          <.smart_link
                            navigate={Paths.project(child.uuid)}
                            emit={{PhoenixKitProjects.Web.ProjectShowLive, %{"id" => child.uuid}}}
                            embed_mode={@embed_mode}
                            popup={false}
                            class="btn btn-ghost btn-xs gap-1 max-sm:hidden"
                          >
                            <.icon name="hero-arrow-right-circle" class="w-3.5 h-3.5" /> {pgettext("button", "Open")}
                          </.smart_link>
                          <.row_menu id={"assignment-menu-#{dom(@project, a)}"}>
                            <.row_menu_group :if={not @is_template} item_class="sm:hidden">
                              <.table_row_menu_button
                                :if={child.key}
                                data-pkp-copy={child.key}
                                data-copied={gettext("Copied")}
                                icon="hero-clipboard-document"
                                label={child.key}
                              />
                              <.table_row_menu_button
                                :if={@fx.dependencies and MapSet.member?(@linked_uuids, a.uuid)}
                                data-pkp-trace={a.uuid}
                                data-trace-start={gettext("Trace connections")}
                                data-trace-stop={gettext("Stop tracing")}
                                icon="hero-share"
                                label={gettext("Trace connections")}
                              />
                              <.table_row_menu_divider />
                            </.row_menu_group>
                            <%= if not @is_template and not held_done?(@held_done, a) and offers_moves?(@floor_moves, @movable, a) and a.status in ~w(waiting todo in_progress done) do %>
                              <.status_submenu a={a} dom={dom(@project, a)} choices={AssignmentStatusBadge.choices(a, @fx)} hints={gate_row(@gate_hints, a)} shown={@locked_blocks[a.uuid] && "waiting"} />
                              <.commented_done_item a={a} dom={dom(@project, a)} quick={@quick_projects} fx={@fx} hints={gate_row(@gate_hints, a)} />
                              <.table_row_menu_divider />
                            <% end %>
                            <.smart_menu_link
                              navigate={Paths.project(child.uuid)}
                              emit={{PhoenixKitProjects.Web.ProjectShowLive, %{"id" => child.uuid}}}
                              embed_mode={@embed_mode}
                              popup={false}
                              icon="hero-arrow-right-circle"
                              label={gettext("Open sub-project")}
                            />
                            <%!-- Edit name/assignee/dependencies on the same form
                                 tasks use (V127), not a special inline control. --%>
                            <.smart_menu_link
                              :if={offer?(@rights, @project.uuid, :edit_tasks)}
                              navigate={Paths.edit_assignment(@project.uuid, a.uuid)}
                              emit={{PhoenixKitProjects.Web.AssignmentFormLive, %{"live_action" => "edit", "project_id" => @project.uuid, "id" => a.uuid}}}
                              embed_mode={@embed_mode}
                              icon="hero-pencil"
                              label={gettext("Edit")}
                            />
                            <.dependency_menu_items
                              :if={MapSet.member?(@strict_projects, a.project_uuid)}
                              task={a}
                              deps={Map.get(@deps_by_assignment, a.uuid, [])}
                              can_edit={offer?(@rights, a.project_uuid, :edit_tasks)}
                            />
                            <%!-- Out as its own project, or under another one —
                                 keeps it + its tasks, and offers what it takes
                                 along (`Components.MoveProject`). --%>
                            <MoveProject.locked_menu_item
                              :if={@fx.subprojects and @move_locks[child.uuid] && offer?(@rights, child.uuid, :edit_settings)}
                              reason={@move_locks[child.uuid]}
                              label={gettext("Move out…")}
                            />
                            <.table_row_menu_button
                              :if={@fx.subprojects and !@move_locks[child.uuid] and offer?(@rights, child.uuid, :edit_settings)}
                              phx-click="move_project_open"
                              phx-value-uuid={child.uuid}
                              icon="hero-arrows-right-left"
                              label={gettext("Move out…")}
                            />
                            <%!-- Back to one task (`TaskConversion`): its
                                 tasks come under the row, the project is
                                 archived, nothing is deleted. --%>
                            <.table_row_menu_button
                              :if={
                                @fx.subprojects and not @is_template and !@move_locks[child.uuid] and
                                  offer?(@rights, @project.uuid, :edit_tasks) and
                                  offer?(@rights, @project.uuid, :create_tasks)
                              }
                              {ConfirmAction.ask("make_task",
                                uuid: a.uuid,
                                title: gettext("Make “%{name}” a task?", name: Project.localized_name(child, sp_lang)),
                                message:
                                  if(sp_summary && sp_summary.total > 0,
                                    do:
                                      ngettext(
                                        "Its task becomes a subtask of it, and the project is archived.",
                                        "Its %{count} tasks become subtasks of it, and the project is archived.",
                                        sp_summary.total
                                      ),
                                    else: gettext("The project is archived.")
                                  ),
                                confirm: gettext("Make it a task")
                              )}
                              icon="hero-check-circle"
                              label={gettext("Make it a task")}
                            />
                            <.table_row_menu_divider />
                            <.table_row_menu_button
                              :if={offer?(@rights, @project.uuid, :delete_tasks)}
                              {ConfirmAction.ask("remove_assignment",
                                uuid: a.uuid,
                                title: gettext("Delete sub-project “%{name}”?", name: Project.localized_name(child, sp_lang)),
                                message: gettext("Its tasks are deleted too."),
                                confirm: gettext("Delete")
                              )}
                              icon="hero-trash"
                              label={gettext("Delete")}
                              variant="error"
                            />
                          </.row_menu>
                        </div>
                      </div>

                      <%!-- Sub-project description --%>
                      <% sp_desc = Project.localized_description(child, sp_lang) %>
                      <%!-- Rendered as the task rows' (`RichText`), so an @ or #
                           written here resolves for THIS reader: a link if
                           they may open it, the author's words if it's gone,
                           a locked chip if it isn't theirs to see. --%>
                      <div :if={sp_desc && not sp_line?} class="text-base-content/60">
                        <.rich_text
                          text={sp_desc}
                          scope={@phoenix_kit_current_scope}
                          holder={child}
                          compact
                        />
                      </div>

                      <%!-- Rolled-up meta (read-only — driven by the child) --%>
                      <div :if={not sp_line?} class="flex flex-wrap items-center gap-2 max-sm:gap-y-0.5 text-xs">
                        <.held_done :if={held_done?(@held_done, a)} a={a} id={"row-held-#{dom(@project, a)}"} />
                        <span :if={not held_done?(@held_done, a)} class="contents" data-row-status>
                          <.row_status a={a} dom={dom(@project, a)} shown={read_status(@locked_blocks, a)} fx={@fx} is_template={@is_template} movable={@movable} floor_moves={@floor_moves} hints={gate_row(@gate_hints, a)} />
                        </span>
                        <.block_waits uuid={a.uuid} held={@locked_blocks[a.uuid]} />
                        <.row_action :if={not held_done?(@held_done, a)} a={a} dom={dom(@project, a)} fx={@fx} is_template={@is_template} movable={@movable} hints={gate_row(@gate_hints, a)} next?={next_on_row?(MapSet.member?(@strict_projects, a.project_uuid), @quick_projects, a)} />
                        <span class="badge badge-secondary badge-sm gap-1 shrink-0 max-sm:hidden">
                          <.icon name="hero-folder" class="w-3 h-3" /> {gettext("Sub-project")}
                        </span>
                        <.deadline_chip :if={@fx[:dates] != false} a={a} />
                        <%= if sp_summary do %>
                        <span class="badge badge-outline badge-sm gap-1">
                          <.icon name="hero-rectangle-stack" class="w-3 h-3" />
                          {gettext("%{done}/%{total} tasks", done: sp_summary.done, total: sp_summary.total)}
                        </span>
                        <%!-- An ongoing child never completes: its row stays open,
                             and when every task is done it says so. --%>
                        <span :if={Project.ongoing?(child)} class="badge badge-ghost badge-sm gap-1" title={gettext("Ongoing — this project ends only when someone ends it")}>
                          <.icon name="hero-arrow-path" class="w-3 h-3" /> {gettext("Ongoing")}
                        </span>
                        <span :if={Project.ongoing?(child) and sp_summary.total > 0 and sp_summary.done == sp_summary.total} class="badge badge-success badge-outline badge-sm gap-1">
                          <.icon name="hero-check" class="w-3 h-3" /> {gettext("All caught up")}
                        </span>
                        <div class="flex items-center gap-1">
                          <progress class="progress progress-primary w-20" value={a.progress_pct} max="100"></progress>
                          <span class="text-base-content/60 w-8">{a.progress_pct}%</span>
                        </div>
                        <% end %>
                        <.assignee_shown
                          :if={@fx.assignees}
                          a={child}
                          faces={(assigns[:child_faces] || %{})[child.uuid]}
                        />
                        <span :if={sp_summary && sp_summary.total_hours > 0} class="ml-auto badge badge-ghost badge-sm gap-1" data-block-work>
                          <.icon name="hero-clock" class="w-3 h-3" /> {block_work(sp_summary, child)}
                        </span>
                      </div>

                      <%!-- This sub-project's own dependencies (on siblings) --%>
                      <% sp_deps = Map.get(@deps_by_assignment, a.uuid, []) %>
                      <div :if={sp_deps != [] and not MapSet.member?(@strict_projects, a.project_uuid)} class="flex flex-wrap gap-1 mt-1">
                        <%= for dep <- sp_deps do %>
                          <span class="badge badge-outline badge-sm gap-1 max-w-full h-auto min-h-5 whitespace-normal">
                            <.icon name="hero-arrow-right-circle" class="w-3 h-3" />
                            {gettext("depends on:")} {Assignment.label(dep.depends_on, sp_lang)}
                            <.dependency_remove_button
                              :if={offer?(@rights, a.project_uuid, :edit_tasks)}
                              task={a}
                              depends_on={dep.depends_on}
                              depends_on_uuid={dep.depends_on_uuid}
                            />
                          </span>
                        <% end %>
                      </div>

                      <%!-- Expanded: the child's own task list + add-dependency --%>
                      <div :if={sp_expanded?} class="mt-2 rounded-lg bg-base-200/60 p-3 max-sm:mt-1 max-sm:mb-1 max-sm:-ml-6 max-sm:p-1 flex flex-col gap-2 min-w-0">
                        <% child_tasks = Map.get(@subproject_child_tasks, a.uuid, []) %>
                        <%= if child_tasks == [] do %>
                          <p class="text-xs text-base-content/50">
                            {gettext("No tasks in this sub-project yet.")}
                            <.smart_link
                              :if={offer?(@rights, child.uuid, :create_tasks)}
                              navigate={Paths.new_assignment(child.uuid)}
                              emit={{PhoenixKitProjects.Web.AssignmentFormLive, %{"live_action" => "new", "project_id" => child.uuid}}}
                              embed_mode={@embed_mode}
                              class="link link-primary"
                            >
                              {gettext("Add one")}
                            </.smart_link>
                          </p>
                        <% else %>
                          <div class="flex flex-col gap-2">
                            <%= for ct <- child_tasks do %>
                              <%= if Assignment.subproject?(ct) do %>
                                <%!-- A nested sub-project: a compact link (open it to drill in). --%>
                                <div
                                  class={["flex items-center gap-2 text-xs", assigns[:focus_nested] == ct.uuid && "pkp-focus-ring"]}
                                  data-nested-block={ct.uuid}
                                  tabindex={assigns[:focus_nested] == ct.uuid && "-1"}
                                  phx-mounted={assigns[:focus_nested] == ct.uuid && JS.focus()}
                                >
                                  <.assignment_status_badge status={read_status(@locked_blocks, ct)} subproject />
                                  <span class="badge badge-secondary badge-sm shrink-0">{gettext("Sub-project")}</span>
                                  <.smart_link
                                    navigate={Paths.project(ct.child_project.uuid)}
                                    emit={{PhoenixKitProjects.Web.ProjectShowLive, %{"id" => ct.child_project.uuid}}}
                                    embed_mode={@embed_mode}
                                    popup={false}
                                    class="truncate flex-1 hover:underline"
                                  >
                                    {Project.localized_name(ct.child_project, sp_lang)}
                                  </.smart_link>
                                  <span class="text-base-content/50">{ct.progress_pct}%</span>
                                </div>
                              <% else %>
                                <%!-- Same task card as the top-level timeline, just inset.
                                     No discussion buttons: the thread belongs to the
                                     sub-project (its own Discussions switch, its own
                                     floors) and opens from its page. --%>
                                <div
                                  id={"task-#{dom(@project, ct)}"}
                                  class="relative flex min-w-0 scroll-mt-24 max-sm:scroll-mt-[calc(var(--pkp-sticky-top,4.5rem)+1.5rem)] focus:outline-none"
                                  tabindex={assigns[:focus_nested] == ct.uuid && "-1"}
                                  phx-mounted={assigns[:focus_nested] == ct.uuid && JS.focus()}
                                >
                                  <div class={[
                                    "flex-1 min-w-0 card bg-base-100 shadow-sm border",
                                    if(ct.status == "done", do: "border-success/30 opacity-75", else: "border-base-200"),
                                    assigns[:focus_nested] == ct.uuid && "pkp-focus-ring"
                                  ]}>
                                    <.task_body
                                      a={ct}
                                      dom={dom(@project, ct)}
                                      scope={@phoenix_kit_current_scope}
                                      draggable={false}
                                      rights={@rights}
                                      is_template={@is_template}
                                      project={child}
                                      fx={@fx}
                                      embed_mode={@embed_mode}
                                      editing_duration_uuid={@editing_duration_uuid}
                                      comments_enabled={false}
                                      movable={@movable}
                                      floor_moves={@floor_moves}
                                      gate={@gate_hints}
                                      assignment_comment_counts={@assignment_comment_counts}
                                      ledger_minutes={@ledger_minutes}
                                      ledger_ai_minutes={assigns[:ledger_ai_minutes] || %{}}
                                      ledger_tokens={@ledger_tokens}
                                      assignment_note_counts={@assignment_note_counts}
                                      assignment_labels={@assignment_labels}
                                      faces={assigns[:assignee_faces] || %{}}
                                      image_urls={assigns[:desc_image_urls] || %{}}
                                      below={Map.get(assigns[:below_counts] || %{}, ct.uuid, 0)}
                                      deps_by_assignment={@deps_by_assignment}
                                      held_by={@held_by}
                                      linked={@linked_uuids}
                                      ck={@check_view}
                                      ck_open={@checks_open}
                                      held_done={@held_done}
                                      quick={@quick_projects}
                                      strict?={MapSet.member?(@strict_projects, ct.project_uuid)}
                                    />
                                  </div>
                                </div>
                              <% end %>
                            <% end %>
                          </div>
                        <% end %>
                      </div>
                      </div>
                    </div>
                  <% else %>
                    <.task_body
                      a={a}
                      dom={dom(@project, a)}
                      ol={
                        %{
                          can: @outline_can,
                          count: Map.get(@outline_counts, a.uuid),
                          folded: MapSet.member?(ol_folded, a.uuid),
                          nest_in: Map.has_key?(ol_nest_in, a.uuid),
                          focus: assigns[:outline_focus] == a.uuid,
                          fresh: assigns[:outline_fresh] == a.uuid
                        }
                      }
                      scope={@phoenix_kit_current_scope}
                      draggable={drag?}
                      rights={@rights}
                      is_template={@is_template}
                      project={@project}
                      fx={assigns[:outline_fx] || @fx}
                      embed_mode={@embed_mode}
                      editing_duration_uuid={@editing_duration_uuid}
                      comments_enabled={@comments_enabled and (assigns[:outline_fx] || %{})[:comments_row] != false}
                      assignment_comment_counts={@assignment_comment_counts}
                      ledger_minutes={@ledger_minutes}
                      ledger_ai_minutes={assigns[:ledger_ai_minutes] || %{}}
                      ledger_tokens={@ledger_tokens}
                      assignment_note_counts={@assignment_note_counts}
                      assignment_labels={@assignment_labels}
                      faces={assigns[:assignee_faces] || %{}}
                      image_urls={assigns[:desc_image_urls] || %{}}
                      below={Map.get(assigns[:below_counts] || %{}, a.uuid, 0)}
                      deps_by_assignment={@deps_by_assignment}
                      held_by={@held_by}
                      linked={@linked_uuids}
                      ck={@check_view}
                      ck_open={@checks_open}
                      gate={@gate_hints}
                      movable={@movable}
                      floor_moves={@floor_moves}
                      held_done={@held_done}
                      quick={@quick_projects}
                      strict?={MapSet.member?(@strict_projects, a.project_uuid)}
                    />
                  <% end %>
                </div>
              </div>
              <OutlineList.draft_row draft={assigns[:outline_draft]} slot={a.uuid} indent={@list_manual?} />
            <% end %>
          </div>
        </div>
      <% end %>
      <OutlineList.draft_row draft={assigns[:outline_draft]} slot={:end} />

      <%!-- The "Add a task" row at the foot of the list opens the same
           sheet as the button at the top, cursor in the title; Shift+Enter
           in there adds and starts the next (see `AssignmentFormLive`).
           Real projects only — a template's tasks are library tasks by
           design. Feature-gated on render like the "Add task" button. --%>
      <%!-- Cards: a task is added right here and typed into its row. The
           sheet ("Add task" at the top) stays for one with details. --%>
      <button
        :if={@fx.tasks and not @is_template and @outline_can.edit}
        type="button"
        phx-click="outline_add_first"
        phx-disable-with={gettext("Adding…")}
        class="btn btn-ghost btn-sm justify-start gap-2 mt-2 w-full text-base-content/60"
      >
        <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add a task")}
      </button>
      <.quick_add_composer
        :if={
          @fx.tasks and not @is_template and not @outline_can.edit and
            offer?(@rights, @project.uuid, :create_tasks)
        }
        id={"quick-add-#{@project.uuid}"}
        project_uuid={@project.uuid}
        embed_mode={@embed_mode}
      />
      <% end %>

      <OutlineList.held_tray
        :if={not @is_template}
        held={@outline_held}
        can={@outline_can}
        project={@project}
      />
      </div>
      <.side_panel
        :if={not @is_template and @side_panel["open"] == true}
        panel={@side_panel}
        project={@project}
        fx={@fx}
        comments_enabled={@comments_enabled}
        comment_user={comment_user(assigns)}
        embed_mode={@embed_mode}
        embed_pubsub_topic={@embed_pubsub_topic}
        embed_frame_ref={@embed_frame_ref}
        embed_host_ref={assigns[:embed_host_ref]}
        socket={@socket}
        viewer_uuid={assigns[:phoenix_kit_current_user] && assigns[:phoenix_kit_current_user].uuid}
        wide={assigns[:side_panel_wide] == true}
      />
      </div>
      </div>

      <%!-- Gantt tab — rendered in every context (templates excepted),
      <%!-- Board tab — the kanban-lite view (Step 9): the SAME assignments
           grouped by task status. A card moves by dragging it or by its
           step button; every move goes through the same gated dispatcher
           as the list view. --%>
      <div :if={not @is_template and @fx.view_board} class={if(@active_tab != :board, do: "hidden")}>
        <% cards = board_cards(assigns) %>
        <%!-- In a route a step's card names its block. --%>
        <% card_blocks =
          for %{child_project: %Project{} = b, uuid: link} <- @assignments,
              MapSet.member?(@running_blocks, link),
              into: %{},
              do: {b.uuid, b} %>
        <%!-- A card whose status is outside the vocabulary belongs in no
             column, so the board simply dropped it — silently, which is the
             worst way to lose a task. Named here and left to the list,
             which renders it properly; dragging one in would coerce a value
             we never wrote and cannot get back. --%>
        <p :if={board_orphans(cards) > 0} class="text-xs opacity-60 mb-2">
          {ngettext(
            "1 task has a status this board does not show.",
            "%{count} tasks have a status this board does not show.",
            board_orphans(cards)
          )}
          <button type="button" phx-click="switch_tab" phx-value-tab="list" class="link link-hover">
            {gettext("Open the list")}
          </button>
        </p>

        <% board_columns = board_columns(@fx, cards) %>
        <% pending_uuid = board_pending_uuid(assigns) %>
        <% card_counts =
          Enum.reduce(card_blocks, @outline_counts, fn {uuid, _block}, acc ->
            Map.merge(acc, Outline.counts(rows_beside(assigns, uuid)))
          end) %>
        <% faces = assigns[:assignee_faces] || %{} %>
        <%!-- Columns stretch to the tallest (no `items-start`), and each
             one's card list fills it: the whole column is where a card
             drops, not the strip its cards happen to cover — the boss had
             to find the one spot that took it (2026-10-29). On a phone
             the columns sit side by side and snap, one screen each,
             rather than one long stack. --%>
        <div class={[
          "flex gap-4 overflow-x-auto snap-x snap-mandatory pb-2 xl:grid xl:overflow-visible xl:pb-0",
          if(length(board_columns) == 4, do: "xl:grid-cols-4", else: "xl:grid-cols-3")
        ]}>
          <div
            :for={{status, title, tint} <- board_columns}
            class={[
              "bg-base-200/50 rounded-lg border-t-4 flex flex-col min-w-[80vw] sm:min-w-64 snap-start xl:min-w-0",
              tint
            ]}
          >
            <%!-- Top-level tasks are the cards; a task's subtasks show as
                 its "2/5" and are worked in the task (grok's rule, the
                 panel of 2026-10-14). --%>
            <% column = Enum.filter(cards, &(card_status(assigns, &1) == status)) %>
            <div class="sticky top-0 z-10 flex items-center justify-between px-4 pt-3 pb-2 rounded-t-lg bg-base-200/90 backdrop-blur-sm">
              <span class="text-sm font-semibold">{title}</span>
              <span class="badge badge-ghost badge-sm">{length(column)}</span>
            </div>

            <%!-- One group across the columns, so a card can be dragged
                 between them (`PkpBoard`, in phoenix_kit_projects.js: the
                 whole card picks up, after a short hold on a touch screen
                 so the board still scrolls; the column under the card
                 lights up and a dashed gap shows where it lands). The
                 DESTINATION's status is what the hook sends, and the
                 handler reads the status it landed in.

                 `ordered_ids` arrives too and only says which card the
                 moved one now sits before: a column is a PARTIAL view of
                 the project, and writing its order to `position` would
                 renumber the whole plan from the few cards one column
                 happened to hold. --%>
            <div
              id={"board-column-#{status}-#{@project.uuid}"}
              class="pkp-board-list flex-1 flex flex-col gap-2 px-3 pb-3 min-h-32 rounded-b-lg"
              phx-hook="PkpBoard"
              data-board-group={"board-#{@project.uuid}"}
              data-board-event="board_move"
              data-board-status={status}
            >
              <p :if={column == []} class="pkp-board-empty text-xs opacity-40 px-1 py-2">
                {gettext("Nothing here.")}
              </p>
              <div
                :for={a <- column}
                id={"board-card-#{dom(@project, a)}"}
                class={[
                  "card bg-base-100 border border-base-200 shadow-sm overflow-hidden pkp-board-card",
                  offers_moves?(@floor_moves, @movable, a) and not held_done?(@held_done, a) &&
                    "sortable-item cursor-grab",
                  pending_uuid == a.uuid && "ring-2 ring-info opacity-60"
                ]}
                data-id={a.uuid}
                title={pending_uuid == a.uuid && gettext("Waiting for your answer")}
              >
                <div class="card-body p-3 gap-2" data-pkp-card-open>
                  <div class="flex items-start gap-2">
                    <.icon
                      :if={offers_moves?(@floor_moves, @movable, a) and not held_done?(@held_done, a)}
                      name="hero-bars-2"
                      class="w-3.5 h-3.5 shrink-0 mt-0.5 text-base-content/30"
                    />
                    <.smart_link
                      navigate={Paths.view_assignment(a.project_uuid, a.uuid)}
                      emit={
                        {PhoenixKitProjects.Web.AssignmentViewLive, view_session(a)}
                      }
                      embed_mode={@embed_mode}
                      class="text-sm font-medium link link-hover leading-snug min-w-0 text-left [overflow-wrap:anywhere]"
                      data-pkp-open
                    >
                      {Assignment.label(a, L10n.current_content_lang())}
                    </.smart_link>
                  </div>

                  <%!-- A column is narrow (four side by side): every chip
                       here wraps to the next line, and one wider than the
                       card truncates rather than being cut off at its
                       right edge (the walk-through, 2026-10-31). --%>
                  <span
                    :if={card_blocks[a.project_uuid]}
                    class="flex items-center gap-1 min-w-0 text-xs text-base-content/70"
                    data-card-block
                  >
                    <.icon name="hero-folder" class="w-3 h-3 shrink-0" />
                    <span class="truncate">
                      {Project.localized_name(card_blocks[a.project_uuid], L10n.current_content_lang())}
                    </span>
                  </span>
                  <div class="flex flex-wrap items-center gap-1 min-w-0">
                    <.ref_chip :if={Assignment.ref(a)} ref={Assignment.ref(a)} />
                    <.deadline_chip
                      :if={@fx[:dates] != false}
                      a={a}
                      tone="outline"
                      class="max-w-full"
                    />
                    <% sub = Map.get(card_counts, a.uuid) %>
                    <span :if={sub} class="badge badge-sm badge-outline gap-1" title={gettext("Subtasks done")}>
                      <.icon name="hero-list-bullet" class="w-3 h-3" /> {sub.done}/{sub.total}
                    </span>
                    <span
                      :if={@fx.priorities and a.priority != "normal"}
                      class={["badge badge-sm gap-1", priority_class(a.priority)]}
                    >
                      <.icon name="hero-flag" class="w-3 h-3" /> {priority_label(a.priority)}
                    </span>
                    <span
                      :for={label <- Enum.take(Map.get(@assignment_labels, a.uuid, []), 2)}
                      :if={@fx.labels}
                      class={["badge badge-sm max-w-full min-w-0", label.color]}
                      title={label.name}
                    >
                      <span class="truncate">{label.name}</span>
                    </span>
                    <span
                      :if={@fx.labels and length(Map.get(@assignment_labels, a.uuid, [])) > 2}
                      class="badge badge-ghost badge-sm"
                    >
                      +{length(Map.get(@assignment_labels, a.uuid, [])) - 2}
                    </span>
                  </div>

                  <%!-- Ownership gets its own anchored row rather than a
                       fifth badge in the pile: the eye learns one place to
                       look — the faces first. "Unassigned" is shown, not
                       hidden — on a board that is the most actionable thing
                       a card can say. --%>
                  <div
                    class="flex flex-wrap items-center justify-between gap-x-2 gap-y-1 min-w-0"
                    data-board-card-foot
                  >
                    <.assignee_shown
                      :if={@fx.assignees}
                      a={a}
                      faces={faces[a.uuid]}
                      class="text-xs opacity-80 max-w-full"
                    />
                    <span
                      :if={
                        @fx.assignees and is_nil(assignee_type(a)) and
                          not (Assignment.subproject?(a) and MapSet.member?(@strict_projects, a.project_uuid))
                      }
                      class="inline-flex items-center gap-1 text-xs text-warning/80"
                    >
                      <.icon name="hero-user-circle" class="w-3.5 h-3.5 shrink-0" />
                      {gettext("Unassigned")}
                    </span>

                    <.held_done :if={held_done?(@held_done, a)} a={a} id={"board-held-#{dom(@project, a)}"} />
                    <div
                      :if={not held_done?(@held_done, a)}
                      class="ml-auto max-w-full flex flex-wrap items-center justify-end gap-1"
                    >
                      <%!-- The statuses as a menu of their own, no popup. --%>
                      <.row_menu
                        :if={offers_moves?(@floor_moves, @movable, a) and a.status in ~w(waiting todo in_progress done)}
                        id={"board-status-menu-#{dom(@project, a)}"}
                        label={pgettext("task action", "Change status")}
                        trigger_size="xs"
                      >
                        <.status_menu_items a={a} dom={dom(@project, a)} choices={AssignmentStatusBadge.choices(a, @fx)} id_prefix="board-status" hints={gate_row(@gate_hints, a)} shown={@locked_blocks[a.uuid] && "waiting"} />
                      </.row_menu>
                      <% start_hint = gate_row(@gate_hints, a)["in_progress"] %>
                      <%= cond do %>
                        <% not offers_moves?(@floor_moves, @movable, a) -> %>
                        <% a.status == "waiting" and order_holds?(start_hint) -> %>
                          <.step_waits id={"board-start-hint-#{dom(@project, a)}"} text={start_hint.text} class="basis-full" />
                        <% a.status == "waiting" -> %>
                          <button
                            phx-click="ask_ready"
                            phx-value-uuid={a.uuid}
                            class="btn btn-info btn-xs"
                            title={gettext("Release it: its people are told they can start")}
                          >
                            {AssignmentStatusBadge.action_label(:allow_start)}
                          </button>
                        <%!-- A sub-project that follows its tasks moves by
                             them once released. --%>
                        <% Assignment.subproject?(a) and @fx.subproject_auto -> %>
                        <% a.status == "todo" and @fx.in_progress -> %>
                          <button
                            id={"board-start-#{dom(@project, a)}"}
                            phx-click="start_task"
                            phx-value-uuid={a.uuid}
                            phx-disable-with="…"
                            aria-disabled={held_step?(start_hint) && "true"}
                            aria-describedby={start_hint && "board-start-hint-#{dom(@project, a)}"}
                            class={["btn btn-warning btn-xs", held_class()]}
                          >
                            {AssignmentStatusBadge.action_label(:start)}
                          </button>
                          <.step_waits :if={start_hint} id={"board-start-hint-#{dom(@project, a)}"} text={start_hint.text} class="basis-full" />
                        <% a.status in ["todo", "in_progress"] -> %>
                          <% done_hint = gate_row(@gate_hints, a)["done"] %>
                          <button
                            id={"board-done-#{dom(@project, a)}"}
                            phx-click="complete"
                            phx-value-uuid={a.uuid}
                            phx-disable-with="…"
                            aria-disabled={held_step?(done_hint) && "true"}
                            aria-describedby={done_hint && "board-done-hint-#{dom(@project, a)}"}
                            class={["btn btn-success btn-xs", held_class()]}
                            title={AssignmentStatusBadge.action_label(:mark_done, Assignment.subproject?(a))}
                            aria-label={AssignmentStatusBadge.action_label(:mark_done, Assignment.subproject?(a))}
                          >
                            <.icon name="hero-check" class="w-3.5 h-3.5" />
                          </button>
                          <.step_waits :if={done_hint} id={"board-done-hint-#{dom(@project, a)}"} text={done_hint.text} class="basis-full" />
                        <% a.status == "done" -> %>
                          <button phx-click="ask_reopen" phx-value-uuid={a.uuid} class="btn btn-ghost btn-xs">
                            {AssignmentStatusBadge.action_label(:reopen)}
                          </button>
                        <% true -> %>
                      <% end %>
                      <.skip_button
                        :if={offers_moves?(@floor_moves, @movable, a)}
                        a={a}
                        id={"board-skip-#{dom(@project, a)}"}
                        hints={gate_row(@gate_hints, a)}
                      />
                    </div>
                  </div>
                </div>

                <%!-- Reads as the bottom border filling up, without being a
                     border — `border-color` carries theme and radius
                     meaning, a fill strip is data.

                     Rendered only when this task is actually tracked: an
                     empty track says "0%" when the truth is "nobody is
                     measuring", and a row of empty tracks teaches people to
                     stop seeing them. A full bar outside the Done column is
                     left looking finished on purpose — that contradiction
                     is worth seeing, not smoothing over. --%>
                <div :if={@fx.progress and a.track_progress} class="h-1 bg-base-300">
                  <div
                    class={[
                      "h-full transition-all",
                      if(a.status == "done", do: "bg-success", else: "bg-primary")
                    ]}
                    style={"width: #{clamp_pct(a.progress_pct)}%"}
                  >
                  </div>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>

           <%!-- Timeline tab wrapper (below): the gantt is
           lazy-mounted on first activation and then kept (so its own zoom/expand
           survive switching back). It's a nested LiveView with its own
           PubSub/state — when the show page is itself embedded this is a
           nested-within-nested `live_render`, which is fine (server-rendered
           SVG; only the popover/auto-scroll need the gantt JS hooks in the
           host). `headless` drops its back-link since the tabs replace it. --%>
      <div :if={not @is_template} class={if(@active_tab != :gantt, do: "hidden")}>
        <%= if @gantt_mounted? do %>
          {live_render(@socket, PhoenixKitProjects.Web.ProjectGanttLive,
            id: "project-gantt-live-#{@project.uuid}",
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "id" => @project.uuid,
              "headless" => true,
              # No wrapper padding — the show page already pads this content area;
              # the gantt's own `px-4 py-6` would double it and push the chart down.
              "wrapper_class" => "",
              "locale" => L10n.current_content_lang(),
              # Forward the viewer so the nested gantt reconstructs the same
              # user/scope across this second `live_render` hop (see
              # `WebHelpers.assign_embed_user/2`). Bracket access (not `@`) so
              # an off-router mount missing the assign degrades to nil rather
              # than raising — matches the module's no-bang-form convention.
              "current_user_uuid" =>
                assigns[:phoenix_kit_current_user] && assigns[:phoenix_kit_current_user].uuid,
              # Forward the emit contract too: when the show page is itself
              # emit-embedded, its tabs must emit to the same host popup, not
              # fall back to top-level push_navigate (which would yank the
              # host page).
              "mode" => @embed_mode,
              "pubsub_topic" => @embed_pubsub_topic,
              "frame_ref" => @embed_frame_ref,
              "host_ref" => assigns[:embed_host_ref]
            }))}
        <% end %>
      </div>

      <%!-- Calendar tab — same lazy-mount/keep pattern as the gantt tab (its
           month navigation survives switching back). A nested LiveView with its
           own PubSub/state, server-rendered month grid — no JS required. --%>
      <div :if={not @is_template} class={if(@active_tab != :calendar, do: "hidden")}>
        <%= if @calendar_mounted? do %>
          {live_render(@socket, PhoenixKitProjects.Web.ProjectCalendarLive,
            id: "project-calendar-live-#{@project.uuid}",
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "id" => @project.uuid,
              "headless" => true,
              # No wrapper padding — the show page already pads this content area.
              "wrapper_class" => "",
              "locale" => L10n.current_content_lang(),
              # Forward the viewer so the nested calendar reconstructs the same
              # user/scope across this second `live_render` hop.
              "current_user_uuid" =>
                assigns[:phoenix_kit_current_user] && assigns[:phoenix_kit_current_user].uuid,
              # Forward the emit contract too (see the gantt tab above).
              "mode" => @embed_mode,
              "pubsub_topic" => @embed_pubsub_topic,
              "frame_ref" => @embed_frame_ref,
              "host_ref" => assigns[:embed_host_ref],
              # Its task views open in this page's drawer, where this page
              # runs their next step.
              "step_intents" => @project.uuid
            }))}
        <% end %>
      </div>
      </div>
      </div>

      <%!-- Contributed extension tab panes — live_render with the hub's
           embed-session contract, lazy-mounted on first open and kept
           mounted (the gantt/calendar pattern) so tab state survives
           switching. Rendered OUTSIDE the tasks gate: a tasks-off project
           still shows its Client/Sites/… tabs. --%>
      <%= for tab <- @ext_tabs do %>
        <%!-- Every tab fills the window from where it starts, as the
             Tasks tab's views do, so whatever the host puts under this
             page sits in the same place on every tab (the boss,
             2026-11-02). --%>
        <div
          :if={MapSet.member?(@ext_mounted, tab.id)}
          id={"project-ext-pane-#{tab.id}-#{@project.uuid}"}
          phx-hook="PkpTabScroll" data-pkp-fill data-active="1"
          class={["min-h-0 sm:overflow-y-auto sm:overscroll-contain", @active_tab != tab.id && "hidden"]}
        >
          <%!-- An "Add to project…" pick changes the id, so the tab mounts
               again with the intent in its session (read only at mount). --%>
          <% intent = Map.get(@ext_intent, tab.id) %>
          {live_render(@socket, tab.lv,
            id: "ext-tab-#{tab.id}-#{@project.uuid}" <> if(intent, do: "-add#{intent}", else: ""),
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "intent" => if(intent, do: "add"),
              "project_uuid" => @project.uuid,
              "ext_key" => tab.ext_key,
              "instance_key" => "default",
              "config" => tab.config,
              "can_write" => ext_tab_can_write(assigns, tab),
              "can_write_restored" => ext_tab_can_write_restored(assigns, tab),
              "locale" => L10n.current_content_lang(),
              "wrapper_class" => "",
              "current_user_uuid" =>
                assigns[:phoenix_kit_current_user] && assigns[:phoenix_kit_current_user].uuid,
              "mode" => @embed_mode,
              "pubsub_topic" => @embed_pubsub_topic,
              "frame_ref" => @embed_frame_ref,
              "host_ref" => assigns[:embed_host_ref],
              # Where the host's own pages are, for a tab that wants to send
              # someone there (the CRM's "add a task from this meeting")
              # without naming this module's routes itself.
              "host_paths" => %{"new_task" => Paths.new_assignment(@project.uuid)}
            }))}
        </div>
      <% end %>

      <%!-- ── The Comments tab ── the project's own thread, inline (task
           threads keep the drawer the row icons open). Switched by the
           project's Discussions extension. --%>
      <div
        :if={@project_thread?}
        id={"project-comments-pane-#{@project.uuid}"}
        phx-hook="PkpTabScroll" data-pkp-fill data-active="1"
        class={["min-h-0 sm:overflow-y-auto sm:overscroll-contain", top_tab != :comments && "hidden"]}
      >
        <%= if @project_thread? and top_tab == :comments and comments_available?() do %>
          <.live_component
            module={PhoenixKitComments.Web.CommentsComponent}
            id={"comments-tab-project-#{@project.uuid}"}
            text_transform={&PhoenixKitProjects.RefText.comment_text/2}
            composer_start_open={true}
            resource_type="project"
            resource_uuid={@project.uuid}
            current_user={comment_user(assigns)}
            show_title={false}
            show_likes={false}
          />
        <% end %>
      </div>

      <%!-- ── The All comments tab ── every comment on the project's tasks,
           newest first, each under its task (which opens the task's
           view); a task can be picked, the project's own thread mixed in. --%>
      <div
        :if={@all_comments?}
        id={"project-all-comments-#{@project.uuid}"}
        phx-hook="PkpTabScroll" data-pkp-fill data-active="1"
        class={["min-h-0 sm:overflow-y-auto sm:overscroll-contain", top_tab != :all_comments && "hidden"]}
      >
        <form
          id={"all-comments-filter-#{@project.uuid}"}
          phx-change="all_comments_filter"
          class="flex flex-wrap items-center gap-3 mb-3"
        >
          <.select
            id={"all-comments-task-#{@project.uuid}"}
            name="task"
            value={@all_comments_task}
            class="select-sm w-auto max-w-xs"
            aria-label={gettext("Task")}
            options={
              [{gettext("All tasks"), ""}] ++
                Enum.map(@assignments, &{Assignment.label(&1, L10n.current_content_lang()), &1.uuid})
            }
          />
          <.checkbox
            :if={@all_comments_task == ""}
            id={"all-comments-project-#{@project.uuid}"}
            name="project"
            value="true"
            checked={@all_comments_project?}
            label={gettext("Include the project's own comments")}
            class="checkbox-sm"
            wrapper_class="gap-2"
          />
        </form>
        <% by_uuid = Map.new(@assignments, &{&1.uuid, &1}) %>
        <p :if={@all_comments == []} class="text-sm text-base-content/60 py-6 text-center">
          {gettext("No comments yet.")}
        </p>
        <ul class="flex flex-col gap-3">
          <li :for={c <- @all_comments} class="rounded-box border border-base-200 p-3 flex flex-col gap-1.5">
            <div class="flex flex-wrap items-center gap-2 text-xs text-base-content/60">
              <span class="font-medium text-base-content">
                {c.author_display_name || (c.user && PhoenixKit.Users.Auth.User.display_name(c.user)) || gettext("Someone")}
              </span>
              <.time_ago datetime={c.inserted_at} />
              <% task = c.resource_type == "assignment" && by_uuid[c.resource_uuid] %>
              <%= if task do %>
                <.ref_chip ref={Refs.task_ref(@project.key, task.number)} />
                <.smart_link
                  navigate={Paths.view_assignment(task.project_uuid, task.uuid)}
                  emit={{PhoenixKitProjects.Web.AssignmentViewLive, view_session(task)}}
                  embed_mode={@embed_mode}
                  class="inline-flex items-center gap-1.5 min-w-0 link link-hover"
                  title={gettext("View the task")}
                >
                  <span class="truncate">{Assignment.label(task, L10n.current_content_lang())}</span>
                </.smart_link>
              <% else %>
                <span class="badge badge-ghost badge-sm">{gettext("Project")}</span>
              <% end %>
            </div>
            <p class="text-sm whitespace-pre-line break-words line-clamp-6">{comment_text(c.content)}</p>
          </li>
        </ul>
      </div>

      <%!-- ── The History tab ── the project told as it happened
           (`ProjectHistoryLive`, lazily mounted and then kept, like the
           Timeline). The raw audit log stays on ⋮ → Activity. --%>
      <div
        :if={not @is_template and @fx.tasks}
        id={"project-history-pane-#{@project.uuid}"}
        phx-hook="PkpTabScroll" data-pkp-fill data-active="1"
        class={["min-h-0 sm:overflow-y-auto sm:overscroll-contain", top_tab != :history && "hidden"]}
      >
        <%= if @history_mounted? do %>
          {live_render(@socket, PhoenixKitProjects.Web.ProjectHistoryLive,
            id: "project-history-live-#{@project.uuid}",
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "id" => @project.uuid,
              "locale" => L10n.current_content_lang(),
              "current_user_uuid" =>
                assigns[:phoenix_kit_current_user] && assigns[:phoenix_kit_current_user].uuid,
              # The emit contract, as for the Timeline: an emit-embedded page
              # must not have its History links navigate the host away.
              "mode" => @embed_mode,
              "pubsub_topic" => @embed_pubsub_topic,
              "frame_ref" => @embed_frame_ref,
              "host_ref" => assigns[:embed_host_ref]
            }))}
        <% end %>
      </div>


      <%!-- Reopen asks why. --%>
      <% reopening = @reopen_uuid && @reopen_task %>
      <.modal :if={reopening} show on_close="close_reopen" id={"project-reopen-#{@project.uuid}"} max_width="md" close_guard={:input}>
        <:title>
          {gettext("Reopen “%{task}”",
            task: Assignment.label(reopening, L10n.current_content_lang())
          )}
        </:title>
        <.form for={%{}} id={"reopen-form-#{@project.uuid}"} phx-submit="reopen" class="flex flex-col gap-3">
          <input type="hidden" name="uuid" value={reopening.uuid} />
          <input type="hidden" name="to" value={@reopen_to} />
          <p class="text-sm text-base-content/70">
            {gettext("What is wrong or missing? Whoever works on it is told, with your words.")}
          </p>
          <%!-- Optional: a reopen without a reason is still a reopen. Leaf,
               like every comment box (the boss, 2026-11-18): the reason
               becomes the task's comment. --%>
          <.description_editor
            id={"pkp-dialog-reopen-#{@project.uuid}-#{@reopen_uuid}"}
            name="reason"
            height="140px"
            placeholder={gettext("e.g. Wall A says 3420 but the plan says 3240 — please measure it again.")}
          />
          <div class="modal-action">
            <button type="button" phx-click="close_reopen" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button type="submit" phx-disable-with={gettext("Reopening…")} class="btn btn-warning btn-sm">
              <.icon name="hero-arrow-uturn-left" class="w-4 h-4" /> {AssignmentStatusBadge.action_label(:reopen)}
            </button>
          </div>
        </.form>
      </.modal>

      <%!-- Next up: asked before a completion that hands work on
           (`next_up_for/3`). Nothing is written until Confirm. --%>
      <.modal
        :if={@next_up}
        show
        on_close="next_up_close"
        id={"project-next-up-#{@project.uuid}"}
        max_width="lg"
        close_guard={:input}
      >
        <:title>
          <%= cond do %>
            <% @next_up.mode == :release -> %>
              {gettext("Mark “%{task}” as can be started?", task: @next_up.after)}
            <% @next_up.mode == :subproject -> %>
              {gettext("“%{name}” is done. Start what comes next?", name: @next_up.after)}
            <% true -> %>
              {AssignmentStatusBadge.mark_done_question(@next_up.after, @next_up.subproject?)}
          <% end %>
        </:title>
        <% next_rows = next_up_rows(@next_up, @assignments) %>
        <% keep? = Enum.any?(next_rows, &(get_in(@next_up.can, [&1.uuid, :keep]) == true)) %>
        <.form for={%{}} id={"next-up-form-#{@project.uuid}"} phx-submit="next_up_confirm" class="flex flex-col gap-3">
          <input type="hidden" name="uuid" value={@next_up.task_uuid} />
          <% viewer = assigns[:phoenix_kit_current_user] && assigns[:phoenix_kit_current_user].uuid %>
          <%!-- Done always asks (the boss, 2026-11-18): what was done, and
               who to tell — the task's creator to start with; anyone added
               is assigned to the task too. --%>
          <%!-- The short finish: what comes next; who is told, the comment
               and each next task sit folded. --%>
          <% available = for a <- next_rows, next_up_release?(@next_up, a) or a.uuid in @next_up.passing, do: Assignment.label(a, L10n.current_content_lang()) %>
          <p
            :if={@next_up.mode == :complete and available != []}
            id={"next-up-available-#{@next_up.task_uuid}"}
            class="text-sm text-base-content/70 break-words"
          >
            {gettext("Can start next: %{tasks}", tasks: Enum.join(available, ", "))}
          </p>
          <.next_up_fold folded={@next_up.mode == :complete} rows?={next_rows != []} id={"next-up-more-#{@next_up.task_uuid}"}>
          <div :if={@next_up.mode == :complete} class="flex flex-col gap-3">
            <.description_editor
              id={"pkp-dialog-done-#{@next_up.task_uuid}"}
              name="done_note"
              value={@next_up[:done_note]}
              label={gettext("What was done, anything to know")}
              height="120px"
            />
            <div class="flex flex-col gap-1" data-next-up-tell>
              <span class="text-sm font-semibold">{gettext("Who to tell")}</span>
              <.live_component
                module={PeoplePicker}
                id={done_picker_id(@next_up.task_uuid)}
                selected={@next_up.done_keys}
                source={PhoenixKitProjects.PeopleSource}
                source_opts={%{project_uuid: @next_up.project_uuid, source: "next_up"}}
                viewer_uuid={viewer}
                can_edit={@next_up.can_assign and not @next_up.subproject?}
                can_remove
                tags={Map.get(@next_up.tags, done_picker_id(@next_up.task_uuid), %{})}
                stacked={true}
                placeholder={gettext("Add a person, team or department")}
                me_label={nil}
              />
              <p
                :if={@next_up.can_assign and not @next_up.subproject?}
                class="text-xs text-base-content/60"
              >
                {gettext("Anyone you add is assigned to the task as well and told.")}
              </p>
            </div>
          </div>
          <p :if={next_rows != []} class="text-sm text-base-content/70">
            <%= cond do %>
              <% @next_up.mode == :release -> %>
                {gettext("The people below are told it is their turn when you confirm — take off anyone who should not be notified, add anyone who should (they are assigned to it too). A comment goes along with the notification.")}
              <% @next_up.mode == :subproject and not @next_up.subproject? -> %>
                {gettext("It is done, so these tasks can start: the people below are told when you confirm, with your comment. Cancel, and they stay as they are.")}
              <% @next_up.mode == :subproject -> %>
                {gettext("Its last task is done, so these tasks can start: the people below are told when you confirm, with your comment. Cancel, and they stay as they are.")}
              <% true -> %>
                {gettext("Once it is done, these tasks can start: the people below are told when you confirm, with your comment.")}
            <% end %>
            {if keep? and @next_up.mode != :release,
              do: gettext("Press “Keep idle” on a task that should wait.")}
          </p>
          <div :for={a <- next_rows} id={"next-up-task-#{a.uuid}"} class="rounded-box border border-base-200 p-3 flex flex-col gap-2">
            <% can = Map.get(@next_up.can, a.uuid, %{release: false, comment: false}) %>
            <% release? = next_up_release?(@next_up, a) %>
            <% passing? = a.uuid in @next_up.passing %>
            <div class="flex flex-wrap items-center gap-2">
              <span class={["font-medium flex-1 min-w-0 truncate", not release? and not passing? && "line-through opacity-50"]}>
                {Assignment.label(a, L10n.current_content_lang())}
              </span>
              <%!-- One button: pressed, the task stays waiting and the row
                   greys out; pressed again, it is released with the rest. --%>
              <button
                :if={@next_up.mode in [:complete, :subproject] and can[:keep]}
                type="button"
                phx-click="next_up_toggle_idle"
                phx-value-uuid={a.uuid}
                aria-pressed={to_string(not release?)}
                class={["btn btn-xs gap-1", if(release?, do: "btn-ghost", else: "btn-neutral")]}
              >
                <.icon name={if(release?, do: "hero-pause", else: "hero-arrow-uturn-left")} class="w-3.5 h-3.5" />
                {if release?, do: gettext("Keep idle"), else: gettext("Undo")}
              </button>
            </div>

            <p
              :if={get_in(@next_up.next_on, [a.uuid, :names]) not in [nil, ""]}
              id={"next-up-on-#{a.uuid}"}
              class="text-xs text-base-content/70 [overflow-wrap:anywhere]"
            >
              {gettext("Assigned to: %{names}", names: @next_up.next_on[a.uuid].names)}
            </p>

            <%= if release? do %>
              <%!-- Who is told: the task's people to start with, every one
                   of them shown and tagged (who is who, and why); a person
                   added is assigned to it too. --%>
              <.live_component
                module={PeoplePicker}
                id={row_picker_id(a.uuid)}
                selected={Map.get(@next_up.row_keys, a.uuid, [])}
                source={PhoenixKitProjects.PeopleSource}
                source_opts={%{project_uuid: @next_up.project_uuid, source: "next_up"}}
                viewer_uuid={viewer}
                can_edit={@next_up.can_assign and is_nil(a.child_project_uuid)}
                can_remove
                tags={Map.get(@next_up.tags, row_picker_id(a.uuid), %{})}
                stacked={true}
                label={gettext("Send a notification to")}
                placeholder={gettext("Add a person, team or department")}
                me_label={nil}
              />
              <%!-- A block's own row may be empty while its first steps are not. --%>
              <% nobody = nobody_told(@next_up, a) %>
              <p :if={nobody} class="text-xs text-warning flex items-center gap-1">
                <.icon name="hero-bell-slash" class="w-3.5 h-3.5" />
                {nobody}
              </p>
            <% else %>
              <%= if passing? do %>
                <p :if={a.status == "waiting"} class="text-xs text-base-content/70">
                  {gettext("Starts when you confirm — not yours to decide.")}
                </p>
              <% else %>
                <p class="text-xs text-base-content/50 flex items-center gap-1">
                  <.icon name="hero-bell-slash" class="w-3.5 h-3.5" />
                  {gettext("Kept idle — nobody is notified.")}
                </p>
              <% end %>
            <% end %>

            <.description_editor
              :if={release? or can.comment}
              id={"pkp-dialog-next-#{a.uuid}"}
              name={"notes[#{a.uuid}]"}
              value={@next_up[:notes][a.uuid]}
              placeholder={gettext("Comment for whoever does it")}
              height="90px"
            />
          </div>
          <p :if={not @comments_enabled} class="text-xs text-base-content/60">
            {gettext("Discussions are off for this project, so a comment goes out with the notification only and is not kept on the task.")}
          </p>
          </.next_up_fold>
          <p :if={@next_up[:error]} role="alert" class="text-sm text-error break-words">
            {@next_up.error}
          </p>
          <div class="modal-action">
            <button type="button" phx-click="next_up_close" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button
              :if={@next_up.mode in [:release, :subproject]}
              type="submit"
              phx-disable-with={gettext("Saving…")}
              class="btn btn-info btn-sm"
            >
              <.icon name="hero-play-circle" class="w-4 h-4" /> {AssignmentStatusBadge.action_label(:allow_start)}
            </button>
            <button
              :if={@next_up.mode == :complete}
              type="submit"
              phx-disable-with={gettext("Saving…")}
              class="btn btn-success btn-sm"
            >
              <.icon name="hero-check" class="w-4 h-4" /> {gettext("Mark done")}
            </button>
          </div>
        </.form>
      </.modal>

      <%!-- Start-project modal — date editable so the user can backdate
           an already-running project or queue a future start. The
           form's `phx-change="noop"` prevents the LV from rebuilding
           the changeset on each keystroke (no live validation needed
           for a single date input); submit goes via `phx-submit`. --%>
      <.modal :if={@start_modal_open} show on_close="close_start_modal" id={"project-start-#{@project.uuid}"} max_width="md">
        <:title>{gettext("Start project")}</:title>
            <p class="text-sm text-base-content/70 mt-1">
              {gettext("Pick the date and time this project starts. Defaults to right now; backdate it if work began earlier, or pick a future moment if you're queueing it up.")}
            </p>

            <.form id={"start-project-form-#{@project.uuid}"} for={@start_form} phx-submit="confirm_start_project" class="flex flex-col gap-3 mt-4">
              <.datetime_input id={"start-project-at-#{@project.uuid}"} field={@start_form[:start_at]} label={gettext("Start date and time")} required />

              <div class="modal-action">
                <button
                  type="button"
                  phx-click="close_start_modal"
                  class="btn btn-ghost btn-sm"
                >
                  {gettext("Cancel")}
                </button>
                <button
                  type="submit"
                  phx-disable-with={gettext("Starting…")}
                  class="btn btn-success btn-sm"
                >
                  <.icon name="hero-play" class="w-4 h-4" /> {gettext("Start project")}
                </button>
              </div>
            </.form>
      </.modal>

      <%!-- The page's own drawer host (`:popup` mode — a router mount; an
           embed emits to its host's popup instead). Every "Add task" /
           "Edit" / "More options" on this page opens the form here as a
           centred dialog over the plan (the boss, 2026-11-18: no right-hand
           sheet); saves close it and the list reloads through the content
           broadcast it already listens to. --%>
      <%= if @embed_mode == :popup and is_binary(@project.uuid) do %>
        {live_render(@socket, PhoenixKitProjects.Web.PopupHostLive,
          id: "project-popup-#{@project.uuid}",
          session: PhoenixKitProjects.Web.CSP.nested_session(%{
            "pubsub_topic" => @embed_pubsub_topic,
            "placement" => "center",
            "max_width" => "5xl",
            "open" => popup_open(assigns),
            # The page's own address is ours: the open task rides in it.
            "url_param" => "task",
            "wrapper_class" => "contents",
            "locale" => L10n.current_content_lang(),
            "current_user_uuid" =>
              assigns[:phoenix_kit_current_user] && assigns[:phoenix_kit_current_user].uuid
          }))}
      <% end %>
      <.confirm_action_modal confirm={assigns[:confirm_action]} />
      <.move_project_modal move={assigns[:move_project]} />
    </div>
    """
  end

  # ── Status from the ⋮ menu (the boss, 2026-10-31) ───────────────────
  #
  # "‹ Change status" opens a side list of the statuses inside the row's
  # menu — on hover, or on a press (touch, keyboard; the module's JS keeps
  # the menu open for that press). One press on a status runs it as the
  # popup did (`set_status`, its step's own gate and dialogs).
  #
  # Not on focus alone: the core menu focuses its first item as it opens,
  # and the list was open before anyone asked (the boss, 2026-11-02). Focus
  # opens it only when it is the keyboard's (`:focus-visible`). The ‹ sits
  # on the side the list opens to. On a phone there is no room beside the menu:
  # the list is drawn in it, under its entry, on a press only.
  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  attr(:choices, :list, required: true)
  attr(:hints, :map, default: %{})
  attr(:shown, :string, default: nil)

  defp status_submenu(assigns) do
    ~H"""
    <li role="none" class="relative group/pkpsub" data-pkp-submenu>
      <button
        type="button"
        role="menuitem"
        aria-haspopup="menu"
        aria-expanded="false"
        data-pkp-submenu-toggle
        class="flex items-center gap-2 px-3 py-2 max-sm:min-h-11 rounded-lg text-sm w-full text-left hover:bg-base-200 transition-colors cursor-pointer"
      >
        <.icon name="hero-chevron-left" class="w-4 h-4 shrink-0 opacity-70 max-sm:-rotate-90 max-sm:group-data-[open]/pkpsub:rotate-90" />
        <span class="flex-1">{pgettext("task action", "Change status")}</span>
      </button>
      <ul
        role="menu"
        data-pkp-submenu-list
        class={[
          "hidden absolute right-full top-0 min-w-[11rem] rounded-box bg-base-100",
          "border border-base-200 shadow-xl p-1 z-10",
          "sm:group-hover/pkpsub:block group-data-[open]/pkpsub:block",
          # As wide as the menu, and no part of what makes it wide.
          "max-sm:static max-sm:w-0 max-sm:min-w-full max-sm:ps-4 max-sm:border-0 max-sm:shadow-none",
          "max-sm:[overflow-wrap:anywhere]"
        ]}
      >
        <.status_menu_items a={@a} dom={@dom} choices={@choices} hints={@hints} shown={@shown} />
      </ul>
    </li>
    """
  end

  attr(:a, :map, required: true)
  attr(:dom, :string, required: true)
  attr(:choices, :list, required: true)
  attr(:id_prefix, :string, default: "status-menu")
  # `%{status => hint}` (`Web.GateHints`): a step held back says why, and is
  # off when this project holds it.
  attr(:hints, :map, default: %{})

  # What the row's badge reads when the hints cannot tell: a held block.
  attr(:shown, :string, default: nil)

  # The status marked as current is the one the badge reads; neither it nor
  # the stored one can be picked, so no held step is stored as waiting.
  defp status_menu_items(assigns) do
    assigns =
      assign(
        assigns,
        :shown,
        assigns.shown || GateHints.shown_status(assigns.hints, assigns.a.status)
      )

    ~H"""
    <li :for={status <- @choices} role="none">
      <% hint = Map.get(@hints, status) %>
      <% off? = status in [@a.status, @shown] or held_step?(hint) %>
      <button
        type="button"
        id={"#{@id_prefix}-#{@dom}-#{status}"}
        role="menuitem"
        aria-checked={to_string(status == @shown)}
        aria-describedby={hint && "#{@id_prefix}-hint-#{@dom}-#{status}"}
        class="flex items-center gap-2 px-3 py-2 max-sm:min-h-11 rounded-lg text-sm w-full text-left hover:bg-base-200 transition-colors cursor-pointer aria-disabled:cursor-default aria-disabled:hover:bg-transparent"
        {item_action(off?,
          "phx-click": "set_status",
          "phx-value-uuid": @a.uuid,
          "phx-value-status": status,
          "phx-value-from": @a.status
        )}
      >
        <span class={["inline-block w-2.5 h-2.5 rounded-full shrink-0", AssignmentStatusBadge.color(status)]}></span>
        <span class="flex-1 min-w-0">
          {AssignmentStatusBadge.label(status, Assignment.subproject?(@a))}
          <.step_waits :if={hint} id={"#{@id_prefix}-hint-#{@dom}-#{status}"} text={hint.text} />
        </span>
        <.icon :if={status == @shown} name="hero-check" class="w-4 h-4 text-primary" />
      </button>
    </li>
    """
  end

  @list_events [
    :assignment_created,
    :assignment_updated,
    :assignment_deleted,
    :assignment_reordered,
    :dependency_added,
    :dependency_removed
  ]

  # A burst of list changes already waiting (a deleted branch announces
  # each of its rows) is one reload, not one per message: the reload reads
  # the whole list, so the ones taken here have nothing left to add.
  # At most a few hundred at once: a steady stream must not keep the
  # reload (or the other messages queued behind it) waiting (codex).
  defp drain_list_changes(left \\ 500)
  defp drain_list_changes(0), do: :ok

  defp drain_list_changes(left) do
    receive do
      {:projects, event, _payload} when event in @list_events -> drain_list_changes(left - 1)
    after
      0 -> :ok
    end
  end

  # The parent a drop names: none (top level) or a task row of this project
  # — never a sub-project row, which holds no task rows.
  defp drop_parent(nil, _own), do: {:ok, nil}
  defp drop_parent("", _own), do: {:ok, nil}

  defp drop_parent(uuid, own) when is_binary(uuid) do
    case own.(uuid) do
      %Assignment{} = p -> if Assignment.subproject?(p), do: :error, else: {:ok, p.uuid}
      _ -> :error
    end
  end

  defp drop_parent(_, _own), do: :error

  defp drop_after(nil, _own), do: {:ok, nil}
  defp drop_after("", _own), do: {:ok, nil}
  defp drop_after("last", _own), do: {:ok, :last}

  defp drop_after(uuid, own) when is_binary(uuid) do
    case own.(uuid) do
      %Assignment{uuid: u} -> {:ok, u}
      _ -> :error
    end
  end

  defp drop_after(_, _own), do: :error

  defp assigns_folded(socket), do: socket.assigns[:outline_folded] || MapSet.new()
end
