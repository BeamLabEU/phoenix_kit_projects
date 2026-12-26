defmodule PhoenixKitProjects.Web.TasksLive do
  @moduledoc "List the task library (reusable tasks) and the one-offs."

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext
  use PhoenixKitProjects.Web.Components

  # Declared up here because the `use UrlState` below evaluates its options in
  # the module body, so the whitelist has to exist by then.
  @sort_fields ~w(position title inserted_at updated_at estimated_duration)a
  @sort_field_strs Enum.map(@sort_fields, &Atom.to_string/1)

  # Search and sort live in the query string so a filtered list is a real URL:
  # shareable, reload-proof, and Back returns to the previous query instead of
  # leaving the page.
  #
  # `mode: :history` rather than the default — this LiveView is embeddable via
  # live_render/3 (dev_docs/embedding_audit.md, pinned by the tests in
  # test/.../embedding_test.exs), and :patch would export handle_params/3,
  # which is exactly what makes a LiveView un-embeddable.
  #
  # `view` is left as a plain mount assign, not a URL param — embedders can
  # preset it via `live_render(... session: %{"view" => "groups"})`, and
  # putting it in the URL would lose that preselection on embedded mounts where
  # params arrive as :not_mounted_at_router.
  use PhoenixKitWeb.Live.UrlState,
    mode: :history,
    params: [
      search: [default: "", url_key: "q"],
      sort_by: [default: :updated_at, cast: :atom, in: @sort_fields, url_key: "sort"],
      sort_dir: [default: :desc, cast: :atom, in: [:asc, :desc], url_key: "dir"],
      # The library vs the one-off tasks that projects' quick-add composers
      # mint (V15). The one-off lens exists so those rows can be found and
      # promoted; every other library surface hides them.
      lens: [default: :library, cast: :atom, in: [:library, :one_off], url_key: "lens"]
    ]

  import PhoenixKitProjects.Web.Components.PersonDisplay, only: [person: 1]

  alias PhoenixKitProjects.{Activity, Authz, Hours, L10n, Paths, Projects}
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.Task, as: TaskSchema
  alias PhoenixKitProjects.Web.Components.ConfirmAction
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers
  alias PhoenixKitProjects.Web.ListUi
  alias PhoenixKitWeb.TableColumns

  require Logger

  @valid_views ~w(list groups)

  @library_writes ~w(promote_task open_reorder_modal apply_reorder reorder_tasks delete)

  # Default wrapper class for the standalone admin page. Embedders can
  # override via `live_render(... session: %{"wrapper_class" => "..."})`.
  # Tight vertical rhythm for short client screens (matches OverviewLive).
  @default_wrapper_class "flex flex-col w-full px-4 pt-2 pb-4 gap-4"

  # See projects_live for the same load-more pagination semantics.
  @per_batch 50
  @default_pagination "load_more"

  # Local/server search split — see TemplatesLive.
  @local_search_threshold 100

  # Optional table columns (Title and Actions always render), each viewer's
  # own choice through core's column picker (`ListUi` moduledoc). `uses` /
  # `last_used` count the assignments referencing each library task.
  @default_columns ~w(duration)
  @columns_key "projects.tasks"
  @column_events ~w(add_column remove_column reorder_columns reset_columns)

  @impl true
  def mount(_params, session, socket) do
    WebHelpers.maybe_put_locale(session)

    if connected?(socket), do: ProjectsPubSub.subscribe(ProjectsPubSub.topic_tasks())

    wrapper_class = Map.get(session, "wrapper_class", @default_wrapper_class)

    # `view` is UI state, not a URL param — the standalone admin page
    # toggles between list and groups via a `phx-click` button. Embedders
    # can preselect by passing `session["view"]` (defaults to "list").
    initial_view =
      case Map.get(session, "view") do
        v when v in @valid_views -> v
        _ -> "list"
      end

    pagination = Map.get(session, "pagination", @default_pagination)

    socket =
      socket
      |> assign(
        # Trail: Admin Panel / Projects / Tasks — the crumb reuses the subtab
        # label, so the trail mirrors the sidebar (see `Web.Crumbs`).
        page_title: gettext("Tasks"),
        page_section: gettext("Projects"),
        page_section_path: Paths.projects(),
        # No header "+": the create button is the list toolbar's last
        # control (`new_task_button/1`), like every admin list.
        wrapper_class: wrapper_class,
        view: initial_view,
        pagination: pagination,
        # Load-more pagination state. `loaded_count` is the current cap on
        # visible rows, bumped by @per_batch on each "Load more" click.
        # Reset to @per_batch in handle_url_state on every URL-state change.
        # Both ignored when `pagination == "off"`.
        loaded_count: @per_batch,
        total_count: 0,
        filtered_count: 0,
        # Like its siblings above: the lens strip reads it, and only the
        # flat-list load sets it — the Groups view's load never does.
        one_off_count: 0,
        local_search?: true,
        usage: %{},
        creators: %{},
        tasks: [],
        deps_by_task: %{},
        groups: [],
        standalone: [],
        bulk_enabled?: true,
        captured_uuids: [],
        show_reorder_modal: false,
        show_column_modal: false
      )
      |> WebHelpers.assign_embed_state(session)
      |> WebHelpers.assign_embed_user(session)
      |> WebHelpers.attach_open_embed_hook()

    # The viewer's columns, read once the embed user is known.
    socket = assign(socket, visible_columns: ListUi.load_columns(socket, columns_spec()))

    # Library writes (new, edit, delete, reorder, promote) are a site-level
    # right; without it the list is read-only.
    can_manage? = Authz.manage_library?(socket.assigns[:phoenix_kit_current_scope])

    socket = assign(socket, can_manage_library: can_manage?, bulk_enabled?: can_manage?)

    # Load on both disconnected + connected mount so the first paint has
    # real content. `handle_params/3` is intentionally absent — see
    # dev_docs/embedding_audit.md.
    {:ok, load_tasks(socket)}
  end

  # Called by UrlState whenever the query string moves — a search, a sort, or
  # the browser's Back button. Resets the load-more cap so the new query
  # starts at the first batch rather than keeping a stale deep page.
  #
  # Deliberately NOT the first load — :history mode has no handle_params to
  # hang that on, so mount/3 still does it (see the module's docs).
  @impl PhoenixKitWeb.Live.UrlState
  def handle_url_state(_state, socket) do
    socket |> assign(loaded_count: @per_batch) |> load_tasks()
  end

  # A one-off task belongs to the one project that minted it: an
  # administrator of every project sees them all, anyone else only those of
  # projects they can open (memberships, grants, open projects and what is
  # nested under them — the Hours page's rule).
  defp one_off_scope(scope), do: Hours.visible_project_uuids(scope)

  defp lens_filter(:one_off), do: :only
  defp lens_filter(_), do: :exclude

  # Loads only what the current view actually renders, so flipping
  # between modes doesn't pay for the unused query each time.
  # The library is the module's: listed only to who may enter it. The page
  # is also opened inside other pages, where no route has asked.
  defp load_tasks(socket) do
    allowed? = Authz.module_reacher?(socket.assigns[:phoenix_kit_current_scope])
    socket = assign(socket, allowed?: allowed?)

    if allowed?,
      do: read_tasks(socket),
      else:
        assign(socket,
          tasks: [],
          deps_by_task: %{},
          groups: [],
          standalone: [],
          total_count: 0,
          filtered_count: 0,
          one_off_count: 0
        )
  end

  defp read_tasks(socket) do
    case socket.assigns[:view] || "list" do
      "groups" ->
        %{trees: trees, standalone: standalone} = Projects.list_task_groups()
        # Flatten each tree to a peer-list, root-LAST (execution order:
        # prerequisites first, the rooted task at the bottom). The
        # rest of the list is alphabetised inside the tree so within
        # one card the order stays stable across renders even when
        # the tree shape changes.
        groups =
          Enum.map(trees, fn tree ->
            [root | rest] = flatten_tree(tree)
            %{root: root, peers: Enum.sort_by(rest, & &1.title) ++ [root]}
          end)

        assign(socket,
          groups: groups,
          standalone: standalone,
          tasks: [],
          deps_by_task: %{}
        )

      _ ->
        load_list_tasks(socket)
    end
  end

  defp load_list_tasks(socket) do
    search = socket.assigns.search
    ad_hoc = lens_filter(socket.assigns[:lens])
    # Asked on every load, never cached: a viewer who left a project must not
    # see the one-offs it mints afterwards.
    one_off_scope = one_off_scope(socket.assigns[:phoenix_kit_current_scope])
    # The library itself is shared by every project; only the one-off lens
    # is narrowed to the viewer's projects.
    projects = if ad_hoc == :only, do: one_off_scope, else: :all
    one_off_count = Projects.count_tasks(ad_hoc: :only, project_uuids: one_off_scope)
    total = Projects.count_tasks(ad_hoc: ad_hoc, project_uuids: projects)
    local_search? = total <= @local_search_threshold

    base_opts = [
      sort_by: socket.assigns.sort_by,
      sort_dir: socket.assigns.sort_dir,
      ad_hoc: ad_hoc,
      project_uuids: projects
    ]

    # Local mode: full set rendered, search narrowing is the client
    # hook's job. Server mode: SQL search + load-more pagination.
    # See TemplatesLive.
    list_opts =
      if local_search? do
        base_opts
      else
        base_opts
        |> Keyword.put(:search, search)
        |> then(fn opts ->
          if socket.assigns.pagination == "load_more",
            do: Keyword.put(opts, :limit, socket.assigns.loaded_count),
            else: opts
        end)
      end

    %{tasks: tasks, deps_by_task: deps_by_task} = Projects.list_tasks_with_deps(list_opts)
    uuids = Enum.map(tasks, & &1.uuid)
    visible = socket.assigns.visible_columns

    assign(socket,
      tasks: tasks,
      deps_by_task: deps_by_task,
      groups: [],
      standalone: [],
      total_count: total,
      one_off_count: one_off_count,
      local_search?: local_search?,
      filtered_count:
        if(local_search?,
          do: total,
          else: Projects.count_tasks(search: search, ad_hoc: ad_hoc, project_uuids: projects)
        ),
      usage:
        if("uses" in visible or "last_used" in visible,
          do: Projects.task_usage(uuids),
          else: %{}
        ),
      creators:
        if("created_by" in visible,
          do: Projects.creation_actors(uuids, ["projects.task_created"]),
          else: %{}
        )
    )
  end

  defp sort_options do
    [
      {:position, gettext("Manual")},
      {:title, gettext("Title")},
      {:inserted_at, gettext("Date created")},
      {:updated_at, gettext("Last edited")},
      {:estimated_duration, gettext("Duration")}
    ]
  end

  @impl true
  def handle_info({:projects, _event, _payload}, socket) do
    {:noreply, load_tasks(socket)}
  end

  def handle_info(msg, socket) do
    Logger.debug("[TasksLive] unexpected handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  @impl true
  # A destructive action asks first through core's confirm modal
  # (`Components.ConfirmAction`); only these events may be put behind it.
  def handle_event("request_confirm", params, socket),
    do: {:noreply, ConfirmAction.request(socket, params, ~w(delete))}

  def handle_event("confirm_action_cancel", _params, socket),
    do: {:noreply, ConfirmAction.clear(socket)}

  def handle_event("confirm_action_ok", _params, socket) do
    case ConfirmAction.take(socket) do
      {nil, socket} -> {:noreply, socket}
      {%{event: event, params: params}, socket} -> handle_event(event, params, socket)
    end
  end

  # Every library write re-checks the sub-key against the live scope — the
  # controls are hidden without it, but an event needs no button.
  def handle_event(event, params, socket) when event in @library_writes do
    if Authz.manage_library?(socket.assigns[:phoenix_kit_current_scope]) do
      library_write(event, params, socket)
    else
      socket =
        put_flash(
          socket,
          :error,
          gettext("You don't have permission to change the task library.")
        )

      socket =
        if event == "reorder_tasks",
          do: push_event(socket, "sortable:flash", %{uuid: params["moved_id"], status: "error"}),
          else: socket

      {:noreply, socket |> assign(show_reorder_modal: false) |> load_tasks()}
    end
  end

  def handle_event("set_view", %{"view" => view}, socket) when view in @valid_views do
    # Switching view re-renders the table; the BulkSelectScope hook
    # re-derives selection from the (fresh) DOM checkboxes — no
    # server-side bookkeeping required.
    {:noreply, socket |> assign(view: view) |> load_tasks()}
  end

  def handle_event("set_view", _params, socket), do: {:noreply, socket}

  def handle_event("set_lens", %{"tab" => lens}, socket) when lens in ["library", "one_off"] do
    {:noreply, push_url_state(socket, lens: String.to_existing_atom(lens))}
  end

  def handle_event("set_lens", _params, socket), do: {:noreply, socket}

  def handle_event("close_reorder_modal", _params, socket) do
    {:noreply, assign(socket, show_reorder_modal: false, captured_uuids: [])}
  end

  # Sort selector — see projects_live for the same pattern.
  def handle_event("sort_form", params, socket) do
    field_str = params["sort_by"] || Atom.to_string(socket.assigns.sort_by)
    dir_str = params["sort_dir"] || Atom.to_string(socket.assigns.sort_dir)

    field =
      if field_str in @sort_field_strs,
        do: String.to_existing_atom(field_str),
        else: socket.assigns.sort_by

    dir =
      case dir_str do
        "desc" -> :desc
        _ -> :asc
      end

    {:noreply, apply_sort(socket, field, dir)}
  end

  def handle_event("toggle_sort", %{"by" => field_str}, socket)
      when field_str in @sort_field_strs do
    field = String.to_existing_atom(field_str)

    dir =
      if field == socket.assigns.sort_by do
        if socket.assigns.sort_dir == :asc, do: :desc, else: :asc
      else
        :asc
      end

    {:noreply, apply_sort(socket, field, dir)}
  end

  def handle_event("toggle_sort", _params, socket), do: {:noreply, socket}

  def handle_event("load_more", _params, socket) do
    {:noreply,
     socket
     |> assign(loaded_count: socket.assigns.loaded_count + @per_batch)
     |> load_tasks()}
  end

  # The search box (core `<.search_toolbar>`, 300ms debounce). A new
  # query resets the load-more cap via handle_url_state/2; ListUi.coerce_search
  # guards forged map-shaped payloads. `replace: true` so Back walks queries,
  # not individual keystrokes.
  def handle_event("search", params, socket) do
    {:noreply, push_url_state(socket, [search: ListUi.coerce_search(params)], replace: true)}
  end

  def handle_event("open_column_modal", _params, socket),
    do: {:noreply, assign(socket, show_column_modal: true)}

  def handle_event("hide_column_modal", _params, socket),
    do: {:noreply, assign(socket, show_column_modal: false)}

  # Core's live column picker: every edit applies at once and is saved for
  # the viewer. Reload so a newly-shown uses / created_by column gets its
  # batched lookup map (hidden columns skip those queries).
  def handle_event(event, params, socket) when event in @column_events do
    socket = TableColumns.handle_event(event, params, socket, columns_spec(), :visible_columns)
    {:noreply, load_tasks(socket)}
  end

  # Map gates atom coercion — see projects_live for the same shape.
  @reorder_strategies %{
    "name_asc" => :name_asc,
    "name_desc" => :name_desc,
    "created_asc" => :created_asc,
    "created_desc" => :created_desc,
    "reverse" => :reverse
  }

  # "Add to library": a one-off task becomes an ordinary reusable one. The
  # assignments pointing at it are untouched — only the library's view of
  # the row changes.
  defp library_write("promote_task", %{"uuid" => uuid}, socket) do
    case Projects.get_task(uuid) do
      %TaskSchema{ad_hoc: true} = task ->
        if one_off_allowed?(socket, task, :view),
          do: promote(socket, task),
          else: {:noreply, put_flash(socket, :error, gettext("Task not found."))}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Task not found."))}
    end
  end

  # See projects_live for the rationale on collapsing <2 uuids to :all.
  defp library_write("open_reorder_modal", params, socket) do
    uuids =
      case sanitize_uuids(params) do
        list when length(list) < 2 -> []
        list -> list
      end

    {:noreply, assign(socket, show_reorder_modal: true, captured_uuids: uuids)}
  end

  defp library_write("apply_reorder", %{"strategy" => strategy_str}, socket)
       when is_map_key(@reorder_strategies, strategy_str) do
    strategy = Map.fetch!(@reorder_strategies, strategy_str)

    scope =
      case socket.assigns.captured_uuids do
        [] -> :all
        uuids -> uuids
      end

    opts = [actor_uuid: Activity.actor_uuid(socket), ad_hoc: lens_filter(socket.assigns.lens)]

    result =
      if one_off_order_refused?(socket),
        do: {:error, :forbidden},
        else: Projects.reorder_tasks_by(strategy, scope, opts)

    case result do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Tasks reordered."))
         |> assign(show_reorder_modal: false, captured_uuids: [])
         |> load_tasks()}

      {:error, :duplicate_positions} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Selected rows share positions. Apply \"Reorder all\" first to normalise.")
         )}

      {:error, :forbidden} ->
        {:noreply,
         socket
         |> assign(show_reorder_modal: false, captured_uuids: [])
         |> put_flash(:error, gettext("Only an administrator can reorder one-off tasks."))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Could not reorder tasks."))}
    end
  end

  defp library_write("apply_reorder", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Pick a strategy before applying."))}
  end

  defp library_write("reorder_tasks", %{"ordered_ids" => ordered_ids} = params, socket)
       when is_list(ordered_ids) do
    moved_id = params["moved_id"]
    actor_uuid = Activity.actor_uuid(socket)

    result =
      if one_off_order_refused?(socket),
        do: {:error, :forbidden},
        else:
          Projects.reorder_tasks(ordered_ids,
            actor_uuid: actor_uuid,
            ad_hoc: lens_filter(socket.assigns.lens)
          )

    case result do
      :ok ->
        {:noreply,
         socket
         |> push_event("sortable:flash", %{uuid: moved_id, status: "ok"})
         |> load_tasks()}

      {:error, :too_many_uuids} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Too many tasks to reorder at once."))
         |> push_event("sortable:flash", %{uuid: moved_id, status: "error"})
         |> load_tasks()}

      {:error, _reason} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("Could not reorder tasks."))
         |> push_event("sortable:flash", %{uuid: moved_id, status: "error"})
         |> load_tasks()}
    end
  end

  defp library_write("delete", %{"uuid" => uuid}, socket) do
    case Projects.get_task(uuid) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Task not found."))}

      %TaskSchema{ad_hoc: true} = task ->
        if one_off_allowed?(socket, task, :delete_tasks),
          do: delete_task(socket, task),
          else: {:noreply, put_flash(socket, :error, gettext("Task not found."))}

      task ->
        delete_task(socket, task)
    end
  end

  defp library_write(_event, _params, socket), do: {:noreply, socket}

  # The one-off lens shows a non-admin only their own projects' one-offs:
  # their order is everyone's, so only an administrator of every project
  # sets it (a member's 1..N would land on rows they cannot see).
  defp one_off_order_refused?(socket) do
    socket.assigns.lens == :one_off and
      not Authz.admin_all?(socket.assigns[:phoenix_kit_current_scope])
  end

  defp delete_task(socket, task) do
    case Projects.delete_task(task) do
      {:ok, _} ->
        Activity.log("projects.task_deleted",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "task",
          resource_uuid: task.uuid,
          metadata: %{"title" => task.title}
        )

        {:noreply,
         socket
         |> WebHelpers.notify_deleted(:task, task.uuid)
         |> put_flash(:info, gettext("Task deleted."))
         |> load_tasks()}

      {:error, reason} ->
        Activity.log_failed("projects.task_deleted",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "task",
          resource_uuid: task.uuid,
          metadata: %{"title" => task.title}
        )

        message =
          if reason == :subproject_below,
            do:
              gettext("A sub-project sits under this task in a project. Move or delete it first."),
            else: gettext("Could not delete task.")

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp promote(socket, task) do
    case Projects.update_task(task, %{"ad_hoc" => false}) do
      {:ok, promoted} ->
        Activity.log("projects.task_promoted",
          actor_uuid: Activity.actor_uuid(socket),
          resource_type: "task",
          resource_uuid: promoted.uuid,
          metadata: %{"title" => promoted.title}
        )

        socket = put_flash(socket, :info, gettext("Task added to the library."))

        # Promoting the last one-off would leave the lens on an empty
        # set (and the empty state hides the strip) — fall back to the
        # library, where the promoted row now is.
        if socket.assigns.lens == :one_off and
             Projects.count_tasks(
               ad_hoc: :only,
               project_uuids: one_off_scope(socket.assigns[:phoenix_kit_current_scope])
             ) == 0 do
          {:noreply, push_url_state(socket, lens: :library)}
        else
          {:noreply, load_tasks(socket)}
        end

      {:error, _cs} ->
        {:noreply, put_flash(socket, :error, gettext("Could not update the task."))}
    end
  end

  # A one-off belongs to the project that minted it: acting on it from the
  # library page also needs that project's own rule (`:view` to promote it,
  # `:delete_tasks` to delete it) — the library right alone does not reach
  # into a private project.
  defp one_off_allowed?(socket, %TaskSchema{uuid: uuid}, action) do
    scope = socket.assigns[:phoenix_kit_current_scope]
    Enum.all?(Projects.projects_using_task(uuid), &Authz.can?(scope, &1, action))
  end

  # Sort change pushes the new sort into the URL; handle_url_state/2 resets
  # the load-more cap and reloads — see projects_live for the same pattern.
  defp apply_sort(socket, field, dir) do
    push_url_state(socket, sort_by: field, sort_dir: dir)
  end

  defp sanitize_uuids(%{"uuids" => uuids}) when is_list(uuids) do
    Enum.filter(uuids, &is_binary/1)
  end

  defp sanitize_uuids(_), do: []

  defp format_duration(task) do
    PhoenixKitProjects.Schemas.Task.format_duration(
      task.estimated_duration,
      task.estimated_duration_unit
    )
  end

  defp prereq_count_label(0), do: gettext("No prerequisites — just the root.")
  defp prereq_count_label(1), do: gettext("1 prerequisite, then the root.")

  defp prereq_count_label(n),
    do: gettext("%{count} prerequisites, then the root.", count: n)

  # Flattens a closure tree to a unique-by-uuid task list. The root is
  # always first; everything else is in DFS order. The groups view
  # renders the result as a flat list of peer tasks (they are full
  # task templates, not subtasks) — the dep direction is shown by
  # each row's `→ X` badges, not by indentation.
  defp flatten_tree(tree), do: tree |> do_flatten_tree(MapSet.new()) |> elem(0)

  defp do_flatten_tree(%{cycle?: true}, seen), do: {[], seen}

  defp do_flatten_tree(%{task: task, children: children}, seen) do
    if MapSet.member?(seen, task.uuid) do
      {[], seen}
    else
      seen = MapSet.put(seen, task.uuid)

      {kids, seen} =
        Enum.reduce(children, {[], seen}, fn child, {acc, s} ->
          {child_tasks, s2} = do_flatten_tree(child, s)
          {acc ++ child_tasks, s2}
        end)

      {[task | kids], seen}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class={@wrapper_class}>
      <%!-- Carries the hook that keeps the address bar in step with the list.
           Needed because this LiveView is embeddable and therefore cannot use
           push_patch — see the `use UrlState` note at the top. --%>
      <.url_state_sync mode={:history} id="tasks-list-url-state" />
      <%= cond do %>
        <% not @allowed? -> %>
          <.empty_state
            icon="hero-lock-closed"
            title={gettext("You don't have permission to do that here.")}
          />
        <% @view == "groups" -> %>
        <% lang = L10n.current_content_lang() %>

        <%!-- One header row: explainer left, view switcher right (the
             switcher must render in this view too or there's no way
             back to the list). --%>
        <div class="flex items-start justify-between gap-4">
          <p
            :if={@groups != [] or @standalone != []}
            class="text-xs text-base-content/60 flex-1 min-w-0"
          >
            {gettext("Each group is rooted at a task that nothing else depends on. Tasks reused across multiple groups appear in every one that pulls them in — they're independent task templates, the relationship is just a dependency.")}
          </p>
          <div class="ml-auto shrink-0 flex items-center gap-2">
            {view_switcher(assigns)}
            <.new_task_button can={@can_manage_library} embed_mode={@embed_mode} />
          </div>
        </div>

        <%= if @groups == [] and @standalone == [] do %>
          <.empty_state icon="hero-rectangle-stack" title={gettext("No tasks yet.")}>
            <:cta>
              <.new_task_button can={@can_manage_library} embed_mode={@embed_mode} label={gettext("Create your first task")} />
            </:cta>
          </.empty_state>
        <% else %>
          <%!-- Grid: short group cards share rows instead of each
               spending a full-width band (small/short screens). --%>
          <div class="grid gap-4 md:grid-cols-2 2xl:grid-cols-3 items-start">
            <%= for group <- @groups do %>
              <div class="card bg-base-100 shadow">
                <div class="card-body p-4">
                  <%!-- Card title is the root task's name — the thing
                       this group is rooted at. Without a title, several
                       group cards stack visually as one undifferentiated
                       blob of lists; with it, each group's identity is
                       obvious at a glance. --%>
                  <h2 class="card-title text-base flex items-center gap-2">
                    <.icon name="hero-flag" class="w-4 h-4 text-primary" />
                    {TaskSchema.localized_title(group.root, lang)}
                  </h2>
                  <p class="text-xs text-base-content/60 -mt-1">
                    {prereq_count_label(length(group.peers) - 1)}
                  </p>

                  <%!-- Flat peer list — no nesting. Tasks are full
                       templates, not subtasks. Order is execution
                       order (prerequisites first, the rooted task
                       last); `→ X` dep badges are intentionally
                       omitted — those targets are right there in the
                       same list, so the badges would be redundant.
                       The root task gets a "root" badge so it stands
                       out from its prerequisites in the list. --%>
                  <ul class="divide-y divide-base-200 mt-2">
                    <%= for task <- group.peers do %>
                      <li class="flex items-center gap-2 py-2 first:pt-0 last:pb-0">
                        <.smart_link
                          navigate={Paths.edit_task(task.uuid)}
                          emit={{PhoenixKitProjects.Web.TaskFormLive, %{"live_action" => "edit", "id" => task.uuid}}}
                          embed_mode={@embed_mode}
                          class={[
                            "text-sm link link-hover flex-1 min-w-0 truncate",
                            task.uuid == group.root.uuid && "font-semibold",
                            task.uuid != group.root.uuid && "font-medium"
                          ]}
                        >
                          {TaskSchema.localized_title(task, lang)}
                        </.smart_link>
                        <span
                          :if={task.uuid == group.root.uuid}
                          class="badge badge-primary badge-sm shrink-0"
                        >
                          {gettext("root")}
                        </span>
                        <span class="badge badge-ghost badge-sm shrink-0">
                          {format_duration(task)}
                        </span>
                      </li>
                    <% end %>
                  </ul>
                </div>
              </div>
            <% end %>

            <%= if @standalone != [] do %>
              <%!-- Full grid width; the (often long) flat list flows
                   into columns instead of one tall single-file strip. --%>
              <div class="card bg-base-100 shadow md:col-span-full">
                <div class="card-body p-4">
                  <h2 class="card-title text-base flex items-center gap-2">
                    <.icon name="hero-rectangle-stack" class="w-4 h-4 text-base-content/60" />
                    {gettext("Standalone")}
                  </h2>
                  <p class="text-xs text-base-content/60 -mt-1">
                    {gettext("Tasks with no dependency relationships yet.")}
                  </p>
                  <ul class="mt-2 sm:columns-2 xl:columns-3 gap-x-8">
                    <li
                      :for={task <- @standalone}
                      class="flex items-center gap-2 py-0.5 break-inside-avoid"
                    >
                    <.smart_link
                      navigate={Paths.edit_task(task.uuid)}
                      emit={{PhoenixKitProjects.Web.TaskFormLive, %{"live_action" => "edit", "id" => task.uuid}}}
                      embed_mode={@embed_mode}
                      class="text-sm link link-hover flex-1 min-w-0 truncate"
                    >
                      {TaskSchema.localized_title(task, lang)}
                    </.smart_link>
                      <span class="badge badge-ghost badge-sm shrink-0">
                        {format_duration(task)}
                      </span>
                    </li>
                  </ul>
                </div>
              </div>
            <% end %>
          </div>
        <% end %>
        <% true -> %>
        <%!-- Default flat list view. --%>
        <% lang = L10n.current_content_lang() %>

        <%!-- True-empty install only — a no-match SEARCH must keep the
             toolbar on screen so the query can be cleared. --%>
        <%= if @total_count == 0 do %>
          <.empty_state icon="hero-rectangle-stack" title={gettext("No tasks yet.")}>
            <:cta>
              <.new_task_button can={@can_manage_library} embed_mode={@embed_mode} label={gettext("Create your first task")} />
            </:cta>
          </.empty_state>
        <% else %>
          <.bulk_select_scope
            :if={@bulk_enabled?}
            id="tasks-bulk-scope"
            total_count={length(@tasks)}
          >
            <div
              id="tasks-local-search"
              phx-hook="TableLocalSearch"
              data-local-search-enabled={to_string(@local_search?)}
              class="flex flex-col gap-2"
            >
              <.bulk_actions_toolbar
                on_open_reorder="open_reorder_modal"
                reorder_dialog_id={"tasks-reorder-modal"}
                noun_singular={gettext("task")}
                noun_plural={gettext("tasks")}
                allow_delete={false}
                reorder_gate={if @sort_by == :position, do: :always, else: :multi}
              >
                <%!-- One row, like every admin list: the lens tabs and search
                     on the LEFT; the view tools (sort, Columns, view
                     switcher) on the RIGHT after the selection actions; the
                     create button last. --%>
                <:leading>
                  <%!-- Library | One-off lens. Rendered only while one-off
                       tasks exist (or the lens is already on them) — a
                       fresh install has nothing to switch between. --%>
                  <div
                    :if={@one_off_count > 0 or @lens == :one_off}
                    role="group"
                    aria-label={gettext("Task library lens")}
                  >
                  <.nav_tabs
                    active_tab={Atom.to_string(@lens)}
                    on_change="set_lens"
                    variant={:boxed}
                    class="tabs-sm"
                    tabs={[
                      %{id: "library", label: gettext("Library")},
                      %{id: "one_off", label: gettext("One-off"), badge: @one_off_count}
                    ]}
                  />
                  </div>
                  <.search_toolbar
                    value={@search}
                    on_submit="search"
                    loading_indicator={not @local_search?}
                    placeholder={gettext("Search tasks...")}
                    class="w-48"
                  />
                </:leading>
                <:trailing>
                  <.sort_selector
                    sort_by={@sort_by}
                    sort_dir={@sort_dir}
                    options={sort_options()}
                    manual_field={:position}
                  />
                  <ListUi.columns_button />
                  {view_switcher(assigns)}
                </:trailing>
                <:primary>
                  <.new_task_button can={@can_manage_library} embed_mode={@embed_mode} />
                </:primary>
              </.bulk_actions_toolbar>

              <p :if={@lens == :one_off} class="text-xs text-base-content/50">
                {gettext("Added from a project's quick-add; hidden from pickers until added to the library.")}
              </p>

              {render_tasks_table(assigns, lang)}

              <%!-- Server-truth when the SERVER filter empties the list;
                   the hook toggles the same node during the debounce gap. --%>
              <p
                data-local-search-empty
                class={[
                  "text-sm text-base-content/50 text-center py-2",
                  @tasks != [] && "hidden"
                ]}
              >
                {gettext("No tasks match.")}
              </p>
            </div>
          </.bulk_select_scope>

          <%!-- Read-only (no `manage_library`): the same finding tools —
               the lens, search, sort, Columns, the view switcher — just no
               selection or reorder. Only the writing part needs the right. --%>
          <div
            :if={not @bulk_enabled?}
            id="tasks-local-search"
            phx-hook="TableLocalSearch"
            data-local-search-enabled={to_string(@local_search?)}
            class="flex flex-col gap-2"
          >
            <div class="flex flex-wrap items-center gap-2">
              <.nav_tabs
                :if={@one_off_count > 0 or @lens == :one_off}
                active_tab={Atom.to_string(@lens)}
                on_change="set_lens"
                variant={:boxed}
                class="tabs-sm"
                tabs={[
                  %{id: "library", label: gettext("Library")},
                  %{id: "one_off", label: gettext("One-off"), badge: @one_off_count}
                ]}
              />
              <.search_toolbar
                value={@search}
                on_submit="search"
                loading_indicator={not @local_search?}
                placeholder={gettext("Search tasks...")}
                class="w-48"
              />
              <div class="flex items-center gap-2 ml-auto">
                <.sort_selector
                  sort_by={@sort_by}
                  sort_dir={@sort_dir}
                  options={sort_options()}
                  manual_field={:position}
                />
                <ListUi.columns_button />
                {view_switcher(assigns)}
              </div>
            </div>

            {render_tasks_table(assigns, lang)}

            <p
              data-local-search-empty
              class={["text-sm text-base-content/50 text-center py-2", @tasks != [] && "hidden"]}
            >
              {gettext("No tasks match.")}
            </p>
          </div>
        <% end %>
      <% end %>

      <%!-- An id of its own per list: the three list pages are embeddable,
           and two on one host page opened each other's dialog. --%>
      <.reorder_modal
        id="tasks-reorder-modal"
        show={@show_reorder_modal}
        on_close="close_reorder_modal"
        on_apply="apply_reorder"
        selected_count={length(@captured_uuids)}
        total_count={@total_count}
        strategies={[
          {"name_asc", gettext("A → Z by title")},
          {"name_desc", gettext("Z → A by title")},
          {"created_desc", gettext("Newest first")},
          {"created_asc", gettext("Oldest first")},
          {"reverse", gettext("Reverse current order")}
        ]}
        noun_singular={gettext("task")}
        noun_plural={gettext("tasks")}
      />

      <.column_settings_modal
        show={@show_column_modal}
        id="tasks-column-settings"
        columns={columns_spec().columns}
        selected={@visible_columns}
      />
      <.confirm_action_modal confirm={assigns[:confirm_action]} />
    </div>
    """
  end

  attr(:embed_mode, :atom, required: true)
  attr(:label, :string, default: nil)
  attr(:can, :boolean, default: false)

  # The list's create button: the toolbar's last control, and the empty
  # state's call to action. `smart_link`, so an embedded list opens the
  # form in its drawer instead of navigating away.
  defp new_task_button(assigns) do
    ~H"""
    <.smart_link
      :if={@can}
      navigate={Paths.new_task()}
      emit={{PhoenixKitProjects.Web.TaskFormLive, %{"live_action" => "new"}}}
      embed_mode={@embed_mode}
      class="btn btn-primary btn-sm"
      aria-label={@label || gettext("New task")}
    >
      <.icon name="hero-plus" class="w-4 h-4" />
      <span class={!@label && "hidden sm:inline"}>{@label || gettext("New task")}</span>
    </.smart_link>
    """
  end

  # List/Groups switcher — icon-only join buttons, same visual language
  # as core table_default's card/table view toggle. Lives in the list
  # toolbar (leading slot) and atop the Groups view. The "list" view is
  # the source of truth — flat, with per-row dep badges; "groups"
  # re-renders the same tasks as rooted dep trees (tasks shared across
  # roots intentionally appear in each group).
  defp view_switcher(assigns) do
    ~H"""
    <div class="join" role="tablist">
      <button
        type="button"
        role="tab"
        phx-click="set_view"
        phx-value-view="list"
        title={gettext("List")}
        aria-label={gettext("List")}
        aria-selected={to_string(@view == "list")}
        class={["btn btn-sm join-item", @view == "list" && "btn-active"]}
      >
        <.icon name="hero-list-bullet" class="w-4 h-4" />
      </button>
      <button
        type="button"
        role="tab"
        phx-click="set_view"
        phx-value-view="groups"
        title={gettext("Groups")}
        aria-label={gettext("Groups")}
        aria-selected={to_string(@view == "groups")}
        class={["btn btn-sm join-item", @view == "groups" && "btn-active"]}
      >
        <.icon name="hero-rectangle-group" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  defp column_options do
    [
      {"duration", gettext("Duration")},
      {"uses", gettext("Uses")},
      {"last_used", gettext("Last used")},
      {"created", gettext("Created")},
      {"updated", gettext("Last edited")},
      {"created_by", gettext("Created by")}
    ]
  end

  defp columns_spec, do: ListUi.columns_spec(@columns_key, column_options(), @default_columns)

  # Columns follow the catalogue's shape: Title is the lead column and takes
  # the slack; every optional column is sized to its content and packed
  # against the right edge, in the viewer's own order (`ListUi` moduledoc).
  defp render_tasks_table(assigns, lang) do
    draggable? =
      assigns.can_manage_library and assigns.sort_by == :position and
        String.trim(assigns.search) == "" and
        (assigns.local_search? or assigns.loaded_count >= assigns.total_count) and
        (assigns.lens != :one_off or Authz.admin_all?(assigns[:phoenix_kit_current_scope]))

    assigns = assign(assigns, lang: lang, draggable?: draggable?)

    ~H"""
    <%!-- DnD reorder is gated on `sort_by=:position` (the "manual"
         sort mode). When the list is sorted by title/date/duration
         the rendered order doesn't reflect the position field, so
         dragging would be lossy — the handle column is hidden too.
         Also gated on the full set being loaded (local-search mode,
         or a fully-loaded server page): a load-more-truncated page is
         a sparse subset, and the reorder handler renumbers only the
         dropped rows to 1..N, corrupting the hidden rows' order. --%>
    <.table_default id="tasks-list" size="sm" fit>
      <.table_default_header>
        <.table_default_row>
          <.drag_handle_header_cell :if={@draggable?} />
          <.bulk_select_header_cell
            :if={@bulk_enabled?}
            id="tasks-select-all"
            aria_label={gettext("Select all tasks")}
          />
          <.sort_header_cell field={:title} sort={%{by: @sort_by, dir: @sort_dir}} lead>
            {gettext("Title")}
          </.sort_header_cell>
          <%= for col <- @visible_columns do %>
            {column_header(assigns, col)}
          <% end %>
          <ListUi.actions_header_cell />
        </.table_default_row>
      </.table_default_header>
      <.sortable_tbody
        id="tasks-list-body"
        enabled={@draggable?}
        event="reorder_tasks"
      >
        <.sortable_row
          :for={task <- @tasks}
          item_id={task.uuid}
          data-search={ListUi.search_haystack(task, ["title", "description"])}
        >
          <.drag_handle_cell :if={@draggable?} />
          <.bulk_select_cell :if={@bulk_enabled?} value={task.uuid} />
          <.table_default_cell class="font-medium" lead>
            <.smart_link
              navigate={Paths.edit_task(task.uuid)}
              emit={{PhoenixKitProjects.Web.TaskFormLive, %{"live_action" => "edit", "id" => task.uuid}}}
              embed_mode={@embed_mode}
              class="link link-hover"
            >
              {TaskSchema.localized_title(task, @lang)}
            </.smart_link>
            <span :if={task.ad_hoc} class="badge badge-outline badge-sm ml-1 align-middle">
              {gettext("one-off")}
            </span>
            <% desc = PhoenixKitProjects.Web.Components.RichText.one_line(TaskSchema.localized_description(task, @lang)) %>
            <div :if={desc} class="text-xs text-base-content/60 truncate max-w-md font-normal">{desc}</div>
            <% deps = Map.get(@deps_by_task, task.uuid, []) %>
            <div :if={deps != []} class="flex flex-wrap gap-1 mt-1.5">
              <span :for={dep <- deps} class="badge badge-outline badge-sm gap-1 font-normal">
                <.icon name="hero-arrow-right-circle" class="w-3 h-3" />
                {TaskSchema.localized_title(dep, @lang)}
              </span>
            </div>
          </.table_default_cell>
          <%= for col <- @visible_columns do %>
            {column_cell(assigns, col, task)}
          <% end %>
          <.table_default_cell class="text-right whitespace-nowrap">
            <.table_row_menu :if={@can_manage_library} id={"task-menu-#{task.uuid}"}>
              <.smart_menu_link
                navigate={Paths.edit_task(task.uuid)}
                emit={{PhoenixKitProjects.Web.TaskFormLive, %{"live_action" => "edit", "id" => task.uuid}}}
                embed_mode={@embed_mode}
                icon="hero-pencil"
                label={gettext("Edit")}
              />
              <.table_row_menu_button
                :if={task.ad_hoc}
                phx-click="promote_task"
                phx-value-uuid={task.uuid}
                icon="hero-bookmark"
                label={gettext("Add to library")}
              />
              <.table_row_menu_divider />
              <.table_row_menu_button
                {ConfirmAction.ask("delete",
                  uuid: task.uuid,
                  title: gettext("Delete task “%{title}”?", title: TaskSchema.localized_title(task, @lang)),
                  message: gettext("The projects' tasks made from it are deleted too."),
                  confirm: gettext("Delete")
                )}
                icon="hero-trash"
                label={gettext("Delete")}
                variant="error"
              />
            </.table_row_menu>
          </.table_default_cell>
        </.sortable_row>
      </.sortable_tbody>
    </.table_default>

    <%!-- Hidden in local mode: everything is on screen. --%>
    <.load_more
      :if={@pagination == "load_more" and not @local_search?}
      loaded={length(@tasks)}
      total={@filtered_count}
      noun_plural={gettext("tasks")}
    />
    """
  end

  # One optional column's header cell, by id. Sortable columns keep core's
  # sortable header; every one carries its fit class and drop priority.
  defp column_header(assigns, "duration") do
    ~H"""
    <.sort_header_cell
      field={:estimated_duration}
      sort={%{by: @sort_by, dir: @sort_dir}}
      {ListUi.column_attrs("duration")}
    >
      {gettext("Duration")}
    </.sort_header_cell>
    """
  end

  defp column_header(assigns, "uses") do
    ~H"""
    <.table_default_header_cell {ListUi.column_attrs("uses", "text-right")}>
      {gettext("Uses")}
    </.table_default_header_cell>
    """
  end

  defp column_header(assigns, "last_used") do
    ~H"""
    <.table_default_header_cell {ListUi.column_attrs("last_used")}>
      {gettext("Last used")}
    </.table_default_header_cell>
    """
  end

  defp column_header(assigns, "created") do
    ~H"""
    <.sort_header_cell
      field={:inserted_at}
      sort={%{by: @sort_by, dir: @sort_dir}}
      {ListUi.column_attrs("created")}
    >
      {gettext("Created")}
    </.sort_header_cell>
    """
  end

  defp column_header(assigns, "updated") do
    ~H"""
    <.sort_header_cell
      field={:updated_at}
      sort={%{by: @sort_by, dir: @sort_dir}}
      {ListUi.column_attrs("updated")}
    >
      {gettext("Last edited")}
    </.sort_header_cell>
    """
  end

  defp column_header(assigns, "created_by") do
    ~H"""
    <.table_default_header_cell {ListUi.column_attrs("created_by")}>
      {gettext("Created by")}
    </.table_default_header_cell>
    """
  end

  # One optional column's body cell for `task`, by id — the same order as
  # the header, which is what `fit` hides columns by.
  defp column_cell(assigns, "duration", task) do
    assigns = assign(assigns, task: task)

    ~H"""
    <.table_default_cell>{format_duration(@task)}</.table_default_cell>
    """
  end

  defp column_cell(assigns, "uses", task) do
    assigns = assign(assigns, task: task)

    ~H"""
    <.table_default_cell class="text-right tabular-nums text-base-content/70">
      {get_in(@usage, [@task.uuid, :count]) || 0}
    </.table_default_cell>
    """
  end

  defp column_cell(assigns, "last_used", task) do
    assigns = assign(assigns, task: task)

    ~H"""
    <.table_default_cell class="whitespace-nowrap text-base-content/70">
      {case get_in(@usage, [@task.uuid, :last_used]) do
        nil -> "—"
        at -> L10n.format_date(at)
      end}
    </.table_default_cell>
    """
  end

  defp column_cell(assigns, "created", task) do
    assigns = assign(assigns, task: task)

    ~H"""
    <.table_default_cell class="whitespace-nowrap text-base-content/70">
      {L10n.format_date(@task.inserted_at)}
    </.table_default_cell>
    """
  end

  defp column_cell(assigns, "updated", task) do
    assigns = assign(assigns, task: task)

    ~H"""
    <.table_default_cell class="whitespace-nowrap text-base-content/70">
      {L10n.format_date(@task.updated_at)}
    </.table_default_cell>
    """
  end

  defp column_cell(assigns, "created_by", task) do
    assigns = assign(assigns, task: task)

    ~H"""
    <.table_default_cell class="whitespace-nowrap text-base-content/70">
      <%= if name = Map.get(@creators, @task.uuid) do %>
        <.person name={name} class="max-w-[14rem]" />
      <% else %>
        <span class="text-base-content/40">—</span>
      <% end %>
    </.table_default_cell>
    """
  end
end
