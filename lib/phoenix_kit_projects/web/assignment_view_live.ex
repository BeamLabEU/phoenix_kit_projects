defmodule PhoenixKitProjects.Web.AssignmentViewLive do
  @moduledoc """
  A task's view: what it is, where it stands, what it waits on and what
  it unlocks, its subtasks, and its conversation — for reading and the
  common next step. `AssignmentFormLive` stays the full edit form; "Edit"
  here swaps the drawer's frame to it, and its "Back to task" swaps back
  (`PopupHostLive`'s `:swap`). Anyone who may see the project may open a
  task's view; editing, the next step and commenting each follow their
  own permission.

  The next step ("Ready to start", "Start", "Done", "Reopen") belongs to
  the project page under the drawer — its dialogs ask who to notify and
  what to hand on — so the view asks the page for it
  (`WebHelpers.emit_intent/3`) and the page runs it as its own event.
  Only a host that said it runs them (session `"step_intents"`: the project
  whose page opened the view, or `"1"`) gets the intent;
  anywhere else — the Time page, a host's own drawer, the routed page —
  nobody would answer it, so the button is a link to the task on its
  project page, where the step and its dialogs are.

  Mount only, no `handle_params/3`: it is embedded as a drawer frame.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext
  use PhoenixKitProjects.Web.Components
  use PhoenixKit.Mentions.Live
  use PhoenixKitComments.Embed

  require Logger

  alias PhoenixKitProjects.Web.Components.AssignmentStatusBadge
  alias PhoenixKitProjects.Web.ViewGuard

  alias PhoenixKitProjects.{
    Assignees,
    Attachments,
    Authz,
    Checks,
    Extensions,
    Features,
    Gate,
    L10n,
    Labels,
    Paths,
    Projects,
    Refs,
    SystemChecks
  }

  alias Phoenix.LiveView.JS
  alias PhoenixKitProjects.{Activity, TaskNotes}
  alias PhoenixKitProjects.Hours.Format
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.{Assignment, Project, Task}
  alias PhoenixKitProjects.Web.Crumbs
  alias PhoenixKitProjects.Web.GateHints
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers

  import PhoenixKitProjects.Web.Components.TaskTimes, only: [deadline_chip: 1, planned_label: 1]
  import PhoenixKitProjects.Web.Components.DescriptionEditor, only: [description_editor: 1]
  alias PhoenixKitProjects.Web.Components.DescriptionEditor
  import PhoenixKitProjects.Web.Components.RichText, only: [rich_text: 1]
  import PhoenixKitProjects.Web.Components.TaskFiles, only: [task_files: 1]

  @default_wrapper_class "@container flex flex-col w-full mx-auto max-w-5xl px-4 py-6 gap-5"

  # The steps the project page runs for the view (`ProjectShowLive`'s
  # `:intent` handler accepts exactly these).
  @steps ~w(ask_ready start_task complete ask_reopen reopen make_idle)

  @impl true
  def mount(params, session, socket) do
    WebHelpers.maybe_put_locale(session)
    resolved = WebHelpers.resolve_action_params(params, session)

    socket =
      socket
      |> assign(
        wrapper_class: Map.get(session, "wrapper_class", @default_wrapper_class),
        embed_redirect_to: Map.get(session, "redirect_to"),
        back_to: Map.get(session, "back_to"),
        # The row's comment and notes buttons open the view on that tab
        # (the boss, 2026-11-18: one popup per task, not a second one for
        # its comments), scrolled to it.
        activity_tab: requested_tab(params, session),
        focus_activity?: requested_tab(params, session) != nil,
        desc_open?: false,
        notes_summary_preview: nil,
        renaming?: false
      )
      |> WebHelpers.assign_embed_state(session)
      |> WebHelpers.assign_embed_user(session)
      |> then(&assign(&1, step_intents: step_intents(&1, session)))
      |> then(&assign(&1, step_intents?: &1.assigns.step_intents != nil))
      |> load(resolved["project_id"], resolved["id"])

    {:ok, socket}
  end

  # ── Loading ─────────────────────────────────────────────────────────

  defp load(socket, project_id, id) when is_binary(project_id) and is_binary(id) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    project = Projects.get_project_with_assignee(project_id)
    assignment = Projects.get_assignment(id)

    # The task is re-scoped to the project named — never a foreign task
    # under this project's permission — and refusals look like not-found.
    ok? =
      match?(%Project{}, project) and match?(%Assignment{}, assignment) and
        assignment.project_uuid == project.uuid and
        WebHelpers.template_or_viewable?(project, scope) and
        Extensions.enabled?(project, "tasks")

    if ok? do
      first? = connected?(socket) and is_nil(socket.assigns[:subscribed])

      if first? do
        ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(project.uuid))
        # A library task's rename goes to the task topics only.
        ProjectsPubSub.subscribe(ProjectsPubSub.topic_tasks())
      end

      socket
      |> WebHelpers.lift_refusal()
      |> assign(subscribed: true, project: project, assignment: assignment, not_found?: false)
      # Kept through a refusal, so that the next change asks again.
      |> assign(ids: {project.uuid, assignment.uuid})
      |> WebHelpers.comment_boxes([
        "task-view-comments-#{assignment.uuid}",
        "task-view-notes-#{assignment.uuid}"
      ])
      |> then(fn s -> if first?, do: ViewGuard.attach(s, &not_found/1), else: s end)
      |> assign_view(scope)
      |> assign_title(project, assignment, scope)
      |> ask_system_checks()
    else
      not_found(socket)
    end
  end

  defp load(socket, _project_id, _id), do: not_found(socket)

  # The window asks the system's conditions of its own task in the background
  # (`SystemChecks.refresh/2`), once, when it opens: a reload of the same task
  # does not ask again. Not for a template, nor with no check switched on.
  defp ask_system_checks(%{assigns: %{system_checks_asked?: true}} = socket), do: socket

  defp ask_system_checks(socket) do
    %{project: project, assignment: assignment} = socket.assigns

    if connected?(socket) and not project.is_template and SystemChecks.worth_asking?() do
      socket
      |> assign(system_checks_asked?: true)
      |> start_async(:system_checks, fn ->
        SystemChecks.refresh([project.uuid], max_age: 20_000, only: [assignment.uuid])
      end)
    else
      socket
    end
  end

  @impl true
  def handle_async(:system_checks, {:ok, _result}, socket), do: {:noreply, socket}

  def handle_async(:system_checks, {:exit, reason}, socket) do
    Logger.warning(
      "[Projects.AssignmentViewLive] asking the system's checks failed: #{inspect(reason)}"
    )

    {:noreply, socket}
  end

  # Whether the page under the drawer runs the next step for the view. Only
  # in a drawer: the routed page has no page under it.
  defp step_intents(socket, session),
    do: if(socket.assigns[:embed_mode] == :emit, do: WebHelpers.step_intents(session))

  # Routed, the page has the admin header's trail and its own title. In a
  # drawer the host page keeps both: a frame never renames the browser tab.
  defp assign_title(socket, project, assignment, scope) do
    socket = assign(socket, page_title: Assignment.label(assignment, L10n.current_content_lang()))

    if socket.assigns[:embed_mode] == :navigate,
      do: assign(socket, Crumbs.under_project(project, scope)),
      else: WebHelpers.keep_host_title(socket)
  end

  # Still refused at a later change: said and closed already.
  defp not_found(%{assigns: %{not_found?: true}} = socket), do: socket

  defp not_found(socket) do
    socket
    |> assign(not_found?: true, project: nil, assignment: nil, page_title: gettext("Task"))
    |> WebHelpers.close_refused(gettext("Task not found."), Paths.projects())
  end

  # No ids: refused at mount, which is final.
  defp reload(%{assigns: %{ids: {p, a}}} = socket), do: load(socket, p, a)

  defp reload(socket), do: socket

  # The page under the window runs the step, and a refusal it says lands under
  # the window (a dialog is on top of everything), unseen. So the rules are
  # asked here first, of the task as stored now, and a refusal is said in the
  # window itself: of a step the menu's caption already says is held, and of one
  # it cannot tell about (a step of a project above, which this window does not
  # hear close). The page still judges the step it runs, and what it refuses for
  # any other reason (the row changed meanwhile, a right taken away) is still
  # said on the page.
  #
  # The answer belongs to the click, not to the task: it is kept while the
  # task stays in the status it was judged in (other events of the project
  # reload the window often) and dropped when the task moves.
  defp held_refusal(socket, step) when step in ~w(start_task complete ask_ready) do
    %Assignment{uuid: uuid} = socket.assigns.assignment

    with %Assignment{} = fresh <- Projects.get_assignment(uuid),
         [_ | _] = reasons <- held_by(fresh, step) do
      %{
        status: fresh.status,
        text: Projects.refusal_text(reasons, socket.assigns[:phoenix_kit_current_scope])
      }
    else
      _ -> nil
    end
  end

  defp held_refusal(_socket, _step), do: nil

  # A release is held by the order alone, a start and a close by both. The
  # system's conditions are asked first: what is said is what is open now.
  defp held_by(a, "ask_ready"),
    do: a.project_uuid |> Gate.order_refusals([a]) |> Map.get(a.uuid, [])

  defp held_by(a, step) do
    to = if step == "complete", do: "done", else: "in_progress"
    :ok = SystemChecks.before_move(a, to)
    Gate.transition_refusals(a.project_uuid, a, to)
  end

  defp kept_refusal(%{status: status} = refusal, %Assignment{status: status}), do: refusal
  defp kept_refusal(_refusal, _assignment), do: nil

  # What holds the task's start and close back, said in advance in the status
  # menu: only this task's, and only where the menu is drawn (the host runs
  # the step and the viewer may move the task).
  defp row_hints(project, rows, a, scope),
    do:
      project
      |> GateHints.build(rows, scope, only: a.uuid)
      |> Map.fetch!(:rows)
      |> Map.get(a.uuid, %{})

  # Said in the status menu only where the menu is drawn.
  defp step_hints(socket, project, fx, hints, a, scope) do
    if socket.assigns[:step_intents?] == true and may_step?(fx, project, scope, a),
      do: hints,
      else: %{}
  end

  defp assign_view(socket, scope) do
    %{project: project, assignment: a} = socket.assigns
    fx = Features.gates(project)
    rows = Projects.list_assignments(project.uuid)
    by_uuid = Map.new(rows, &{&1.uuid, &1})
    {waits_on, unlocks} = connections(fx, project, a, by_uuid)
    threads = threads(project, a)

    files =
      if project.is_template, do: [], else: Attachments.list_task_files(a.uuid, inline: false)

    checks = Checks.list(a.uuid)
    hints = row_hints(project, rows, a, scope)

    assign(socket,
      gate_hints: step_hints(socket, project, fx, hints, a, scope),
      shown_status: GateHints.shown_status(hints, a.status),
      step_refusal: kept_refusal(socket.assigns[:step_refusal], a),
      # A refused tick, said in the window (it draws no flash); a reload
      # (the task changed, a tick written) is a new look: it goes.
      check_error: nil,
      can_clear?: Authz.settings?(scope),
      checks: checks,
      check_names: Checks.names(checks),
      checks_closed?: Checks.closed?(a),
      files: files,
      file_urls: Attachments.download_urls(Enum.map(files, & &1.file)),
      fx: fx,
      ref: Refs.task_ref(project.key, a.number),
      parent: a.parent_uuid && by_uuid[a.parent_uuid],
      back_task: socket.assigns[:back_to] && by_uuid[socket.assigns.back_to],
      waits_on: waits_on,
      unlocks: unlocks,
      subtasks: rows |> Enum.filter(&(&1.parent_uuid == a.uuid)) |> Enum.sort_by(& &1.position),
      labels: labels(fx, a),
      faces: if(fx.assignees, do: Assignees.faces([a])[a.uuid]),
      logged: if(fx.ledger, do: logged(project, a)),
      threads: threads,
      history: history(project, a),
      activity_tab: socket.assigns[:activity_tab] || if(threads, do: "comments", else: "history"),
      can_edit?: Authz.can?(scope, project, :edit_tasks) and not project.is_template,
      can_step?: may_step?(fx, project, scope, a),
      # The project's "who may comment" floor, or the task's own assignee
      # (`assignee_access`): without it the threads are read-only (the
      # comments component takes a nil user as a reader).
      may_comment?: Authz.can?(scope, project, :comment, a),
      notes_summary_preview: notes_summary_preview(a),
      # `@` in the comments offers the task's people first, then the
      # project's members (item 21) — read once per load, not per render.
      mention_people:
        if(threads, do: PhoenixKitProjects.CommentMentions.people(project, a), else: []),
      can_rename?: can_rename?(scope, project, a)
    )
  end

  # What it waits on (open ones first) and what it unlocks, as the task
  # rows of this project.
  defp connections(%{dependencies: true}, project, a, by_uuid) do
    deps = Projects.list_all_dependencies([project.uuid])
    waits_on = for d <- deps, d.assignment_uuid == a.uuid, r = by_uuid[d.depends_on_uuid], do: r
    unlocks = for d <- deps, d.depends_on_uuid == a.uuid, r = by_uuid[d.assignment_uuid], do: r
    {Enum.sort_by(waits_on, &open_first/1), Enum.sort_by(unlocks, & &1.position)}
  end

  defp connections(_fx, _project, _a, _by_uuid), do: {[], []}

  defp labels(%{labels: true}, a),
    do: Map.get(Labels.labels_for_assignments([a.uuid]), a.uuid, [])

  defp labels(_fx, _a), do: []

  defp may_step?(fx, project, scope, a),
    do: fx.tasks and not project.is_template and Authz.can?(scope, project, :update_status, a)

  # Open prerequisites first: they are what holds the task up.
  defp open_first(%Assignment{status: "done", position: p}), do: {1, p}
  defp open_first(%Assignment{position: p}), do: {0, p}

  defp logged(project, a) do
    totals =
      PhoenixKitProjects.Hours.summary(
        PhoenixKitProjects.Hours.filters(project_uuids: [project.uuid], assignment_uuid: a.uuid)
      ).totals

    if (totals.minutes || 0) + (totals.ai_minutes || 0) > 0, do: totals
  rescue
    _ -> nil
  end

  # The task's discussion and the agent's notes: the comments module and
  # the project's Discussions both on, as in the form.
  defp threads(%Project{is_template: false} = project, a) do
    if Code.ensure_loaded?(PhoenixKitComments) and PhoenixKitComments.enabled?() and
         Extensions.enabled?(project, "discussions") do
      %{
        comments: PhoenixKitComments.count_comments("assignment", a.uuid, status: "published"),
        notes:
          PhoenixKitComments.count_comments(PhoenixKitProjects.TaskNotes.resource_type(), a.uuid,
            status: "published"
          )
      }
    end
  rescue
    _ -> nil
  end

  defp threads(_project, _a), do: nil

  defp recount_threads(
         %{assigns: %{project: %Project{} = project, assignment: %Assignment{} = a}} = socket
       ),
       do: assign(socket, :threads, threads(project, a))

  defp recount_threads(socket), do: socket

  # The pencil beside the title (the boss, 2026-11-18: the title on the
  # list only opens the task, so renaming moved in here). The same rules as
  # renaming a card's title: a one-off task with `:edit_tasks`, a library
  # task with the library right too, and only while the title shown is the
  # task's own (a translated title is edited in the form's language tab).
  defp can_rename?(scope, %Project{is_template: false} = project, %Assignment{
         task: %Task{} = task
       }) do
    Authz.can?(scope, project, :edit_tasks) and
      (task.ad_hoc == true or Authz.manage_library?(scope)) and
      Task.localized_title(task, L10n.current_content_lang()) == task.title
  end

  defp can_rename?(_scope, _project, _a), do: false

  defp maybe_rename(%Task{title: title} = task, title), do: {:ok, task}
  defp maybe_rename(task, title), do: Projects.update_task(task, %{"title" => title})

  # The right asked at the write, against the project as stored now.
  defp may_edit_now?(%{assigns: %{project: %Project{uuid: uuid}}} = socket) do
    case Projects.get_project(uuid) do
      %Project{is_template: false} = project ->
        Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :edit_tasks)

      _ ->
        false
    end
  end

  defp may_edit_now?(_socket), do: false

  # `may_step?/4` against the project and the task as stored now. A task
  # moved to another project since the window opened (`TaskConversion`) is
  # not this project's any more: the rights asked here were its old ones.
  defp may_step_now?(
         %{assigns: %{project: %Project{uuid: uuid}, assignment: %{uuid: a_uuid}}} = socket
       ) do
    with %Project{} = project <- Projects.get_project(uuid),
         %Assignment{project_uuid: ^uuid} = a <- Projects.get_assignment(a_uuid) do
      may_step?(Features.gates(project), project, socket.assigns[:phoenix_kit_current_scope], a)
    else
      _ -> false
    end
  end

  defp may_step_now?(_socket), do: false

  defp requested_tab(params, session) do
    tab = (is_map(params) && params["tab"]) || Map.get(session, "tab")
    if tab in ~w(comments history notes), do: tab
  end

  # The latest summary an agent or a redirect left, for "Use as
  # description" (nil when the description is already it, or none).
  defp notes_summary_preview(a) do
    description = a.description || (match?(%Task{}, a.task) && a.task.description) || nil

    case TaskNotes.display_summary(description, TaskNotes.latest(a.uuid)) do
      %{source: source, text: text} when source in [:redirect, :agent] -> text
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp history(%Project{is_template: false} = project, a) do
    PhoenixKitProjects.History.list(project, task: a.uuid).entries
  rescue
    e ->
      Logger.warning("[Projects] task view history failed: #{inspect(e.__struct__)}")
      []
  end

  defp history(_project, _a), do: []

  # ── Events ──────────────────────────────────────────────────────────

  @impl true
  def handle_event("close", _params, socket) do
    {:noreply, WebHelpers.close_or_navigate(socket, project_path(socket))}
  end

  # The full form: in the same drawer (and back here after), or its page.
  def handle_event("edit", _params, %{assigns: %{can_edit?: true}} = socket) do
    %{project: project, assignment: a} = socket.assigns

    if socket.assigns.embed_mode == :emit do
      WebHelpers.emit_swap(
        socket,
        PhoenixKitProjects.Web.AssignmentFormLive,
        WebHelpers.with_step_intents(
          %{
            "live_action" => "edit",
            "project_id" => project.uuid,
            "id" => a.uuid,
            "from_view" => "1"
          },
          socket
        )
      )

      {:noreply, socket}
    else
      {:noreply, push_navigate(socket, to: Paths.edit_assignment(project.uuid, a.uuid))}
    end
  end

  # Another task of this project (a connection, a subtask, the parent):
  # its view in the same drawer, with a way back to this one.
  def handle_event("open_task", %{"uuid" => uuid}, socket) when is_binary(uuid) do
    %{project: project, assignment: a} = socket.assigns

    case Projects.get_assignment(uuid) do
      %Assignment{project_uuid: p} when p == project.uuid ->
        if socket.assigns.embed_mode == :emit do
          WebHelpers.emit_swap(
            socket,
            __MODULE__,
            WebHelpers.with_step_intents(
              %{"project_id" => project.uuid, "id" => uuid, "back_to" => a.uuid},
              socket
            )
          )

          {:noreply, socket}
        else
          {:noreply, push_navigate(socket, to: Paths.view_assignment(project.uuid, uuid))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # The next step, run by the page under the drawer. Its dialogs take over,
  # so the view steps aside — except for Start, which has no dialog: the
  # view stays and shows the new status, or, when the rules say no to a step,
  # the reason (`held_refusal/2`). Only where a page runs it: anywhere else the
  # button is a link and this event is never sent.
  def handle_event(
        "step",
        %{"step" => step} = params,
        %{assigns: %{can_step?: true, step_intents?: true, assignment: %Assignment{}}} = socket
      )
      when step in @steps do
    case held_refusal(socket, step) do
      nil ->
        extra = if to = params["to"], do: %{to: to}, else: %{}
        WebHelpers.emit_intent(socket, step, socket.assigns.assignment.uuid, extra)
        socket = assign(socket, step_refusal: nil)

        if step in ~w(start_task reopen make_idle),
          do: {:noreply, socket},
          else: {:noreply, WebHelpers.close_or_navigate(socket, project_path(socket))}

      refusal ->
        {:noreply, assign(socket, step_refusal: refusal)}
    end
  end

  # A condition ticked here (or taken back): for the task this window shows,
  # by someone who may move it: `:update_status` on this task, asked again
  # here of the task and project as stored now (what the window showed may
  # be old). No page runs it, so this works with or without one under the
  # drawer; a condition of another task answers `:stale` and nothing is
  # written.
  def handle_event(
        event,
        %{"check_uuid" => check_uuid},
        %{assigns: %{assignment: %{uuid: uuid}}} = socket
      )
      when event in ~w(tick_check untick_check) do
    if may_step_now?(socket) do
      opts = [assignment_uuid: uuid, actor_uuid: Activity.actor_uuid(socket)]

      result =
        if event == "tick_check",
          do: Checks.tick(check_uuid, opts),
          else: Checks.untick(check_uuid, opts)

      case result do
        {:ok, _check} ->
          # A tick can be what the refusal asked for: it is judged anew on
          # the next click.
          {:noreply, socket |> assign(step_refusal: nil, check_error: nil) |> reload()}

        {:error, reason} when is_atom(reason) ->
          {:noreply, assign(socket, check_error: Checks.error_message(reason))}

        {:error, _changeset} ->
          {:noreply, assign(socket, check_error: gettext("Could not save the tick."))}
      end
    else
      {:noreply, socket}
    end
  end

  # The system's tick taken back where its check is switched off or not
  # offered (`Checks.clear_system_tick/2`): by someone who may move the task
  # (as above) AND may change the module's settings, both asked now.
  def handle_event(
        "clear_system_tick",
        %{"check_uuid" => check_uuid},
        %{assigns: %{assignment: %{uuid: uuid}}} = socket
      ) do
    cond do
      not may_step_now?(socket) ->
        {:noreply, socket}

      not Authz.settings?(socket.assigns[:phoenix_kit_current_scope]) ->
        {:noreply, assign(socket, check_error: Checks.error_message(:system_rights))}

      true ->
        result =
          Checks.clear_system_tick(check_uuid,
            assignment_uuid: uuid,
            actor_uuid: Activity.actor_uuid(socket),
            system_rights?: true
          )

        case result do
          {:ok, _check} ->
            {:noreply, socket |> assign(step_refusal: nil, check_error: nil) |> reload()}

          {:error, reason} when is_atom(reason) ->
            {:noreply, assign(socket, check_error: Checks.error_message(reason))}

          {:error, _changeset} ->
            {:noreply, assign(socket, check_error: gettext("Could not save the tick."))}
        end
    end
  end

  def handle_event("activity_tab", %{"tab" => tab}, socket)
      when tab in ~w(comments history notes) do
    {:noreply, assign(socket, activity_tab: tab)}
  end

  # "No, that's wrong — do X": a redirect note, the API's first answer to
  # the next agent. Moved here from the page's separate notes popup; the
  # same right as there (`:edit_tasks`), read again at the write.
  def handle_event("save_redirect", params, socket) do
    with true <- may_edit_now?(socket),
         a = socket.assigns.assignment,
         {:ok, fields} <- TaskNotes.validate(Map.take(params, ~w(summary content)), "redirect"),
         {:ok, _} <-
           TaskNotes.create(a, fields,
             user_uuid: Activity.actor_uuid(socket),
             kind: "redirect",
             metadata: %{"via" => "web"}
           ) do
      Activity.log("projects.assignment_redirected",
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "assignment",
        resource_uuid: a.uuid,
        metadata: %{"summary" => fields.summary}
      )

      {:noreply,
       socket
       |> assign(notes_summary_preview: notes_summary_preview(a))
       |> put_flash(:info, gettext("Direction set."))}
    else
      {:error, %{"summary" => _}} ->
        {:noreply, put_flash(socket, :error, gettext("Write one line for the new direction."))}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Could not set the direction."))}
    end
  end

  # The latest summary becomes the task's description — a person's act,
  # logged as machine-made text adopted.
  def handle_event("adopt_summary", _params, socket) do
    a = socket.assigns.assignment

    with true <- may_edit_now?(socket),
         # The same rule as the button: only while the task has no
         # description of its own (codex, 2026-11-19).
         # A one-off task's description lives on its task.
         description = a.description || (match?(%Task{}, a.task) && a.task.description) || nil,
         %{text: text, source: source} when is_binary(text) and source != :description <-
           TaskNotes.display_summary(description, TaskNotes.latest(a.uuid)),
         {:ok, _} <- Projects.update_assignment_form(a, %{"description" => text}) do
      Activity.log("projects.assignment_updated",
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "assignment",
        resource_uuid: a.uuid,
        metadata: %{"description_from" => to_string(source), "machine_made" => source == :agent}
      )

      {:noreply,
       socket
       |> assign(notes_summary_preview: nil)
       |> put_flash(:info, gettext("Description set from the latest summary."))}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Nothing to adopt."))}
    end
  end

  def handle_event("rename_start", _params, %{assigns: %{can_rename?: true}} = socket),
    do: {:noreply, assign(socket, renaming?: true)}

  def handle_event("rename_cancel", _params, socket),
    do: {:noreply, assign(socket, renaming?: false)}

  def handle_event("rename_save", %{"title" => title}, socket) when is_binary(title) do
    title = title |> String.replace(~r/\s+/u, " ") |> String.trim()
    a = socket.assigns.assignment
    scope = socket.assigns[:phoenix_kit_current_scope]

    with true <- title != "",
         %Project{} = project <- Projects.get_project(socket.assigns.project.uuid),
         %Assignment{task: %Task{} = task} = fresh <- Projects.get_assignment(a.uuid),
         true <- can_rename?(scope, project, fresh),
         {:ok, _} <- maybe_rename(task, title) do
      Activity.log("projects.assignment_updated",
        actor_uuid: Activity.actor_uuid(socket),
        resource_type: "assignment",
        resource_uuid: a.uuid,
        metadata: %{"fields" => ["title"]}
      )

      {:noreply,
       socket
       |> assign(renaming?: false)
       |> load(socket.assigns.project.uuid, a.uuid)}
    else
      false when title == "" ->
        {:noreply, assign(socket, renaming?: false)}

      _ ->
        {:noreply,
         socket
         |> assign(renaming?: false)
         |> put_flash(:error, gettext("Could not rename the task."))}
    end
  end

  # A crafted save with no title, or not a string: nothing to rename (zai,
  # 2026-11-19).
  def handle_event("rename_save", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_desc", _params, socket),
    do: {:noreply, assign(socket, desc_open?: not socket.assigns.desc_open?)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # ── Live updates ────────────────────────────────────────────────────

  # What the window reads itself again for, beside a deleted task.
  @reload_events [
    :assignment_created,
    :assignment_updated,
    :assignment_reordered,
    :dependency_added,
    :dependency_removed,
    :project_updated,
    :project_features_changed,
    :project_modules_changed,
    :project_labels_changed,
    # An archived project's tasks are read-only: the controls go, and come back.
    :project_archived,
    :project_unarchived,
    :work_logged,
    # The viewer's own seat may be the one that changed.
    :project_members_changed,
    :project_grants_changed
  ]

  @impl true
  def handle_info({:projects, :assignment_deleted, %{uuid: uuid}}, socket) do
    if match?(%Assignment{uuid: ^uuid}, socket.assigns[:assignment]),
      do: {:noreply, WebHelpers.close_deleted(socket, :assignment, uuid, project_path(socket))},
      else: handle_info({:projects, :assignment_reordered, %{}}, socket)
  end

  # The task goes with its project, and only the project is announced.
  def handle_info(
        {:projects, :project_deleted, %{uuid: uuid}},
        %{assigns: %{assignment: %Assignment{project_uuid: uuid} = a}} = socket
      ),
      do: {:noreply, WebHelpers.close_deleted(socket, :assignment, a.uuid, Paths.projects())}

  # Announced beside `:assignment_updated` (and, for the rows a completion
  # rule ticks, beside `:assignment_reordered`), which reload already —
  # reloading on it too ran every read twice per change.
  def handle_info({:projects, :assignment_status_changed, _payload}, socket),
    do: {:noreply, socket}

  # The library task this one is made from was renamed or edited.
  def handle_info({:projects, :task_updated, %{uuid: uuid}}, socket) do
    if match?(%Assignment{task_uuid: ^uuid}, socket.assigns[:assignment]),
      do: {:noreply, reload(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:projects, event, _payload}, socket) when event in @reload_events do
    drain_changes(socket.assigns[:assignment])
    {:noreply, reload(socket)}
  end

  # A comment added or removed on this task — here (the component tells its
  # host) or anywhere else (the project topic): the tabs' counts follow.
  def handle_info({:projects, event, %{resource_uuid: uuid}}, socket)
      when event in [:comment_added, :comment_deleted] do
    if match?(%Assignment{uuid: ^uuid}, socket.assigns[:assignment]),
      do: {:noreply, recount_threads(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:comments_updated, _payload}, socket),
    do: {:noreply, recount_threads(socket)}

  # `@` and `#` in the redirect's editor.
  def handle_info({:leaf_suggest, %{editor_id: "pkp-dialog-" <> _}} = msg, socket),
    do:
      {:noreply,
       DescriptionEditor.suggest(socket, msg, %{"project" => socket.assigns.project.uuid})}

  def handle_info(msg, socket) do
    Logger.debug("[AssignmentViewLive] unexpected handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  # One act is several messages: the ones already waiting are this reload's
  # too, except that the window's own task was deleted. A bounded number, so
  # that a steady stream does not keep the reload waiting.
  defp drain_changes(own, left \\ 500)
  defp drain_changes(_own, 0), do: :ok

  defp drain_changes(own, left) do
    receive do
      {:projects, event, _payload} when event in @reload_events ->
        drain_changes(own, left - 1)

      {:projects, :assignment_deleted, %{uuid: uuid}} when is_nil(own) or uuid != own.uuid ->
        drain_changes(own, left - 1)
    after
      0 -> :ok
    end
  end

  defp project_path(%{assigns: %{project: %Project{uuid: uuid}}}), do: Paths.project(uuid)
  defp project_path(_socket), do: Paths.projects()

  # ── Render ──────────────────────────────────────────────────────────

  @impl true
  def render(%{not_found?: true} = assigns), do: WebHelpers.refused_frame(assigns)

  def render(assigns) do
    assigns = assign(assigns, :lang, L10n.current_content_lang())

    ~H"""
    <div class={[@wrapper_class, WebHelpers.phone_width()]} id={"task-view-#{@assignment.uuid}"}>
      <%!-- Header: where it sits, what it is, where it stands, what next. --%>
      <header class="flex flex-col gap-1.5">
        <%!-- One row, as every popup's: back, the ref pill, the name and the
             close (the boss, 2026-11-02: the status and Edit belong with the
             details below, not beside the name). --%>
        <div data-pkp-frame-head class={["flex items-center gap-2 min-w-0", @embed_mode == :emit && "pr-8"]}>
          <button
            :if={@back_task}
            type="button"
            phx-click="open_task"
            phx-value-uuid={@back_task.uuid}
            class="btn btn-ghost btn-sm btn-square shrink-0"
            title={gettext("Back to “%{task}”", task: Assignment.label(@back_task, @lang))}
            aria-label={gettext("Back to “%{task}”", task: Assignment.label(@back_task, @lang))}
          >
            <.icon name="hero-arrow-left" class="w-4 h-4" />
          </button>
          <.ref_chip :if={@ref} ref={@ref} />
          <%= if @renaming? do %>
            <form
              id={"task-view-rename-#{@assignment.uuid}"}
              phx-submit="rename_save"
              class="flex-1 min-w-0 flex items-center gap-1"
            >
              <input
                type="text"
                name="title"
                value={Assignment.label(@assignment, @lang)}
                maxlength="500"
                autocomplete="off"
                phx-mounted={JS.focus()}
                phx-keydown="rename_cancel"
                phx-key="Escape"
                aria-label={gettext("Task title")}
                class="input input-sm w-full font-semibold"
              />
              <button type="submit" class="btn btn-primary btn-sm" phx-disable-with={gettext("Saving…")}>
                {gettext("Save")}
              </button>
              <button type="button" phx-click="rename_cancel" class="btn btn-ghost btn-sm">
                {gettext("Cancel")}
              </button>
            </form>
          <% else %>
            <h2 class="flex-1 min-w-0 text-lg font-semibold leading-tight break-words">
              {Assignment.label(@assignment, @lang)}
              <button
                :if={@can_rename?}
                type="button"
                phx-click="rename_start"
                class="btn btn-ghost btn-xs btn-square align-middle ml-1 opacity-60 hover:opacity-100"
                title={gettext("Rename")}
                aria-label={gettext("Rename")}
              >
                <.icon name="hero-pencil" class="w-3.5 h-3.5" />
              </button>
            </h2>
          <% end %>
          <%!-- In a drawer the drawer has its ✕; one more here made two.
               On its own page this is the way back to the project. --%>
          <button
            :if={@embed_mode != :emit}
            type="button"
            phx-click="close"
            class="btn btn-ghost btn-sm btn-square shrink-0"
            aria-label={gettext("Close")}
          >
            <.icon name="hero-x-mark" class="w-5 h-5" />
          </button>
        </div>

        <div :if={@parent} class="flex flex-wrap items-center gap-2 text-sm">
          <span :if={@parent} class="text-base-content/60 min-w-0 truncate">
            {gettext("Part of")}
            <button
              type="button"
              phx-click="open_task"
              phx-value-uuid={@parent.uuid}
              class="link link-hover"
            >
              {Assignment.label(@parent, @lang)}
            </button>
          </span>
        </div>
      </header>

      <%!-- In a popup the header stays and only this part scrolls (Max,
           2026-11-24: on a long thread the title and the ✕ went out of
           sight); `PopupHost`'s rules read `data-pkp-view-body`. --%>
      <div data-pkp-view-body class="grid gap-6 @2xl:grid-cols-[minmax(0,1fr)_18rem] @4xl:grid-cols-[minmax(0,1fr)_20rem]">
        <%!-- Details: beside the main column when the drawer is wide,
             above it when it is narrow. Blank optional fields are left
             out, never "None". --%>
        <aside class="relative @2xl:col-start-2 @2xl:row-start-1">
          <%!-- Edit, at the corner of the facts it edits (the boss,
               2026-11-02: not beside the name, not a row of its own): at the
               end of the status line, under it where the two do not fit. A
               template's task has no status, there it lies over the corner. --%>
          <.edit_button
            :if={@can_edit? and @project.is_template}
            class="absolute top-2 right-2 @2xl:top-0 @2xl:right-0"
          />
          <dl class="grid grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-2 text-sm rounded-box border border-base-200 p-3 @2xl:border-0 @2xl:p-0">
            <%!-- The status as a row of the details, a press away from the
                 others (the boss, 2026-11-02); no "Mark done" button. --%>
            <dt :if={not @project.is_template} class="text-base-content/60">{gettext("Status")}</dt>
            <dd :if={not @project.is_template} data-view-status class="flex flex-wrap items-center gap-2 min-w-0">
              <.view_status
                shown={@shown_status}
                assignment={@assignment}
                fx={@fx}
                can_step?={@can_step? and @step_intents?}
                hints={@gate_hints}
              />
              <span
                :if={@assignment.status == "in_progress" and Enum.any?(@waits_on, &(&1.status != "done"))}
                class="badge badge-warning badge-sm gap-1 max-w-full"
                title={AssignmentStatusBadge.on_hold_label(Assignment.subproject?(@assignment))}
                data-on-hold
              >
                <.icon name="hero-pause-circle" class="w-3.5 h-3.5 shrink-0" />
                <span class="truncate">{AssignmentStatusBadge.on_hold_label(Assignment.subproject?(@assignment))}</span>
              </span>
              <.edit_button :if={@can_edit?} class="ml-auto" />
              <p
                :if={@step_refusal}
                id={"view-step-refusal-#{@assignment.uuid}"}
                role="alert"
                class="basis-full text-xs text-error"
              >
                {@step_refusal.text}
              </p>
            </dd>

            <dt :if={@fx.assignees} class="text-base-content/60">{gettext("Assignee")}</dt>
            <dd :if={@fx.assignees} class="min-w-0 truncate">
              <%= if assignee_kind(@assignment) do %>
                <.assignee_shown a={@assignment} faces={@faces} class="max-w-full" />
              <% else %>
                <span class="text-base-content/60">{gettext("Unassigned")}</span>
              <% end %>
            </dd>

            <dt :if={@fx.priorities} class="text-base-content/60">{gettext("Priority")}</dt>
            <dd :if={@fx.priorities}>{priority_label(@assignment.priority)}</dd>

            <%!-- The deadline is the promise (red once missed); the
                 planned days are a plan, never red; then when the work
                 really began and ended. --%>
            <%= if @fx[:dates] != false do %>
              <dt :if={@assignment.deadline} class="text-base-content/60">{gettext("Deadline")}</dt>
              <dd :if={@assignment.deadline}><.deadline_chip a={@assignment} /></dd>

              <% planned = planned_label(@assignment) %>
              <dt :if={planned} class="text-base-content/60">{gettext("Planned")}</dt>
              <dd :if={planned}>{planned}</dd>
            <% end %>

            <dt :if={@assignment.started_at} class="text-base-content/60">{gettext("Started")}</dt>
            <dd :if={@assignment.started_at}>{L10n.format_datetime(@assignment.started_at)}</dd>

            <dt :if={@assignment.completed_at} class="text-base-content/60">{if Assignment.subproject?(@assignment), do: pgettext("sub-project", "Finished"), else: pgettext("task", "Finished")}</dt>
            <dd :if={@assignment.completed_at}>{L10n.format_datetime(@assignment.completed_at)}</dd>

            <% estimate = estimate_label(@assignment) %>
            <dt :if={@fx.estimates and estimate} class="text-base-content/60">{gettext("Estimate")}</dt>
            <dd :if={@fx.estimates and estimate}>{estimate}</dd>

            <dt :if={@logged} class="text-base-content/60">{gettext("Logged")}</dt>
            <dd :if={@logged}>
              {Format.duration(@logged.minutes || 0)}
              <span :if={(@logged.ai_minutes || 0) > 0} class="text-base-content/60">
                · {gettext("AI %{time}", time: Format.duration(@logged.ai_minutes))}
              </span>
            </dd>

            <dt :if={@labels != []} class="text-base-content/60">{gettext("Labels")}</dt>
            <dd :if={@labels != []} class="flex flex-wrap gap-1">
              <span :for={label <- @labels} class={["badge badge-sm", label.color]}>{label.name}</span>
            </dd>

            <dt :if={@assignment.track_progress} class="text-base-content/60">{gettext("Progress")}</dt>
            <dd :if={@assignment.track_progress}>{@assignment.progress_pct}%</dd>
          </dl>
        </aside>

        <main class="flex flex-col gap-6 min-w-0 @2xl:col-start-1 @2xl:row-start-1">
          <%!-- Description, folded to a few lines until asked for. Drawn
               as the Leaf editor wrote it (bold, lists, images), its
               mentions resolved for the viewer; plain text from before
               the editor reads as it did. --%>
          <% desc = Assignment.localized_description(@assignment, @lang) || task_description(@assignment, @lang) %>
          <section :if={present?(desc)} class="flex flex-col gap-1">
            <.rich_text
              text={desc}
              scope={@phoenix_kit_current_scope}
              holder={@assignment}
              class={["text-sm", not @desc_open? && "line-clamp-6"]}
            />
            <button
              :if={String.length(desc) > 400 or length(String.split(desc, "\n")) > 6}
              type="button"
              phx-click="toggle_desc"
              class="link link-hover text-xs text-base-content/60 self-start"
            >
              {if @desc_open?, do: gettext("Show less"), else: gettext("Show more")}
            </button>
          </section>

          <%!-- The conditions: ticked here by whoever may move the task. --%>
          <section
            :if={@checks != []}
            id={"task-view-checks-#{@assignment.uuid}"}
            class="flex flex-col gap-2"
          >
            <h3 class="text-xs font-semibold uppercase tracking-wide text-base-content/60">
              {gettext("Conditions")}
            </h3>
            <p
              :if={@check_error}
              id={"view-check-error-#{@assignment.uuid}"}
              role="alert"
              class="text-xs text-error mb-1"
            >
              {@check_error}
            </p>
            <.check_blocks
              id={"task-view-check-lists-#{@assignment.uuid}"}
              row_uuid={@assignment.uuid}
              checks={@checks}
              names={@check_names}
              can_tick?={@can_step? and not @checks_closed?}
              can_clear?={@can_step? and @can_clear? and not @checks_closed?}
            />
          </section>

          <%!-- The files added to the task, to look at or download. Only
               the ones added as files: the images pasted into the
               description already show in it. Removing one is the edit
               popup's job. --%>
          <section :if={@files != []} class="flex flex-col gap-2">
            <h3 class="text-xs font-semibold uppercase tracking-wide text-base-content/60">
              {gettext("Files")}
            </h3>
            <.task_files id={"task-view-files-#{@assignment.uuid}"} files={@files} urls={@file_urls} />
          </section>

          <%!-- Connections, in words: the cards no longer carry them. No
               "Connections" heading on a line of its own: "Waits on" and
               "Unlocks" already say what each list is. --%>
          <section :if={@waits_on != [] or @unlocks != []} class="flex flex-col gap-3">
            <.task_rows :if={@waits_on != []} title={gettext("Waits on")} rows={@waits_on} lang={@lang} project={@project} />
            <.task_rows :if={@unlocks != []} title={gettext("Unlocks")} rows={@unlocks} lang={@lang} project={@project} />
          </section>

          <%!-- Subtasks with how far they are. --%>
          <section :if={@subtasks != []} class="flex flex-col gap-2">
            <% done = Enum.count(@subtasks, &(&1.status == "done")) %>
            <div class="flex items-center gap-3">
              <h3 class="text-xs font-semibold uppercase tracking-wide text-base-content/60">
                {gettext("Subtasks")}
              </h3>
              <span class="text-xs text-base-content/60 tabular-nums">{done}/{length(@subtasks)}</span>
              <progress class="progress progress-success w-24 h-1.5" value={done} max={length(@subtasks)}></progress>
            </div>
            <.task_rows rows={@subtasks} lang={@lang} project={@project} />
          </section>

          <%!-- Activity: one place, three tabs. --%>
          <section
            :if={@threads || @history != []}
            id={"task-view-activity-#{@assignment.uuid}"}
            tabindex="-1"
            phx-mounted={@focus_activity? && JS.focus()}
            class="flex flex-col gap-3 outline-none"
          >
            <%!-- The tabs' edge on the details box's, their words and what
                 they open on one line further in (the boss, 2026-11-02). --%>
            <div role="tablist" class="tabs tabs-border [&>.tab]:px-3">
              <button
                :if={@threads}
                type="button"
                role="tab"
                phx-click="activity_tab"
                phx-value-tab="comments"
                class={["tab gap-1", @activity_tab == "comments" && "tab-active"]}
                aria-selected={to_string(@activity_tab == "comments")}
              >
                {gettext("Comments")}
                <span :if={@threads.comments > 0} class="text-xs opacity-60">{@threads.comments}</span>
              </button>
              <button
                :if={@history != []}
                type="button"
                role="tab"
                phx-click="activity_tab"
                phx-value-tab="history"
                class={["tab", @activity_tab == "history" && "tab-active"]}
                aria-selected={to_string(@activity_tab == "history")}
              >
                {gettext("History")}
              </button>
              <button
                :if={@threads && (@threads.notes > 0 or @activity_tab == "notes")}
                type="button"
                role="tab"
                phx-click="activity_tab"
                phx-value-tab="notes"
                class={["tab gap-1", @activity_tab == "notes" && "tab-active"]}
                aria-selected={to_string(@activity_tab == "notes")}
              >
                {gettext("AI notes")}
                <span class="text-xs opacity-60">{@threads.notes}</span>
              </button>
            </div>

            <div class="px-3">
            <.live_component
              :if={@threads && @activity_tab == "comments"}
              module={PhoenixKitComments.Web.CommentsComponent}
              id={"task-view-comments-#{@assignment.uuid}"}
              text_transform={&PhoenixKitProjects.RefText.comment_text/2}
              composer_start_open={true}
              resource_type="assignment"
              resource_uuid={@assignment.uuid}
              current_user={if @may_comment?, do: assigns[:phoenix_kit_current_user]}
              title=""
              show_likes={false}
              mention_people={@mention_people}
              mention_warning={PhoenixKitProjects.CommentMentions.warning(@project)}
            />
            <PhoenixKitProjects.Web.Components.HistoryFeed.history_feed
              :if={@activity_tab == "history" and @history != []}
              id={"task-view-history-#{@assignment.uuid}"}
              entries={@history}
              project={@project}
              compact={true}
            />
            <%!-- A person changing the direction after an attempt: a
                 `redirect` note, which the API hands an agent FIRST on the
                 next read. --%>
            <form
              :if={@threads && @activity_tab == "notes" && @can_edit?}
              id={"task-view-redirect-#{@assignment.uuid}"}
              phx-submit="save_redirect"
              class="flex flex-col gap-2 rounded-box border border-warning/40 bg-warning/5 p-3 mb-3"
            >
              <.input
                id={"task-view-redirect-summary-#{@assignment.uuid}"}
                name="summary"
                value=""
                label={gettext("Change the direction")}
                maxlength={TaskNotes.summary_max()}
                class="input-sm"
                placeholder={gettext("One line the next worker follows, e.g. \"Keep the old parser, fix the encoder\"")}
              />
              <.description_editor
                id={"pkp-dialog-redirect-#{@assignment.uuid}"}
                name="content"
                label={gettext("Why")}
                height="110px"
              />
              <div class="flex items-center justify-between gap-2">
                <button
                  :if={@notes_summary_preview}
                  type="button"
                  phx-click="adopt_summary"
                  class="btn btn-ghost btn-xs"
                  title={gettext("Copy the latest summary into the task's description")}
                >
                  <.icon name="hero-document-arrow-down" class="w-3.5 h-3.5" /> {gettext("Use as description")}
                </button>
                <span :if={is_nil(@notes_summary_preview)}></span>
                <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-warning btn-xs">
                  {gettext("Set direction")}
                </button>
              </div>
            </form>
            <.live_component
              :if={@threads && @activity_tab == "notes"}
              module={PhoenixKitComments.Web.CommentsComponent}
              id={"task-view-notes-#{@assignment.uuid}"}
              text_transform={&PhoenixKitProjects.RefText.comment_text/2}
              resource_type={PhoenixKitProjects.TaskNotes.resource_type()}
              resource_uuid={@assignment.uuid}
              current_user={if @may_comment?, do: assigns[:phoenix_kit_current_user]}
              title=""
              show_likes={false}
              decoration_keys={PhoenixKitProjects.TaskNotes.decoration_keys()}
              comment_decorations={PhoenixKitProjects.TaskNotes.decorations(PhoenixKitProjects.TaskNotes.list(@assignment.uuid))}
            />
            </div>
          </section>
        </main>
      </div>
    </div>
    """
  end

  attr(:class, :string, required: true)

  defp edit_button(assigns) do
    ~H"""
    <button type="button" phx-click="edit" class={["btn btn-ghost btn-xs gap-1 shrink-0", @class]}>
      <.icon name="hero-pencil-square" class="w-3.5 h-3.5" /> {gettext("Edit")}
    </button>
    """
  end

  attr(:assignment, :map, required: true)
  attr(:fx, :map, required: true)
  attr(:can_step?, :boolean, default: false)
  # `%{status => hint}` (`Web.GateHints`): a step held back says why, and is
  # off when this project holds it. Off is not `disabled`: the keys reach it,
  # and a press is answered with the reason.
  attr(:hints, :map, default: %{})
  # The status the badge reads (`GateHints.shown_status/2`).
  attr(:shown, :string, required: true)

  # The status; where the page under the drawer runs steps, a press opens
  # the statuses, each run as that step there (its dialogs included).
  # A menu only when there is another status to choose: a sub-project
  # that follows its tasks offers none once it has started (panel review).
  defp view_status(%{can_step?: true, assignment: a, fx: fx} = assigns)
       when is_map(a) and is_map(fx) do
    if Enum.any?(AssignmentStatusBadge.choices(a, fx), &(&1 != a.status)),
      do: view_status_menu(assigns),
      else: view_status(Map.put(assigns, :can_step?, false))
  end

  defp view_status(assigns) do
    ~H"""
    <.assignment_status_badge status={@shown} skipped={@assignment.skipped} subproject={Assignment.subproject?(@assignment)} />
    """
  end

  defp view_status_menu(assigns) do
    ~H"""
    <%!-- Opens leftwards: the status sits at the right edge of a wide
         window, and the captions make the menu wider than the space there.
         A pick closes it: left open it covered the refusal said under it. --%>
    <details class="dropdown dropdown-end" id={"view-status-pop-#{@assignment.uuid}"}>
      <summary
        class="list-none cursor-pointer [&::-webkit-details-marker]:hidden"
        title={pgettext("task action", "Change status")}
      >
        <.assignment_status_badge status={@shown} skipped={@assignment.skipped} subproject={Assignment.subproject?(@assignment)} />
      </summary>
      <ul class="dropdown-content z-30 mt-1 min-w-[11rem] rounded-box bg-base-100 border border-base-200 shadow-xl p-1">
        <li :for={status <- AssignmentStatusBadge.choices(@assignment, @fx)} role="none">
          <% hint = Map.get(@hints, status) %>
          <% current? = status in [@assignment.status, @shown] %>
          <button
            type="button"
            id={"view-status-#{@assignment.uuid}-#{status}"}
            role="menuitemradio"
            aria-checked={to_string(status == @shown)}
            aria-describedby={hint && "view-status-hint-#{@assignment.uuid}-#{status}"}
            aria-disabled={(current? or (hint != nil and hint.disabled?)) && "true"}
            phx-click={
              not current? &&
                JS.push("step")
                |> JS.remove_attribute("open", to: "#view-status-pop-#{@assignment.uuid}")
            }
            phx-value-step={status_step(@assignment, status)}
            phx-value-to={status}
            class="flex items-center max-sm:min-h-11 gap-2 px-3 py-2 rounded-lg text-sm w-full text-left cursor-pointer hover:bg-base-200 aria-disabled:cursor-default aria-disabled:hover:bg-transparent"
          >
            <span class={["inline-block w-2.5 h-2.5 rounded-full shrink-0", AssignmentStatusBadge.color(status)]}></span>
            <span class="flex-1 min-w-0">
              {AssignmentStatusBadge.label(status, Assignment.subproject?(@assignment))}
              <.step_waits :if={hint} id={"view-status-hint-#{@assignment.uuid}-#{status}"} text={hint.text} />
            </span>
          </button>
        </li>
      </ul>
    </details>
    """
  end

  # The project page's mapping from the status chosen to the step that
  # makes it so (`ProjectShowLive`'s `set_status`).
  defp status_step(%Assignment{status: same}, same), do: nil
  defp status_step(_a, "done"), do: "complete"
  defp status_step(%Assignment{status: "waiting"}, "todo"), do: "ask_ready"
  defp status_step(%Assignment{status: "done"}, _to), do: "ask_reopen"
  defp status_step(_a, "todo"), do: "reopen"
  defp status_step(_a, "in_progress"), do: "start_task"
  defp status_step(_a, "waiting"), do: "make_idle"

  # Rows of other tasks — a connection, a subtask — each opening its view.
  attr(:title, :string, default: nil)
  attr(:rows, :list, required: true)
  attr(:lang, :string, required: true)
  attr(:project, :map, required: true)

  defp task_rows(assigns) do
    ~H"""
    <div class="flex flex-col gap-1">
      <span :if={@title} class="text-sm text-base-content/70">{@title}</span>
      <ul class="flex flex-col divide-y divide-base-200 rounded-box border border-base-200">
        <li :for={row <- @rows} class="flex items-center gap-2 px-3 hover:bg-base-200/60">
          <.assignment_status_badge status={row.status} skipped={row.skipped} class="shrink-0" />
          <.ref_chip ref={Refs.task_ref(@project.key, row.number)} />
          <button
            type="button"
            phx-click="open_task"
            phx-value-uuid={row.uuid}
            class="min-w-0 flex-1 flex items-center gap-2 py-2 text-sm text-left"
          >
            <span class={["min-w-0 truncate", row.status == "done" && "text-base-content/60"]}>
              {Assignment.label(row, @lang)}
            </span>
            <.assignee_shown
              :if={assignee_kind(row)}
              a={row}
              class="ml-auto text-xs text-base-content/60 shrink-0 max-w-[40%]"
            />
          </button>
        </li>
      </ul>
    </div>
    """
  end

  # ── Small helpers ───────────────────────────────────────────────────

  defp present?(text), do: is_binary(text) and String.trim(text) != ""

  defp task_description(%Assignment{task: %Task{} = task}, lang),
    do: Task.localized_description(task, lang)

  defp task_description(_assignment, _lang), do: nil

  # Whether anyone is on it, and as what (V29: several show as people).
  defp assignee_kind(a) do
    case PhoenixKitProjects.People.assignee_keys(a) do
      [] -> nil
      [{kind, _}] -> String.to_existing_atom(kind)
      _several -> :team
    end
  end

  defp priority_label("urgent"), do: gettext("Urgent")
  defp priority_label("high"), do: gettext("High")
  defp priority_label("low"), do: gettext("Low")
  defp priority_label(_), do: gettext("Normal")

  defp estimate_label(%Assignment{estimated_duration: n, estimated_duration_unit: unit})
       when is_integer(n) and n > 0,
       do: Task.format_duration(n, unit)

  defp estimate_label(_), do: nil
end
