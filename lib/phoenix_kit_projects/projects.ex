defmodule PhoenixKitProjects.Projects do
  @moduledoc "Context for projects, tasks, assignments, and dependencies."

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKit.Activity.Entry, as: ActivityEntry
  alias PhoenixKit.Mentions.Token
  alias PhoenixKit.Utils.Reorder
  alias PhoenixKitProjects.AssigneeSet
  alias PhoenixKitProjects.Checks
  alias PhoenixKitProjects.Gate
  alias PhoenixKitProjects.Members
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Refs

  alias PhoenixKitProjects.Schemas.{
    Assignment,
    Dependency,
    Project,
    ProjectKey,
    Task,
    TaskDependency
  }

  alias PhoenixKitProjects.WorkAmount

  # Dialyzer loses opacity on `MapSet.t()` whenever an empty MapSet
  # (`MapSet.new()` — `%MapSet{map: %{}}`) seeds a recursive helper
  # whose spec is `MapSet.t()` (`%MapSet{map: internal(value)}`).
  # The empty literal isn't a member of the opaque internal type until
  # something has been inserted. The standard-lib functions are used
  # correctly; the warning is a false positive. Suppress at both the
  # callee (the recursive helpers) and the caller (the public fns that
  # seed `MapSet.new()`) — dialyzer attributes `call_without_opaque`
  # to the caller, not the called fn.
  @dialyzer {:no_opaque,
             [
               build_group_tree: 4,
               build_closure_tree: 3,
               list_task_groups: 0,
               task_closure: 2
             ]}

  @typedoc "UUIDv7 string or raw 16-byte binary (Ecto accepts either)."
  @type uuid :: String.t() | <<_::128>>

  @typedoc "Atom-shaped error returned for not-found / missing-resource cases."
  @type error_atom :: :not_found | :template_not_found | :task_not_found

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # Max number of uuids accepted in one reorder call. Compile-env
  # overridable; the default mirrors `phoenix_kit_catalogue`'s cap so
  # any list view that needs a bigger payload signals intent rather
  # than silently exceeding it. Beyond the cap we want to switch to a
  # paged / virtualised approach instead.
  @reorder_max_uuids Application.compile_env(:phoenix_kit_projects, :reorder_max_uuids, 1000)

  # Last-write-wins dedup on a uuid list. Catalogue ships an identical
  # helper (`Helpers.dedupe_keep_last/1`) — repeating the few lines
  # here keeps `phoenix_kit_projects` independent of catalogue and
  # documents the contract: order preserved, last occurrence kept.
  defp dedupe_uuids(uuids) when is_list(uuids) do
    {result, _seen} =
      uuids
      |> Enum.reverse()
      |> Enum.reduce({[], MapSet.new()}, fn uuid, {acc, seen} ->
        if MapSet.member?(seen, uuid),
          do: {acc, seen},
          else: {[uuid | acc], MapSet.put(seen, uuid)}
      end)

    result
  end

  # ── Task library ───────────────────────────────────────────────────

  @task_preloads [
    :default_assigned_team,
    :default_assigned_department,
    default_assigned_person: [:user]
  ]

  # A library task's default assignees (V30), named, in one statement.
  defp task_preloads, do: @task_preloads ++ [assignee_links: AssigneeSet.link_query(:task)]

  # "This project has no start and no finish" — the `lifecycle` feature
  # flag turned explicitly off (a checklist). Expressed in SQL because the
  # dashboard buckets are queries: a lifecycle-less project is never
  # WAITING to be started, so it belongs in Running from the moment it
  # exists rather than parked in the not-started bucket forever.
  #
  # COALESCE, not a bare comparison: absence means "inherit the default",
  # which is on. Only an explicit false counts.
  # Ongoing work (`Project.ongoing?/1`) that is not waiting for a scheduled
  # start: under way without being started (`Project.derived_status/2`).
  defmacrop ongoing_open(p) do
    quote do
      fragment(
        "(COALESCE(? ->> 'completion', 'auto') = 'manual' AND ? = 'immediate')",
        unquote(p).settings,
        unquote(p).start_mode
      )
    end
  end

  defmacrop lifecycle_off(settings) do
    quote do
      fragment(
        "COALESCE(? -> 'features' ->> 'lifecycle', 'true') = 'false'",
        unquote(settings)
      )
    end
  end

  @doc """
  Lists all task-library entries, preloaded with defaults.

  Order: `position ASC, inserted_at ASC`. Date-added is the secondary
  sort (NOT title) so renaming a task doesn't shuffle it in the list
  — a complaint we got from the boss with the prior `title`-secondary
  ordering. After a reorder, dragged tasks claim `1..N` and appear
  above any still-zero ones; among the still-zero tasks, creation
  order wins.

  Options: `:search`, `:sort_by`/`:sort_dir`, `:limit`, and `:ad_hoc` —
  `:exclude` (default: the reusable library only), `:only` (one-off tasks
  minted by a project's quick-add) or `:all`; and `:project_uuids` — only
  tasks assigned in one of those projects (default `:all`, no filter).
  """
  @spec list_tasks(keyword()) :: [Task.t()]
  def list_tasks(opts \\ []) do
    sort_by = Keyword.get(opts, :sort_by, :position)
    sort_dir = Keyword.get(opts, :sort_dir, :asc)
    limit_n = Keyword.get(opts, :limit)

    Task
    |> filter_ad_hoc(Keyword.get(opts, :ad_hoc, :exclude))
    |> filter_task_projects(Keyword.get(opts, :project_uuids, :all))
    |> maybe_search_task(Keyword.get(opts, :search))
    |> task_order_by(sort_by, sort_dir)
    |> maybe_limit(limit_n)
    |> preload(^task_preloads())
    |> repo().all()
  end

  # Task-flavored twin of `maybe_search_name_description/2`: title +
  # description + every language's translated values, escaped ilike.
  defp maybe_search_task(query, search) when is_binary(search) do
    case String.trim(search) do
      "" ->
        query

      q ->
        pattern = "%" <> escape_like(q) <> "%"

        where(
          query,
          [t],
          ilike(t.title, ^pattern) or ilike(t.description, ^pattern) or
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_each(?) AS tr WHERE tr.value->>'title' ILIKE ? OR tr.value->>'description' ILIKE ?)",
              t.translations,
              ^pattern,
              ^pattern
            )
        )
    end
  end

  defp maybe_search_task(query, _), do: query

  defp escape_like(q) do
    q
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  # Defensive: only positive integers actually narrow the query.
  # `nil` / zero / negative / non-integer values fall through to the
  # unbounded query so a stray opt (`limit: ""` from URL params, or
  # a math accident upstream) doesn't return an empty list when the
  # user expected everything.
  @spec maybe_limit(Ecto.Queryable.t(), term()) :: Ecto.Queryable.t()
  defp maybe_limit(query, n) when is_integer(n) and n > 0, do: limit(query, ^n)
  defp maybe_limit(query, _), do: query

  defp task_order_by(query, :position, _dir),
    do: order_by(query, [t], asc: t.position, asc: t.inserted_at, asc: t.uuid)

  defp task_order_by(query, :title, :desc),
    do: order_by(query, [t], desc: t.title, asc: t.inserted_at, asc: t.uuid)

  defp task_order_by(query, :title, _asc),
    do: order_by(query, [t], asc: t.title, asc: t.inserted_at, asc: t.uuid)

  defp task_order_by(query, :inserted_at, :desc),
    do: order_by(query, [t], desc: t.inserted_at, asc: t.uuid)

  defp task_order_by(query, :inserted_at, _asc),
    do: order_by(query, [t], asc: t.inserted_at, asc: t.uuid)

  defp task_order_by(query, :updated_at, :desc),
    do: order_by(query, [t], desc: t.updated_at, asc: t.uuid)

  defp task_order_by(query, :updated_at, _asc),
    do: order_by(query, [t], asc: t.updated_at, asc: t.uuid)

  defp task_order_by(query, :estimated_duration, :desc),
    do: order_by(query, [t], desc: t.estimated_duration, asc: t.title, asc: t.uuid)

  defp task_order_by(query, :estimated_duration, _asc),
    do: order_by(query, [t], asc: t.estimated_duration, asc: t.title, asc: t.uuid)

  defp task_order_by(query, _field, _dir),
    do: order_by(query, [t], asc: t.position, asc: t.inserted_at, asc: t.uuid)

  @doc """
  Next available `position` for a new task — one past the current
  max, falling back to `1` on an empty table. New tasks should be
  inserted with this value so they land at the bottom of the
  user's manual order.
  """
  @spec next_task_position() :: integer()
  def next_task_position do
    case repo().one(from(t in Task, select: max(t.position))) do
      nil -> 1
      n -> n + 1
    end
  end

  @doc "Fetches a task by uuid, or `nil` if not found."
  @spec get_task(uuid()) :: Task.t() | nil
  # Anything that is not a uuid is no task (a mistyped `/tasks/foo/edit`, a
  # crafted event) — nil, never an `Ecto.Query.CastError`.
  def get_task(uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> Task |> preload(^task_preloads()) |> repo().get(uuid)
      :error -> nil
    end
  end

  @doc "Fetches a task by uuid. Raises if not found."
  @spec get_task!(uuid()) :: Task.t()
  def get_task!(uuid) do
    Task |> preload(^task_preloads()) |> repo().get!(uuid)
  end

  @doc "Returns a changeset for the given task."
  @spec change_task(Task.t(), map()) :: Ecto.Changeset.t()
  def change_task(%Task{} = t, attrs \\ %{}), do: Task.changeset(t, attrs)

  @doc """
  Inserts a task and broadcasts `:task_created`.

  `opts`: `:system_rights?` — whether the caller may make default
  conditions that the system answers (`Authz.settings?/1`); without it a
  list of `checks` with one is refused (`Task.changeset/3`).
  """
  @spec create_task(map(), keyword()) :: {:ok, Task.t()} | {:error, Ecto.Changeset.t()}
  def create_task(attrs, opts \\ []) do
    # Auto-assign the next position so new tasks land at the end of
    # the manually-reordered library list. Caller-supplied positions
    # win — covers the cloning paths that explicitly set positions.
    attrs = put_default_position(attrs, &next_task_position/0)

    with {:ok, task} <- %Task{} |> Task.changeset(attrs, opts) |> repo().insert() do
      ProjectsPubSub.broadcast_task(:task_created, %{uuid: task.uuid, title: task.title})
      {:ok, task}
    end
  end

  # Inserts `position: <next>` only if the caller didn't already
  # supply one. Accepts string- or atom-keyed maps (Phoenix forms vs
  # programmatic callers).
  defp put_default_position(attrs, next_fn) when is_map(attrs) do
    cond do
      Map.has_key?(attrs, "position") -> attrs
      Map.has_key?(attrs, :position) -> attrs
      true -> Map.put(attrs, "position", next_fn.())
    end
  end

  @doc """
  Updates a task and broadcasts `:task_updated`.

  Pass `broadcast: false` to skip the broadcast — used by callers that write
  inside their own transaction (e.g. the AI-translation adapter) and don't
  want a `:task_updated` to fire before commit / masquerade as a user edit.

  `system_rights?: true` — see `create_task/2`; the defaults that the system
  answers can then be changed, without it only kept as they are.

  A change of `checks` is refused with an error on `:checks`, nothing written,
  when the task no longer has the defaults `t` was read with: a form opened
  before somebody else's change would put the old list back over it.
  """
  @spec update_task(Task.t(), map(), keyword()) ::
          {:ok, Task.t()} | {:error, Ecto.Changeset.t()}
  def update_task(%Task{} = t, attrs, opts \\ []) do
    with {:ok, updated} <- t |> Task.changeset(attrs, opts) |> write_task() do
      if Keyword.get(opts, :broadcast, true) do
        ProjectsPubSub.broadcast_task(:task_updated, %{uuid: updated.uuid, title: updated.title})
      end

      {:ok, updated}
    end
  end

  # The defaults are judged against the row the changeset was made from
  # (`Task.changeset/3`), so that row has to be the one there is now. The
  # refusal is answered without a rollback — nothing was written — so a
  # caller's own transaction around it may go on.
  defp write_task(%Ecto.Changeset{valid?: true, changes: %{checks: _}} = cs) do
    %Task{uuid: uuid, checks: opened_on} = cs.data

    repo().transaction(fn ->
      stored =
        repo().one(
          from(t in Task, where: t.uuid == ^uuid, select: t.checks, lock: "FOR NO KEY UPDATE")
        )

      if stored in [opened_on, nil] do
        with {:error, cs} <- repo().update(cs), do: repo().rollback(cs)
      else
        message = PhoenixKitProjects.Checks.error_message(:changed)
        {:error, %{Ecto.Changeset.add_error(cs, :checks, message) | action: :update}}
      end
    end)
    |> case do
      {:ok, answer} -> answer
      {:error, _} = error -> error
    end
  end

  defp write_task(cs), do: repo().update(cs)

  @doc """
  Deletes a task and broadcasts `:task_deleted`.

  Every project row using the task goes first, each through
  `delete_assignment/1` — the page's own delete, which takes its subtasks,
  portal files and one-off tasks along and announces each row. Left to the
  database's cascade, the rows went unannounced, their subtasks' one-off
  tasks stayed, and a sub-project row under one was cascaded away, leaving
  the sub-project standalone (codex). As on the page, a task with a
  sub-project somewhere below it is refused (`{:error, :subproject_below}`):
  that project is moved or deleted on its own first.
  """
  @spec delete_task(Task.t()) :: {:ok, Task.t()} | {:error, Ecto.Changeset.t() | atom()}
  def delete_task(%Task{} = t), do: delete_task(t, 3)

  # One of the task's rows, read again first; the project it was deleted
  # from, or nothing.
  defp delete_row_of_task(row, %Task{uuid: task_uuid}) do
    case repo().get(Assignment, row.uuid) do
      %Assignment{task_uuid: ^task_uuid, child_project_uuid: nil} = fresh ->
        # Decided again under the lock: a sub-project put under it since
        # the check above is refused, never taken along (vibe).
        case delete_assignment(fresh, refuse_subproject: true) do
          {:ok, _} -> [fresh.project_uuid]
          _ -> []
        end

      _ ->
        []
    end
  end

  defp delete_task(%Task{} = t, attempts) do
    rows = from(a in Assignment, where: a.task_uuid == ^t.uuid) |> repo().all()

    if Enum.any?(rows, &subproject_below?/1) do
      {:error, :subproject_below}
    else
      # Re-read each: a row under another row of the same task went with
      # that row's branch and is simply gone when its turn comes.
      # A row that no longer names this task (made a sub-project's link
      # meanwhile: same uuid, the task cleared) is not this delete's to take:
      # following it would delete that sub-project (codex).
      touched = Enum.flat_map(rows, &delete_row_of_task(&1, t))

      # A project that lost its only open task is complete now: settled as
      # every other removal path settles it (`recompute_project_completion/1`
      # after a removal), which the library delete skipped.
      touched |> Enum.uniq() |> Enum.each(&recompute_project_completion/1)

      # A one-off task went with its last row. The task row is locked
      # before it goes: a row added meanwhile (its insert holds the task
      # for its foreign key) is waited for and then seen, and taken through
      # its own delete on another pass, instead of cascaded away unannounced
      # (vibe). A task that keeps gaining rows is refused.
      delete_task_row(t, attempts)
      |> case do
        {:retried, result} ->
          result

        {:ok, deleted} ->
          ProjectsPubSub.broadcast_task(:task_deleted, %{uuid: deleted.uuid, title: deleted.title})

          {:ok, deleted}

        error ->
          error
      end
    end
  end

  @doc "Total number of tasks in the library."
  @spec count_tasks(keyword()) :: non_neg_integer()
  def count_tasks(opts \\ []) do
    Task
    |> filter_ad_hoc(Keyword.get(opts, :ad_hoc, :exclude))
    |> filter_task_projects(Keyword.get(opts, :project_uuids, :all))
    |> maybe_search_task(Keyword.get(opts, :search))
    |> repo().aggregate(:count, :uuid)
  end

  # One-off tasks (V15) are library rows only by storage: every library
  # surface excludes them unless it asks. `:only` is the library page's
  # "One-off" lens; `:all` is for code that must see every row (usage
  # counts, deletes).
  defp filter_ad_hoc(query, :exclude), do: where(query, [t], t.ad_hoc == false)
  defp filter_ad_hoc(query, :only), do: where(query, [t], t.ad_hoc == true)
  defp filter_ad_hoc(query, :all), do: query

  # `:project_uuids` — only tasks assigned in one of these projects (`:all`,
  # the default, applies no filter). The library page's One-off lens passes
  # the viewer's visible projects: a one-off belongs to its project, and its
  # title must not reach someone who cannot open that project.
  defp filter_task_projects(query, :all), do: query
  defp filter_task_projects(query, []), do: where(query, false)

  defp filter_task_projects(query, project_uuids) when is_list(project_uuids) do
    assigned_here =
      from(a in Assignment,
        where: a.project_uuid in ^project_uuids and not is_nil(a.task_uuid),
        select: a.task_uuid
      )

    where(query, [t], t.uuid in subquery(assigned_here))
  end

  @doc """
  Returns `%{assignment_uuid => published_comment_count}` for the
  given assignment uuids. Single grouped query (no N queries).

  Returns `%{}` if the `phoenix_kit_comments` module isn't loaded
  (host hasn't installed it) or if anything goes wrong at the query
  level — the comments badge is purely informational, never blocking,
  so any failure degrades silently.
  """
  @spec comment_counts_for_assignments([uuid()]) ::
          %{optional(String.t()) => non_neg_integer()}
  def comment_counts_for_assignments([]), do: %{}

  def comment_counts_for_assignments(assignment_uuids) when is_list(assignment_uuids) do
    if Code.ensure_loaded?(PhoenixKitComments.Comment) do
      do_count_assignment_comments(assignment_uuids)
    else
      %{}
    end
  rescue
    # Comments are optional — UndefinedFunctionError covers
    # cross-module Hex skew, Postgrex/Ownership covers DB transients.
    # Anything else surfaces.
    UndefinedFunctionError -> %{}
    Postgrex.Error -> %{}
    DBConnection.OwnershipError -> %{}
  catch
    :exit, _reason -> %{}
  end

  defp do_count_assignment_comments(assignment_uuids) do
    from(c in PhoenixKitComments.Comment,
      where:
        c.resource_type == "assignment" and c.resource_uuid in ^assignment_uuids and
          c.status == "published",
      group_by: c.resource_uuid,
      select: {c.resource_uuid, count(c.uuid)}
    )
    |> repo().all()
    |> Map.new()
  end

  @doc """
  Re-indexes the supplied task uuids into positions `1..N`. Used by
  the task-library list-view DnD handler.

  No parent scope — the task library is a flat collection. UUIDs not
  found in the table are dropped silently (the LV may have a stale
  view of the page when the user dragged). Duplicates in the input
  list are deduped last-write-wins.

  Two-pass write inside a transaction: pass 1 stamps `position =
  -idx`, pass 2 stamps `position = idx`. Sidesteps any future unique
  index on `position` and stays atomic.

  The `@reorder_max_uuids` cap is checked against the **raw input
  list length**, before dedup — a payload over the cap signals a
  misbehaving client (real users can't drag 1000+ rows in one
  batched event), so the rejection is a guard, not a real-user
  constraint.

  Returns `:ok` on success, `{:error, :too_many_uuids}` past the cap,
  or `{:error, reason}` on a DB failure. Audit rows are written for
  every outcome (success carries the count + first-uuid; rejection
  paths log via `log_reorder_rejected/3` shape).
  """
  @spec reorder_tasks([uuid()], keyword()) ::
          :ok | {:error, :too_many_uuids | term()}
  def reorder_tasks(ordered_uuids, opts \\ [])

  def reorder_tasks(ordered_uuids, opts)
      when is_list(ordered_uuids) and length(ordered_uuids) > @reorder_max_uuids do
    log_reorder_rejected("task", :too_many_uuids, length(ordered_uuids), opts)
    {:error, :too_many_uuids}
  end

  def reorder_tasks(ordered_uuids, opts) when is_list(ordered_uuids) do
    unique_uuids = dedupe_uuids(ordered_uuids)

    case write_task_positions(unique_uuids, Keyword.get(opts, :ad_hoc, :exclude)) do
      {:ok, 0} ->
        # All uuids stale — silent no-op (no audit row); the LV will
        # snap back to persisted state on its next reload.
        :ok

      {:ok, count} ->
        log_reorder_success("task", List.first(unique_uuids), count, opts)
        :ok

      {:error, reason} ->
        log_reorder_db_error("task", unique_uuids, opts)
        {:error, reason}
    end
  end

  # Only rows of the half the caller reorders (`:ad_hoc`, default the
  # library): the One-off lens's administrator-only rule was keyed on the
  # lens, so a library reorder naming one-off uuids renumbered rows of
  # projects the caller cannot open (vibe).
  defp write_task_positions(unique_uuids, ad_hoc) do
    rows = fn uuid -> Task |> where([t], t.uuid == ^uuid) |> filter_ad_hoc(ad_hoc) end

    repo().transaction(fn ->
      pairs = Enum.with_index(unique_uuids, 1)

      # Pass 1: stamp negatives so a future unique index on `position`
      # wouldn't collide with the source rows still holding their old
      # values.
      Enum.each(pairs, fn {uuid, idx} ->
        uuid |> rows.() |> repo().update_all(set: [position: -idx])
      end)

      # Pass 2: stamp the final positives. `update_all` returns
      # `{count, _}` per row; we sum the second pass to get the true
      # number of rows touched (drops uuids that didn't match the
      # table).
      pairs
      |> Enum.reduce(0, fn {uuid, idx}, total ->
        {n, _} = uuid |> rows.() |> repo().update_all(set: [position: idx])

        total + n
      end)
    end)
  end

  defp log_reorder_success(kind, first_uuid, count, opts) do
    extra = Keyword.get(opts, :metadata, %{})

    log_activity(%{
      action: "#{kind}.reordered",
      mode: "manual",
      actor_uuid: opts[:actor_uuid],
      resource_type: kind,
      resource_uuid: first_uuid,
      metadata: Map.merge(%{"count" => count}, extra)
    })
  end

  defp log_reorder_rejected(kind, reason, count, opts) do
    log_activity(%{
      action: "#{kind}.reorder_rejected",
      mode: "manual",
      actor_uuid: opts[:actor_uuid],
      resource_type: kind,
      metadata: %{"reason" => to_string(reason), "count" => count}
    })
  end

  defp log_reorder_db_error(kind, uuids, opts) do
    log_activity(%{
      action: "#{kind}.reorder_failed",
      mode: "manual",
      actor_uuid: opts[:actor_uuid],
      resource_type: kind,
      metadata: %{"count" => length(uuids), "uuids" => Enum.take(uuids, 20)}
    })
  end

  # Reorder logging fires from the context layer (not the LV layer where
  # `Activity.log/2` lives). Core's log never raises, so a logging failure
  # never crashes the primary operation.
  defp log_activity(payload) do
    PhoenixKit.Activity.log(Map.put_new(payload, :module, "projects"))
    :ok
  end

  @doc """
  Returns the flat task list with a `%{task_uuid => [Task]}` map of
  the directed `TaskDependency` edges (`task → depends_on_task`) for
  badge rendering. Used by the task-library list view (the default
  view mode).
  """
  @spec list_tasks_with_deps() :: %{
          tasks: [Task.t()],
          deps_by_task: %{optional(String.t()) => [Task.t()]}
        }
  def list_tasks_with_deps(opts \\ []) do
    tasks = list_tasks(opts)
    %{tasks: tasks, deps_by_task: deps_by_task_map(tasks)}
  end

  @doc """
  Returns task-library "groups" — rooted dependency trees.

  Each group has one root (a task that nothing else depends on,
  i.e. has no incoming `depends_on_task_uuid` edge) plus its full
  transitive closure of task-template deps. Tasks shared across
  multiple roots **appear in each group** — duplication is the point
  of the grouped view: it surfaces "this task is reused across N
  workflows."

  Tasks with no deps either way (no incoming and no outgoing edges)
  are returned in `:standalone` instead of being padded out as
  one-task groups, so the group view doesn't look like 50 tiny cards
  for unrelated singletons.

  Returns `%{trees: [closure_node()], standalone: [Task.t()]}` where
  each `closure_node()` has `:task`, `:children`, `:cycle?`,
  `:already_in_project?` (the last is `false` here — this view isn't
  scoped to a project; the field is kept for shape compatibility with
  `task_closure/2`).
  """
  @spec list_task_groups() :: %{trees: [closure_node()], standalone: [Task.t()]}
  def list_task_groups do
    tasks = list_tasks()
    edges = repo().all(TaskDependency)
    task_by_uuid = Map.new(tasks, &{&1.uuid, &1})

    out_edges = Enum.group_by(edges, & &1.task_uuid, & &1.depends_on_task_uuid)
    has_incoming = MapSet.new(edges, & &1.depends_on_task_uuid)
    has_outgoing = MapSet.new(Map.keys(out_edges))

    {root_uuids, leaf_only_uuids} =
      Enum.split_with(tasks, fn t ->
        # "Root" = no other task depends on it. Includes tasks that
        # themselves have outgoing deps (the typical workflow root).
        not MapSet.member?(has_incoming, t.uuid) and MapSet.member?(has_outgoing, t.uuid)
      end)

    standalone =
      tasks
      |> Enum.reject(fn t ->
        MapSet.member?(has_incoming, t.uuid) or MapSet.member?(has_outgoing, t.uuid)
      end)
      |> Enum.sort_by(& &1.title)

    # Tasks that are only-a-leaf (depended on but no outgoing deps)
    # would never be a root — they show up under their parents.
    _ = leaf_only_uuids

    trees =
      root_uuids
      |> Enum.sort_by(& &1.title)
      |> Enum.map(fn root ->
        build_group_tree(root.uuid, MapSet.new(), task_by_uuid, out_edges)
      end)
      |> Enum.reject(&is_nil/1)

    %{trees: trees, standalone: standalone}
  end

  @spec build_group_tree(uuid(), MapSet.t(), map(), map()) :: closure_node() | nil
  defp build_group_tree(task_uuid, visited, task_by_uuid, out_edges) do
    if MapSet.member?(visited, task_uuid) do
      case Map.get(task_by_uuid, task_uuid) do
        nil -> nil
        task -> %{task: task, children: [], cycle?: true, already_in_project?: false}
      end
    else
      case Map.get(task_by_uuid, task_uuid) do
        nil ->
          nil

        task ->
          next_visited = MapSet.put(visited, task_uuid)
          children_uuids = Map.get(out_edges, task_uuid, [])

          children =
            children_uuids
            |> Enum.sort()
            |> Enum.map(&build_group_tree(&1, next_visited, task_by_uuid, out_edges))
            |> Enum.reject(&is_nil/1)

          %{task: task, children: children, cycle?: false, already_in_project?: false}
      end
    end
  end

  defp deps_by_task_map(tasks) do
    edges = repo().all(TaskDependency)
    task_by_uuid = Map.new(tasks, &{&1.uuid, &1})

    edges
    |> Enum.group_by(& &1.task_uuid, &Map.get(task_by_uuid, &1.depends_on_task_uuid))
    |> Map.new(fn {k, deps} ->
      {k, deps |> Enum.reject(&is_nil/1) |> Enum.sort_by(& &1.title)}
    end)
  end

  # ── Task template dependencies ─────────────────────────────────

  @doc "Template-level dependencies declared on the given task."
  @spec list_task_dependencies(uuid()) :: [TaskDependency.t()]
  def list_task_dependencies(task_uuid) do
    TaskDependency
    |> where([d], d.task_uuid == ^task_uuid)
    |> preload(:depends_on_task)
    |> repo().all()
  end

  @doc "Adds a template-level dependency from one task to another."
  @spec add_task_dependency(uuid(), uuid()) ::
          {:ok, TaskDependency.t()} | {:error, Ecto.Changeset.t()}
  def add_task_dependency(task_uuid, depends_on_task_uuid) do
    %TaskDependency{}
    |> TaskDependency.changeset(%{
      task_uuid: task_uuid,
      depends_on_task_uuid: depends_on_task_uuid
    })
    |> repo().insert()
  end

  @doc "Removes a template-level dependency. Returns `{:error, :not_found}` if missing."
  @spec remove_task_dependency(uuid(), uuid()) ::
          {:ok, TaskDependency.t()}
          | {:error, :not_found | Ecto.Changeset.t()}
  def remove_task_dependency(task_uuid, depends_on_task_uuid) do
    case repo().get_by(TaskDependency,
           task_uuid: task_uuid,
           depends_on_task_uuid: depends_on_task_uuid
         ) do
      nil -> {:error, :not_found}
      dep -> repo().delete(dep)
    end
  end

  @doc "Tasks that the given task does not yet depend on (for the dependency picker)."
  @spec available_task_dependencies(uuid()) :: [Task.t()]
  def available_task_dependencies(task_uuid) do
    existing =
      from(d in TaskDependency, where: d.task_uuid == ^task_uuid, select: d.depends_on_task_uuid)

    from(t in Task,
      where: t.uuid != ^task_uuid and t.uuid not in subquery(existing),
      order_by: [asc: t.title]
    )
    |> repo().all()
  end

  defp duplicate_constraint?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn {_, {_, opts}} -> Keyword.get(opts, :constraint) == :unique end)
  end

  # ── Task closure (transitive task-template dependencies) ─────────

  @typedoc """
  A node in the task-template dependency closure tree.

  - `:task` — the `Task` schema struct, with task-level preloads.
  - `:children` — child trees (the tasks this one depends on,
    transitively).
  - `:cycle?` — `true` if this node was reached via a cycle in the
    template graph and traversal stopped here. `TaskDependency` doesn't
    enforce acyclicity, so this flag lets the UI render a warning
    instead of spinning forever.
  - `:already_in_project?` — `true` if an assignment for this task
    already exists in the target project. UI uses this to show the
    node as "already there" (won't be re-added on save) — applies to
    every node in the tree, including the root.
  """
  @type closure_node :: %{
          task: Task.t(),
          children: [closure_node()],
          cycle?: boolean(),
          already_in_project?: boolean()
        }

  @doc """
  Builds the task-template dependency closure rooted at `root_task_uuid`.

  Traverses `TaskDependency` edges (`task → depends_on_task`) outward
  from the root, returning a tree the UI can render with checkboxes
  for pruning. `project_uuid` is used to mark which nodes already have
  an assignment in the target project — those are skipped on save
  (the assignment-form's "drag in closure" flow won't duplicate them).

  Returns `nil` if `root_task_uuid` doesn't resolve to a task. Cycles
  in the template graph are detected and short-circuited; the cycle
  node has `cycle?: true` and no children.
  """
  @spec task_closure(uuid(), uuid()) :: closure_node() | nil
  def task_closure(root_task_uuid, project_uuid) do
    in_project = assignment_task_uuid_set(project_uuid)
    build_closure_tree(root_task_uuid, MapSet.new(), in_project)
  end

  @spec build_closure_tree(uuid(), MapSet.t(), MapSet.t()) :: closure_node() | nil
  defp build_closure_tree(task_uuid, visited, in_project) do
    if MapSet.member?(visited, task_uuid) do
      case get_task(task_uuid) do
        nil ->
          nil

        task ->
          %{
            task: task,
            children: [],
            cycle?: true,
            already_in_project?: MapSet.member?(in_project, task_uuid)
          }
      end
    else
      case get_task(task_uuid) do
        nil ->
          nil

        task ->
          next_visited = MapSet.put(visited, task_uuid)
          dep_uuids = list_task_dependency_uuids(task_uuid)

          children =
            dep_uuids
            |> Enum.map(&build_closure_tree(&1, next_visited, in_project))
            |> Enum.reject(&is_nil/1)

          %{
            task: task,
            children: children,
            cycle?: false,
            already_in_project?: MapSet.member?(in_project, task_uuid)
          }
      end
    end
  end

  defp list_task_dependency_uuids(task_uuid) do
    TaskDependency
    |> where([d], d.task_uuid == ^task_uuid)
    |> select([d], d.depends_on_task_uuid)
    |> repo().all()
  end

  defp assignment_task_uuid_set(project_uuid) do
    Assignment
    |> where([a], a.project_uuid == ^project_uuid)
    |> select([a], a.task_uuid)
    |> repo().all()
    |> MapSet.new()
  end

  @doc """
  Flattens a `closure_node()` tree into a `%{task_uuid => %Task{}}` map.

  Used by the save path to enumerate every task that *might* become an
  assignment (before applying the user's exclusions). `Map` rather than
  list because the same task can appear multiple times across branches
  if two parents both depend on it — the map dedups by uuid.
  """
  @spec flatten_closure(closure_node() | nil) :: %{optional(String.t()) => Task.t()}
  def flatten_closure(nil), do: %{}

  def flatten_closure(%{task: task, children: children}) do
    Enum.reduce(children, %{task.uuid => task}, fn child, acc ->
      Map.merge(acc, flatten_closure(child))
    end)
  end

  @doc """
  When an assignment is created, auto-create assignment-level dependencies
  from the task template's defaults (linking to sibling assignments already
  in the same project).

  Idempotent: duplicate `(assignment_uuid, depends_on_uuid)` pairs return
  a unique-constraint changeset, which we translate into a no-op (already
  exists is the desired end state). All inserts run in a single
  transaction so a partial failure rolls the batch back.
  """
  @spec apply_template_dependencies(Assignment.t()) ::
          :ok | {:ok, term()} | {:error, term()}
  def apply_template_dependencies(assignment) do
    targets = template_dep_targets(assignment)
    dependents = template_dep_dependents(assignment)

    if targets == [] and dependents == [] do
      :ok
    else
      repo().transaction(fn -> collect_template_deps(assignment, targets, dependents) end)
      |> case do
        {:ok, deps} ->
          # Per-edge `:dependency_added` broadcasts were suppressed inside the
          # transaction; emit them now the batch has committed so a rollback
          # can't leak an edge that never persisted.
          Enum.each(deps, &broadcast_dep(&1, :dependency_added))
          {:ok, deps}

        {:error, _reason} = err ->
          err
      end
    end
  end

  # Inserts each template-derived dependency (broadcast-suppressed) inside the
  # caller's transaction, accumulating the created `Dependency` rows for the
  # post-commit broadcast. A `nil` from `add_template_dep_in_tx/2` is an
  # already-existing edge (idempotent skip).
  #
  # Both ways round: the new row waits on the prerequisites already in the
  # project (`targets`), and the rows already there whose task waits on this
  # one (`dependents`) come to wait on it — the rule is "both tasks in the
  # same project", whichever was added first. A dependent's edge that would
  # close a loop through edges drawn by hand (or, where the strict order acts,
  # through a parent) is left out rather than refused, so it does not take the
  # rest of the batch down with it.
  defp collect_template_deps(assignment, targets, dependents) do
    forward =
      Enum.reduce(targets, [], fn target, acc ->
        case add_template_dep_in_tx(assignment, target) do
          nil -> acc
          dep -> [dep | acc]
        end
      end)

    Enum.reduce(dependents, forward, fn dependent, acc ->
      if closes_circle?(assignment.project_uuid, dependent, assignment.uuid, []) do
        acc
      else
        case add_template_dep_in_tx(%{uuid: dependent}, assignment.uuid) do
          nil -> acc
          dep -> [dep | acc]
        end
      end
    end)
  end

  defp template_dep_targets(assignment) do
    TaskDependency
    |> where([d], d.task_uuid == ^assignment.task_uuid)
    |> select([d], d.depends_on_task_uuid)
    |> repo().all()
    |> project_assignments_of(assignment)
  end

  # The rows already in the project whose library task waits on this one.
  # Not one already started or done: it would come to wait on a task added
  # after it, finished work standing behind an unstarted prerequisite.
  defp template_dep_dependents(assignment) do
    TaskDependency
    |> where([d], d.depends_on_task_uuid == ^assignment.task_uuid)
    |> select([d], d.task_uuid)
    |> repo().all()
    |> project_assignments_of(assignment)
    |> not_started()
  end

  defp not_started([]), do: []

  defp not_started(assignment_uuids) do
    from(a in Assignment,
      where: a.uuid in ^assignment_uuids and a.status not in ["in_progress", "done"],
      select: a.uuid
    )
    |> repo().all()
  end

  defp project_assignments_of([], _assignment), do: []

  defp project_assignments_of(task_uuids, assignment) do
    from(a in Assignment,
      where:
        a.project_uuid == ^assignment.project_uuid and
          a.task_uuid in ^task_uuids and
          a.uuid != ^assignment.uuid,
      select: a.uuid
    )
    |> repo().all()
  end

  defp add_template_dep_in_tx(assignment, dep_assignment_uuid) do
    # `broadcast: false` — emitted post-commit by `apply_template_dependencies/1`.
    # Returns the dep (to broadcast later) or nil for an already-existing edge
    # — looked for first: a unique violation would abort this transaction.
    if dependency_exists?(assignment.uuid, dep_assignment_uuid) do
      nil
    else
      case add_dependency(assignment.uuid, dep_assignment_uuid, broadcast: false) do
        {:ok, dep} ->
          dep

        {:error, %Ecto.Changeset{} = cs} ->
          if duplicate_constraint?(cs), do: nil, else: repo().rollback(cs)
      end
    end
  end

  defp dependency_exists?(%Assignment{uuid: a}, %Assignment{uuid: b}),
    do: dependency_exists?(a, b)

  defp dependency_exists?(a, b) when is_binary(a) and is_binary(b) do
    from(d in Dependency, where: d.assignment_uuid == ^a and d.depends_on_uuid == ^b)
    |> repo().exists?()
  end

  defp dependency_exists?(_a, _b), do: false

  # ── Projects ───────────────────────────────────────────────────────

  @doc """
  Lists projects.

  Options:
    * `:archived` — `false` (default) hides archived; `true` shows only
      archived; `:all` returns both.
    * `:include_templates` — default `false`.
    * `:include_subprojects` — default `false`: a project nested under
      another is reached through its parent. `true` lists them flat beside
      the top-level ones (the projects list's "include sub-projects").
  """
  @spec list_projects(keyword()) :: [Project.t()]
  def list_projects(opts \\ []) do
    archived = Keyword.get(opts, :archived, false)
    include_templates = Keyword.get(opts, :include_templates, false)
    sort_by = Keyword.get(opts, :sort_by, :position)
    sort_dir = Keyword.get(opts, :sort_dir, :asc)
    limit_n = Keyword.get(opts, :limit)
    status_slug = Keyword.get(opts, :current_status_slug, :all)

    Project
    |> maybe_exclude_templates(include_templates)
    |> maybe_exclude_subprojects(Keyword.get(opts, :include_subprojects, false))
    |> maybe_filter_archived(archived)
    |> maybe_filter_status(status_slug)
    |> maybe_search_name_description(Keyword.get(opts, :search))
    |> maybe_scope_to_viewer(Keyword.get(opts, :viewer))
    |> project_order_by(sort_by, sort_dir)
    |> maybe_limit(limit_n)
    |> repo().all()
  end

  @doc """
  `list_projects/1` narrowed to what a scope may actually see.

  Site admins (`projects.admin_all`) get the unfiltered list. Everyone else
  gets only the projects they hold through membership or a group grant —
  the index used to show every project on the site to anyone who could
  reach the module, which since the permission split is a population that
  legitimately includes contractors.

  Filtering happens IN SQL (a uuid set from one grants query), not by
  loading everything and rejecting in memory.
  """
  @spec list_projects_for(term(), keyword()) :: [Project.t()]
  def list_projects_for(scope, opts \\ []) do
    if PhoenixKitProjects.Authz.admin_all?(scope) do
      list_projects(opts)
    else
      case PhoenixKitProjects.Authz.subject_user_uuid_of(scope) do
        nil -> []
        user_uuid -> list_projects(Keyword.put(opts, :viewer, user_uuid))
      end
    end
  end

  # nil viewer = no narrowing (the admin path). A viewer with zero
  # accessible projects yields `uuid in []`, which is an empty result —
  # fail-closed by construction rather than by a forgotten branch.
  defp maybe_scope_to_viewer(query, nil), do: query

  defp maybe_scope_to_viewer(query, user_uuid) when is_binary(user_uuid) do
    # `accessible_project_uuids/1`, not `accessible_projects/1` — this only
    # needs the uuid set to narrow a WHERE clause, and the full-struct form
    # would load every accessible project just to throw the rest away.
    #
    # Plus everything nested under those (Max, 2026-11-25): a sub-project is
    # read by whoever reads a project above it (`Authz`), so a list, count
    # or bucket never leaves out one its page would open. One read per level.
    uuids = visible_project_uuids(user_uuid)

    from(p in query, where: p.uuid in ^uuids)
  end

  defp scope_assignments_to_viewer(query, nil), do: query

  defp scope_assignments_to_viewer(query, user_uuid) when is_binary(user_uuid) do
    uuids = visible_project_uuids(user_uuid)
    from(a in query, where: a.project_uuid in ^uuids)
  end

  # Sort by `position` is the canonical "manual" mode and gets a
  # multi-key tiebreak so the order is stable even when many rows
  # share `position: 0` (newly inserted projects that haven't been
  # touched by a drag). Other sorts get the same `inserted_at`/`uuid`
  # tiebreaks for the same reason.
  defp project_order_by(query, :position, _dir) do
    order_by(query, [p], asc: p.position, asc: p.inserted_at, asc: p.uuid)
  end

  defp project_order_by(query, :name, :desc),
    do: order_by(query, [p], desc: p.name, asc: p.inserted_at, asc: p.uuid)

  defp project_order_by(query, :name, _asc),
    do: order_by(query, [p], asc: p.name, asc: p.inserted_at, asc: p.uuid)

  defp project_order_by(query, :inserted_at, :desc),
    do: order_by(query, [p], desc: p.inserted_at, asc: p.uuid)

  defp project_order_by(query, :inserted_at, _asc),
    do: order_by(query, [p], asc: p.inserted_at, asc: p.uuid)

  defp project_order_by(query, :updated_at, :desc),
    do: order_by(query, [p], desc: p.updated_at, asc: p.uuid)

  defp project_order_by(query, :updated_at, _asc),
    do: order_by(query, [p], asc: p.updated_at, asc: p.uuid)

  # Unknown sort field — fall back to position so an unrecognised
  # query param doesn't blow up.
  defp project_order_by(query, _field, _dir),
    do: order_by(query, [p], asc: p.position, asc: p.inserted_at, asc: p.uuid)

  defp maybe_exclude_templates(q, true), do: q
  defp maybe_exclude_templates(q, _), do: where(q, [p], p.is_template == false)

  # A project that is embedded as a sub-project of another project (V127 —
  # its uuid is some assignment's `child_project_uuid`) is reached by drilling
  # into its parent's timeline, never as a standalone row. So every top-level
  # listing/bucket/count excludes it. `not in subquery` is self-correcting: if
  # the linking assignment ever disappears, the project re-surfaces at the top
  # level on its own rather than orphaning.
  # A submission waiting on a decision is a REQUEST, not work — see
  # `review_assignment/3`. `list_assignments/1` already drops them, but the
  # aggregates read the table directly, so without this a stranger's
  # unreviewed report lands in a project's task count, adds a `todo` to the
  # dashboard breakdown and drags the progress average down before anybody
  # agreed to it. The rule is "out of the plan, the counts and every view
  # until somebody decides", so it has to hold everywhere the plan is
  # measured, not only where it is listed.
  defp accepted_only(q), do: where(q, [a], a.review_status == "accepted")

  # A task with subtasks is the sum of them, so the aggregates count only
  # the rows with nothing (accepted) under them — `Outline.leaves/1` in SQL.
  # A subquery over the schema, never a table name: the tables may be
  # prefixed.
  defp leaves_only(q) do
    where(q, [a], a.uuid not in subquery(parent_uuids_query()))
  end

  defp parent_uuids_query do
    from(c in Assignment,
      where: not is_nil(c.parent_uuid) and c.review_status == "accepted",
      select: c.parent_uuid
    )
  end

  defp maybe_exclude_subprojects(q, true), do: q
  defp maybe_exclude_subprojects(q, _), do: exclude_subprojects(q)

  defp exclude_subprojects(q) do
    children =
      from(a in Assignment, where: not is_nil(a.child_project_uuid), select: a.child_project_uuid)

    where(q, [p], p.uuid not in subquery(children))
  end

  defp maybe_filter_archived(q, :all), do: q
  defp maybe_filter_archived(q, true), do: where(q, [p], not is_nil(p.archived_at))
  defp maybe_filter_archived(q, _false_or_nil), do: where(q, [p], is_nil(p.archived_at))

  # Workflow-status filter (V125). `:all` = no filter, `nil` = "no status
  # set", a slug = exact match. The slug is the stable cross-boundary
  # identity, so the filter matches both pre-start (catalog-backed) and
  # post-start (cemented) projects whose selected status shares the slug.
  defp maybe_filter_status(q, :all), do: q
  defp maybe_filter_status(q, nil), do: where(q, [p], is_nil(p.current_status_slug))

  defp maybe_filter_status(q, slug) when is_binary(slug),
    do: where(q, [p], p.current_status_slug == ^slug)

  @doc """
  Fetches a project by uuid or by key (`ACME`, a current or former one —
  `PhoenixKitProjects.Refs`), or `nil`. Anything that is neither answers
  `nil` rather than raising, so a page can take its `:id` segment as typed.
  """
  @spec get_project(uuid() | String.t()) :: Project.t() | nil
  def get_project(id) do
    case Refs.parse(id) do
      {:uuid, uuid} -> repo().get(Project, uuid)
      {:project, key} -> project_by_key(key)
      _ -> nil
    end
  end

  @doc "Fetches a project by uuid or key. Raises if not found."
  @spec get_project!(uuid() | String.t()) :: Project.t()
  def get_project!(id) do
    case get_project(id) do
      %Project{} = project -> project
      nil -> raise Ecto.NoResultsError, queryable: Project
    end
  end

  @doc """
  The project a key names — its current key or one it was renamed from
  (the registry keeps every key a project has had, chain V22). `nil` for
  an unknown key and for one whose project is gone.
  """
  @spec project_by_key(String.t()) :: Project.t() | nil
  def project_by_key(key) when is_binary(key) do
    key = Refs.normalize_key(key)

    key &&
      repo().one(
        from(p in Project,
          join: k in ProjectKey,
          on: k.project_uuid == p.uuid,
          where: k.key == ^key,
          limit: 1
        )
      )
  end

  def project_by_key(_), do: nil

  @doc """
  The keys a project answered to before its current one, newest first —
  they keep resolving (`project_by_key/1`) and are never handed to
  another project.
  """
  @spec former_keys(Project.t()) :: [String.t()]
  def former_keys(%Project{uuid: uuid, key: current}) do
    repo().all(
      from(k in ProjectKey,
        where: k.project_uuid == type(^uuid, UUIDv7) and k.key != ^(current || ""),
        order_by: [desc: k.inserted_at],
        select: k.key
      )
    )
  end

  @doc """
  Is `key` already somebody's: held by a live project, or remembered by the
  registry (renamed away from, or its project deleted — a key is never
  handed to another project). Normalised like `Refs.normalize_key/1`; a
  blank or a non-string is not taken.
  """
  @spec key_taken?(term()) :: boolean()
  def key_taken?(key) do
    case Refs.normalize_key(key) do
      nil ->
        false

      key ->
        repo().exists?(from(k in ProjectKey, where: k.key == ^key)) or
          repo().exists?(from(p in Project, where: p.key == ^key))
    end
  end

  @doc """
  The key `name` suggests for a new project, free of every key in use or
  retired (`Refs.suggest_key/2`'s rule).
  """
  @spec suggest_project_key(String.t() | nil) :: String.t()
  def suggest_project_key(name) do
    taken = MapSet.new(repo().all(from(k in ProjectKey, select: k.key)))
    Refs.suggest_key(name, &MapSet.member?(taken, &1))
  end

  @doc """
  The task a ref names (`ACME-42`, through the project's current or a
  former key) or a uuid; `nil` otherwise. Preloaded like `get_assignment/1`.
  """
  @spec assignment_by_ref(term()) :: Assignment.t() | nil
  def assignment_by_ref(ref), do: get_assignment(ref)

  @doc """
  Fetches multiple projects by uuid in a single query, returning a
  `%{uuid => Project.t()}` map. Missing uuids are silently dropped from
  the result rather than raising — callers can detect them by checking
  `Map.has_key?/2` or comparing the result's keys to the input list.

  Avoids the per-row N+1 host apps would otherwise write to render a
  list of records with linked projects (e.g. an orders index page
  showing each row's project name). Nil + duplicate uuids in the input
  are tolerated.

  Returns an empty map for an empty list.

  ## Examples

      iex> %{name: name} = Projects.get_projects([uuid_a, uuid_b])[uuid_a]
      iex> name
      "Alpha"

      iex> Projects.get_projects([])
      %{}

  """
  @spec get_projects([uuid() | nil]) :: %{uuid() => Project.t()}
  def get_projects([]), do: %{}

  def get_projects(uuids) when is_list(uuids) do
    uuids
    |> Enum.flat_map(&uuid_or_none/1)
    |> Enum.uniq()
    |> case do
      [] ->
        %{}

      cleaned ->
        Project
        |> where([p], p.uuid in ^cleaned)
        |> repo().all()
        |> Map.new(&{&1.uuid, &1})
    end
  end

  @doc """
  Returns a changeset for the given project.

  Accepts the same `opts` as `Project.changeset/3` — notably
  `:enforce_scheduled_date_required`, which the project form passes as
  `false` on `phx-change` events so the just-revealed date input doesn't
  light up red before the user has had a chance to fill it.
  """
  @spec change_project(Project.t(), map(), keyword()) :: Ecto.Changeset.t()
  def change_project(%Project{} = p, attrs \\ %{}, opts \\ []),
    do: Project.changeset(p, attrs, opts)

  @doc """
  Inserts a project and broadcasts `:project_created`.

  Pass `broadcast: false` to skip the broadcast — used by callers that create
  the project inside a larger transaction (template clone) and emit a single
  event once the transaction commits, so a rollback can't leak a
  `:project_created` for a project that never persisted.

  Two creation choices may ride in `attrs` beside the schema fields:

    * `"preset"` — a `Features` preset key (`"embedded"`, `"simple"`, …):
      its flags are written into the new row's `settings["features"]`
      (flags the caller passes there win) and the extensions it names are
      turned on or off after the insert. An unknown key is ignored.
    * `"ongoing"` — `true` makes it ongoing work (`settings["completion"]
      = "manual"`); with `"start_mode" => "immediate"` (the default) such
      a project is started at once, so a host gets a started, ongoing
      project from one call.
  """
  @spec create_project(map(), keyword()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def create_project(attrs, opts \\ []) do
    {attrs, preset} = take_creation_choices(attrs)

    with {:ok, project} <- do_create_project(attrs, opts) do
      if preset && not repo().in_transaction?() do
        PhoenixKitProjects.Features.apply_preset_extensions(project, preset,
          actor_uuid: Keyword.get(opts, :actor_uuid)
        )
      end

      start_ongoing({:ok, project})
    end
  end

  # The creation choices that are not schema fields (`create_project/2`):
  # a preset's flags and "ongoing" folded into `settings`, the preset
  # returned so its extensions can be set once the row exists.
  defp take_creation_choices(attrs) when is_map(attrs) do
    {preset_key, attrs} = Map.pop(attrs, "preset")
    {ongoing, attrs} = Map.pop(attrs, "ongoing")
    preset = if is_binary(preset_key), do: PhoenixKitProjects.Features.get_preset(preset_key)
    ongoing? = ongoing in [true, "true"]

    if preset || ongoing? do
      settings =
        (Map.get(attrs, "settings") || %{})
        |> then(fn s ->
          if preset,
            do: Map.put(s, "features", Map.merge(preset.flags, Map.get(s, "features") || %{})),
            else: s
        end)
        |> then(fn s -> if ongoing?, do: Map.put(s, "completion", "manual"), else: s end)

      {Map.put(attrs, "settings", settings), preset}
    else
      {attrs, nil}
    end
  end

  defp do_create_project(attrs, opts) do
    # Auto-assign the next position scoped to the project's
    # `is_template` bucket so a new row lands at the bottom of either
    # the project list or the template list (whichever the row
    # belongs to). Caller-supplied positions still win; covers the
    # template-clone path and any future bulk insert.
    is_template? = template_attr?(attrs)
    attrs = put_default_position(attrs, fn -> next_project_position(is_template?) end)

    with {:ok, project} <- insert_project(attrs, is_template?) do
      # Hub membership (P2a): the creator holds the first owner seat. Only
      # real (non-template) projects get members; best-effort so a members
      # hiccup never fails the create. `:actor_uuid` is the LV-layer opt.
      if not is_template? do
        PhoenixKitProjects.Members.ensure_creator_owner(
          project.uuid,
          Keyword.get(opts, :actor_uuid)
        )
      end

      if Keyword.get(opts, :broadcast, true) do
        ProjectsPubSub.broadcast_project(:project_created, project_payload(project))
      end

      {:ok, project}
    end
  end

  @doc """
  Starts ongoing work that nobody will start by hand: a real project that
  ends only when someone ends it (`Project.ongoing?/1`), in immediate
  mode, has no setup phase and no Start button, so it is started as soon
  as it exists or becomes ongoing — which is also what freezes its
  workflow statuses (`start_project/2`). Takes and returns a result tuple
  so it can end a pipeline; anything else passes through. Inside
  somebody's transaction it does nothing: the caller runs it again after
  the commit.
  """
  @spec start_ongoing(term()) :: term()
  def start_ongoing(
        {:ok,
         %Project{
           is_template: false,
           started_at: nil,
           completed_at: nil,
           archived_at: nil,
           start_mode: "immediate"
         } = project} = result
      ) do
    if Project.ongoing?(project) and not repo().in_transaction?() do
      case start_project(project) do
        {:ok, started} -> {:ok, started}
        {:error, _} -> result
      end
    else
      result
    end
  end

  def start_ongoing(result), do: result

  # A real project with no key given gets the one its name suggests
  # (`suggest_project_key/1`); a template is left to the database's
  # placeholder (`TPL7`), so it never squats a key a project would want.
  # Two creates suggesting the same key at once: the loser's insert is
  # refused by the registry and it suggests again.
  defp insert_project(attrs, is_template?, attempts \\ 3) do
    given = Refs.normalize_key(Map.get(attrs, "key") || Map.get(attrs, :key))

    if is_template? or given do
      %Project{} |> Project.changeset(attrs) |> repo().insert()
    else
      name = Map.get(attrs, "name") || Map.get(attrs, :name)
      key_field = if Enum.any?(Map.keys(attrs), &is_atom/1), do: :key, else: "key"
      keyed = Map.put(attrs, key_field, suggest_project_key(name))

      case %Project{} |> Project.changeset(keyed) |> repo().insert() do
        {:error, %Ecto.Changeset{errors: errors}} = error ->
          # Not inside somebody's transaction (a sub-project, a clone): the
          # refused insert has aborted it, and a second try would only raise.
          if attempts > 1 and not repo().in_transaction?() and Keyword.has_key?(errors, :key) and
               Keyword.keys(errors) == [:key] do
            insert_project(attrs, is_template?, attempts - 1)
          else
            error
          end

        ok ->
          ok
      end
    end
  end

  defp template_attr?(attrs) do
    val = Map.get(attrs, "is_template") || Map.get(attrs, :is_template)
    val in [true, "true", "1", 1, "on"]
  end

  @doc """
  Next available `position` within the given `is_template` scope —
  one past the per-bucket max, falling back to `1` on an empty
  bucket. Projects (`is_template = false`) and templates (`true`)
  share the column but order independently.
  """
  @spec next_project_position(boolean()) :: integer()
  def next_project_position(is_template?) when is_boolean(is_template?) do
    case repo().one(
           from(p in Project, where: p.is_template == ^is_template?, select: max(p.position))
         ) do
      nil -> 1
      n -> n + 1
    end
  end

  @doc """
  Updates a project and broadcasts `:project_updated`.

  Pass `broadcast: false` to skip the broadcast — used by callers that run
  the update inside a larger transaction (e.g.
  `PhoenixKitProjects.Statuses.update_project_with_statuses/2`) and must
  defer the broadcast until after commit, so a later rollback can't leak a
  phantom `:project_updated` to subscribers. Such callers fire the event
  themselves via `broadcast_project_updated/1` once the transaction commits.
  """
  @spec update_project(Project.t(), map(), keyword()) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def update_project(%Project{} = p, attrs, opts \\ []) do
    with {:ok, updated} <- p |> Project.changeset(attrs) |> repo().update() do
      if Keyword.get(opts, :broadcast, true), do: broadcast_project_updated(updated)
      # Switched to ongoing work while it waited for a Start: see `start_ongoing/1`.
      {:ok, updated} |> settle_completion(p) |> start_ongoing()
    end
  end

  @doc """
  After how a project ends was changed (`before` is the project as it
  was): a project switched to "ends with its last task" whose tasks are
  all done completes on the spot, and its parent's row follows — the rule
  it now lives under is applied, not left for the next task change. Takes
  and returns a result tuple; inside a transaction it does nothing and the
  caller runs it again after the commit.
  """
  @spec settle_completion(term(), Project.t()) :: term()
  def settle_completion({:ok, %Project{} = updated} = result, %Project{} = before) do
    if Project.completion(before) != Project.completion(updated) and not repo().in_transaction?() do
      _ = recompute_project_completion(updated.uuid)
      {:ok, reopen_if_empty(get_project(updated.uuid) || updated)}
    else
      result
    end
  end

  def settle_completion(result, _before), do: result

  # Ended by hand, then switched to "ends with its last task" with no task
  # at all: there is no last task to have ended it, so it is open again
  # (the recompute only reopens a project that has an open task).
  defp reopen_if_empty(%Project{completed_at: %DateTime{}, is_template: false} = project) do
    if not Project.ongoing?(project) and list_assignments(project.uuid) == [] do
      case project |> Project.changeset(%{completed_at: nil}) |> repo().update() do
        {:ok, reopened} ->
          ProjectsPubSub.broadcast_project(:project_reopened, project_payload(reopened))
          reopened

        _ ->
          project
      end
    else
      project
    end
  end

  defp reopen_if_empty(project), do: project

  @doc """
  Ends ongoing work by hand: the one way a project that "ends only when
  someone ends it" completes. Stamps `completed_at`, broadcasts
  `:project_completed` and refreshes its parent's row. `{:error,
  :not_ongoing}` for a project that ends with its last task (that one
  completes itself), `{:error, :already_ended}` for one already ended.
  """
  @spec end_project(Project.t()) ::
          {:ok, Project.t()} | {:error, :not_ongoing | :already_ended | Ecto.Changeset.t()}
  def end_project(%Project{completed_at: %DateTime{}}), do: {:error, :already_ended}

  def end_project(%Project{is_template: false} = p) do
    if Project.ongoing?(p) do
      with {:ok, ended} <-
             p |> Project.changeset(%{completed_at: DateTime.utc_now()}) |> repo().update() do
        ProjectsPubSub.broadcast_project(:project_completed, project_payload(ended))
        propagate_rollup_to_parent(ended.uuid, 0)
        {:ok, ended}
      end
    else
      {:error, :not_ongoing}
    end
  end

  def end_project(%Project{}), do: {:error, :not_ongoing}

  @doc "Takes back `end_project/1`: the ongoing work is under way again."
  @spec resume_project(Project.t()) ::
          {:ok, Project.t()} | {:error, :not_ongoing | :not_ended | Ecto.Changeset.t()}
  def resume_project(%Project{completed_at: nil}), do: {:error, :not_ended}

  def resume_project(%Project{is_template: false} = p) do
    if Project.ongoing?(p) do
      with {:ok, resumed} <- p |> Project.changeset(%{completed_at: nil}) |> repo().update() do
        ProjectsPubSub.broadcast_project(:project_reopened, project_payload(resumed))
        propagate_rollup_to_parent(resumed.uuid, 0)
        {:ok, resumed}
      end
    else
      {:error, :not_ongoing}
    end
  end

  def resume_project(%Project{}), do: {:error, :not_ongoing}

  @doc "Broadcasts a `:project_updated` event for a project (post-commit use)."
  @spec broadcast_project_updated(Project.t()) :: :ok
  def broadcast_project_updated(%Project{} = p) do
    ProjectsPubSub.broadcast_project(:project_updated, project_payload(p))
    :ok
  end

  @doc """
  Sets the project's current workflow-status slug and broadcasts
  `:project_status_changed`. Uses the dedicated, server-owned
  `Project.current_status_changeset/2` (never the form changeset) — go
  through `PhoenixKitProjects.Statuses.set_current_status/3` rather than
  calling this directly, so the slug is validated against the project's
  status list first. `nil` clears the selection.
  """
  @spec set_current_status_slug(Project.t(), String.t() | nil) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def set_current_status_slug(%Project{} = p, slug) do
    with {:ok, updated} <-
           p |> Project.current_status_changeset(%{current_status_slug: slug}) |> repo().update() do
      ProjectsPubSub.broadcast_project(:project_status_changed, project_payload(updated))
      {:ok, updated}
    end
  end

  @doc """
  Deletes a project and broadcasts `:project_deleted`.

  Recursive over **sub-projects** (V127): any project embedded in `p`'s
  timeline (and, transitively, in theirs) is torn down too. Deleting `p`
  DB-cascades its own assignment rows (`project_uuid` is `ON DELETE CASCADE`),
  including the sub-project linking rows — but the child projects those rows
  pointed at would be left orphaned, so they're deleted explicitly here. The
  whole subtree comes down in one transaction; `:project_deleted` is broadcast
  for every project removed.

  Refuses to delete a project that is itself **embedded as a sub-project** of
  another project — its `child_project_uuid` FK is `ON DELETE RESTRICT`, so a
  raw `repo().delete` would raise `Ecto.ConstraintError` rather than return a
  tuple. Such a project is reached (and removed) through its parent's timeline,
  or `detach_subproject/1` first; deleting it standalone returns
  `{:error, :still_a_subproject}`.
  """
  @spec delete_project(Project.t()) :: {:ok, Project.t()} | {:error, :still_a_subproject | term()}
  def delete_project(%Project{} = p) do
    if subproject_link_exists?(p.uuid) do
      {:error, :still_a_subproject}
    else
      files = PhoenixKitProjects.Portal.attachment_files_for_projects(subtree_uuids(p.uuid))

      repo().transaction(fn -> delete_project_tree_in_tx(p) end)
      |> case do
        {:ok, [top | _] = deleted_projects} ->
          PhoenixKitProjects.Portal.delete_files(files)

          # Broadcast AFTER the transaction commits — a rollback must not leak
          # a `:project_deleted` for a project that still exists.
          Enum.each(deleted_projects, fn d ->
            ProjectsPubSub.broadcast_project(:project_deleted, project_payload(d))
          end)

          {:ok, top}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # True when `child_uuid` is embedded as a sub-project of some parent (i.e. a
  # linking assignment points at it). Guards `delete_project/1` against the
  # `ON DELETE RESTRICT` FK that would otherwise raise mid-transaction.
  defp subproject_link_exists?(child_uuid) do
    repo().exists?(from(a in Assignment, where: a.child_project_uuid == ^child_uuid))
  end

  # Tears `project` and its entire sub-project subtree down inside the caller's
  # transaction. Collects the child-project uuids embedded in this project
  # BEFORE deleting it (the linking rows vanish with the DB cascade), deletes
  # the project, then recurses into each former child. Returns the list of
  # deleted projects (this node first, then descendants); broadcasting is
  # deferred to the non-transactional entry points (`delete_project/1`,
  # `delete_assignment/1`) so a rollback can't leak a `:project_deleted`.
  @spec delete_project_tree_in_tx(Project.t()) :: [Project.t()]
  defp delete_project_tree_in_tx(%Project{} = project) do
    # The project row first, before the cascade touches a task row: the
    # order every status write takes (`locked_update/3`). Deleting first
    # locked the task rows (the cascade runs before the project's own
    # DELETE) while a status write held the project and waited on a task:
    # each waited on the other (codex).
    repo().one(
      from(p in Project, where: p.uuid == ^project.uuid, select: p.uuid, lock: "FOR UPDATE")
    )

    child_uuids =
      repo().all(
        from(a in Assignment,
          where: a.project_uuid == ^project.uuid and not is_nil(a.child_project_uuid),
          select: a.child_project_uuid
        )
      )

    # Whiteboard shapes live in core's annotations table keyed by the
    # board's uuid, with no FK — the cascade below cannot reach them.
    _ = PhoenixKitProjects.Whiteboards.delete_shapes_for_project(project.uuid)

    # The project's one-off tasks: the cascade takes the rows (the foreign
    # key points from the row to the task) and left each task behind, as an
    # orphan in the library's One-off lens (codex). Read before, removed
    # once no row uses them, as a deleted task row does.
    one_offs =
      from(a in Assignment,
        join: t in assoc(a, :task),
        where: a.project_uuid == ^project.uuid and t.ad_hoc == true,
        select: a.task_uuid
      )
      |> repo().all()

    deleted =
      case repo().delete(project) do
        {:ok, d} -> d
        {:error, cs} -> repo().rollback(cs)
      end

    Enum.each(Enum.uniq(one_offs), &delete_one_off_task/1)

    descendants =
      Enum.flat_map(child_uuids, fn cu ->
        case get_project(cu) do
          nil -> []
          child -> delete_project_tree_in_tx(child)
        end
      end)

    [deleted | descendants]
  end

  defp project_payload(p) do
    %{
      uuid: p.uuid,
      name: p.name,
      is_template: p.is_template,
      status_entity_uuid: p.status_entity_uuid,
      current_status_slug: p.current_status_slug,
      external_id: p.external_id
    }
  end

  @doc """
  Re-indexes the supplied project uuids into positions `1..N`.
  Used by the project list-view DnD handler.

  Scope: `is_template = false`. UUIDs that resolve to templates (or
  to no row at all) abort the whole batch with
  `{:error, :wrong_scope}`. Duplicates dedup last-write-wins.
  Two-pass write (negatives → positives) inside a transaction.

  The `@reorder_max_uuids` cap is checked against the **raw input
  list length**, before dedup — a payload over the cap signals a
  misbehaving client (real users can't drag 1000+ rows in one
  batched event), so the rejection is a guard, not a real-user
  constraint. Same shape as `reorder_tasks/2`.
  """
  @spec reorder_projects([uuid()], keyword()) ::
          :ok | {:error, :too_many_uuids | :wrong_scope}
  def reorder_projects(ordered_uuids, opts \\ []),
    do: reorder_projects_in_scope(false, "project", ordered_uuids, opts)

  @doc """
  Same as `reorder_projects/2` but scoped to `is_template = true`.
  Audit rows use `template.reordered` so the activity feed
  distinguishes the two.
  """
  @spec reorder_templates([uuid()], keyword()) ::
          :ok | {:error, :too_many_uuids | :wrong_scope}
  def reorder_templates(ordered_uuids, opts \\ []),
    do: reorder_projects_in_scope(true, "template", ordered_uuids, opts)

  defp reorder_projects_in_scope(_is_template, kind, ordered_uuids, opts)
       when is_list(ordered_uuids) and length(ordered_uuids) > @reorder_max_uuids do
    log_reorder_rejected(kind, :too_many_uuids, length(ordered_uuids), opts)
    {:error, :too_many_uuids}
  end

  defp reorder_projects_in_scope(is_template?, kind, ordered_uuids, opts)
       when is_boolean(is_template?) and is_list(ordered_uuids) do
    unique_uuids = dedupe_uuids(ordered_uuids)

    case project_scope_check(is_template?, unique_uuids) do
      :empty ->
        :ok

      :ok ->
        case write_project_positions(unique_uuids) do
          {:ok, count} ->
            log_reorder_success(kind, List.first(unique_uuids), count, opts)
            :ok

          {:error, reason} ->
            log_reorder_db_error(kind, unique_uuids, opts)
            {:error, reason}
        end

      {:error, :wrong_scope} = err ->
        log_reorder_rejected(kind, :wrong_scope, length(unique_uuids), opts)
        err
    end
  end

  defp project_scope_check(_is_template?, []), do: :empty

  defp project_scope_check(is_template?, unique_uuids) do
    rows =
      from(p in Project, where: p.uuid in ^unique_uuids, select: p.is_template)
      |> repo().all()

    cond do
      rows == [] -> :empty
      Enum.all?(rows, &(&1 == is_template?)) -> :ok
      true -> {:error, :wrong_scope}
    end
  end

  defp write_project_positions(unique_uuids) do
    # Delegates to the shared two-phase index-rewrite primitive. The
    # outer reorder_projects_in_scope/4 already runs the raw-length
    # cap + scope check, so we pass our own cap through so Reorder's
    # default (500) doesn't reject payloads our outer guard accepts.
    Reorder.reorder(Project, unique_uuids, :position,
      repo: repo(),
      max_uuids: @reorder_max_uuids
    )
  end

  @doc """
  Count of projects matching the given filter opts. Defaults match
  `list_projects/1` (excludes templates, excludes archived) so the
  count is paired with the list — sized "Showing X of Y" copy stays
  honest about both numbers.

  Pass `include_templates: true` to count both kinds, or
  `archived: :all` to drop the archived filter.
  """
  @spec count_projects(keyword()) :: non_neg_integer()
  def count_projects(opts \\ []) do
    archived = Keyword.get(opts, :archived, false)
    include_templates = Keyword.get(opts, :include_templates, false)
    status_slug = Keyword.get(opts, :current_status_slug, :all)

    Project
    |> maybe_exclude_templates(include_templates)
    |> maybe_exclude_subprojects(Keyword.get(opts, :include_subprojects, false))
    |> maybe_filter_archived(archived)
    |> maybe_filter_status(status_slug)
    |> maybe_search_name_description(Keyword.get(opts, :search))
    |> maybe_scope_to_viewer(Keyword.get(opts, :viewer))
    |> repo().aggregate(:count, :uuid)
  end

  @doc """
  Sets (a file uuid) or clears (`nil`) a project's cover picture,
  `settings["cover_file_uuid"]` — that one key, atomically, like
  `set_visibility/3`: the form holds the settings it read at mount, and
  writing the whole map back would undo a feature, access or completion
  change made since.
  """
  @spec set_cover(Project.t(), String.t() | nil) :: {:ok, Project.t()} | {:error, :not_found}
  def set_cover(%Project{uuid: uuid} = project, file_uuid) do
    base = from(p in Project, where: p.uuid == ^uuid, select: p.settings)

    query =
      if is_binary(file_uuid) do
        update(base,
          set: [
            settings:
              fragment(
                "jsonb_set(COALESCE(settings, '{}'::jsonb), '{cover_file_uuid}', to_jsonb(?::text))",
                ^file_uuid
              ),
            updated_at: fragment("NOW()")
          ]
        )
      else
        update(base,
          set: [
            settings: fragment("COALESCE(settings, '{}'::jsonb) - 'cover_file_uuid'"),
            updated_at: fragment("NOW()")
          ]
        )
      end

    case repo().update_all(query, []) do
      {1, [settings]} ->
        updated = %{project | settings: settings}
        broadcast_project_updated(updated)
        {:ok, updated}

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Sets a project's visibility (`"private"` | `"everyone"`).

  Written with the same atomic jsonb_set as the feature flags and authz
  floors — `settings` is a shared column, so a read-merge-write of the
  whole map silently clobbers concurrent writes to its siblings.
  """
  @spec set_visibility(Project.t(), String.t(), keyword()) ::
          {:ok, Project.t()} | {:error, term()}
  def set_visibility(%Project{} = project, visibility, opts \\ []) do
    if visibility in PhoenixKitProjects.Authz.visibilities() do
      query =
        from(p in Project,
          where: p.uuid == ^project.uuid,
          update: [
            set: [
              settings:
                fragment(
                  # to_jsonb(?::text), not ?::jsonb — a bare string like
                  # `everyone` is not valid JSON, so the direct cast errors.
                  "jsonb_set(COALESCE(settings, '{}'::jsonb), '{visibility}', to_jsonb(?::text))",
                  ^visibility
                ),
              updated_at: fragment("NOW()")
            ]
          ],
          select: p
        )

      {1, [updated]} = repo().update_all(query, [])

      PhoenixKitProjects.Activity.log("projects.visibility_changed",
        actor_uuid: Keyword.get(opts, :actor_uuid),
        resource_type: "project",
        resource_uuid: project.uuid,
        metadata: %{"visibility" => visibility}
      )

      {:ok, updated}
    else
      {:error, :invalid_visibility}
    end
  rescue
    e in [MatchError, Postgrex.Error] ->
      Logger.warning("[Projects] set_visibility failed: #{Exception.message(e)}")
      {:error, :not_found}
  end

  @doc """
  `count_projects/1` narrowed to a scope, so a scoped list and its counter
  agree. A header that counts rows the viewer cannot open is both a lie and
  a leak — it discloses how many projects exist.
  """
  @spec count_projects_for(term(), keyword()) :: non_neg_integer()
  def count_projects_for(scope, opts \\ []) do
    if PhoenixKitProjects.Authz.admin_all?(scope) do
      count_projects(opts)
    else
      case PhoenixKitProjects.Authz.subject_user_uuid_of(scope) do
        nil -> 0
        user_uuid -> count_projects(Keyword.put(opts, :viewer, user_uuid))
      end
    end
  end

  @doc """
  Lists projects that are templates.

  Options (same semantics as `list_projects/1`):
    * `:sort_by` — `:position` (default, the manual order), `:name`,
      `:inserted_at`, `:updated_at`.
    * `:sort_dir` — `:asc` (default) or `:desc`. Ignored for `:position`.
    * `:limit` — cap the result set (load-more pagination).
    * `:search` — case-insensitive substring match on name/description,
      including translated values (see `maybe_search_name_description/2`).

  The default `:position` sort keeps date-added (not name) as the
  secondary key so renaming a template doesn't shuffle it in the list.
  After a manual drag, templates with explicit positions land at the
  top in the user's order; un-touched templates fall to the bottom by
  date-added. `uuid` tiebreaks within the same `inserted_at` second.
  """
  @spec list_templates(keyword()) :: [Project.t()]
  def list_templates(opts \\ []) do
    sort_by = Keyword.get(opts, :sort_by, :position)
    sort_dir = Keyword.get(opts, :sort_dir, :asc)
    limit_n = Keyword.get(opts, :limit)
    search = Keyword.get(opts, :search)

    Project
    |> where([p], p.is_template == true)
    |> exclude_subprojects()
    |> maybe_search_name_description(search)
    |> project_order_by(sort_by, sort_dir)
    |> maybe_limit(limit_n)
    |> repo().all()
  end

  @doc """
  Total number of template projects. Accepts the same `:search` opt as
  `list_templates/1` so load-more totals stay coherent with the list.
  """
  @spec count_templates(keyword()) :: non_neg_integer()
  def count_templates(opts \\ []) do
    Project
    |> where([p], p.is_template == true)
    |> exclude_subprojects()
    |> maybe_search_name_description(Keyword.get(opts, :search))
    |> repo().aggregate(:count, :uuid)
  end

  @doc """
  Batched per-project assignment (task) counts — one group-by query.
  Projects with no assignments are absent from the map.
  """
  @spec assignment_counts_for_projects([uuid()]) :: %{uuid() => non_neg_integer()}
  def assignment_counts_for_projects([]), do: %{}

  def assignment_counts_for_projects(project_uuids) when is_list(project_uuids) do
    from(a in Assignment,
      where: a.project_uuid in ^project_uuids,
      group_by: a.project_uuid,
      select: {a.project_uuid, count(a.uuid)}
    )
    |> accepted_only()
    |> leaves_only()
    |> repo().all()
    |> Map.new()
  end

  @doc """
  Creator display names for templates — see `creation_actors/2`.
  """
  @spec template_creators([uuid()]) :: %{uuid() => String.t()}
  def template_creators(template_uuids),
    do: creation_actors(template_uuids, ["projects.template_created"])

  @doc """
  Creator display names for arbitrary resources, resolved from the
  activity log's creation entries for the given `actions` (earliest
  entry per resource wins; full name, email fallback). Best-effort by
  design: rows created outside the admin forms, or whose creation entry
  has been pruned past the activity retention window, are simply absent
  from the map — the column renders a dash for them. One entries query
  + one users query.
  """
  @spec creation_actors([uuid()], [String.t()]) :: %{uuid() => String.t()}
  def creation_actors([], _actions), do: %{}

  def creation_actors(resource_uuids, actions)
      when is_list(resource_uuids) and is_list(actions) do
    earliest_actor_by_resource =
      from(e in ActivityEntry,
        where: e.action in ^actions and e.resource_uuid in ^resource_uuids,
        where: not is_nil(e.actor_uuid),
        select: {e.resource_uuid, e.actor_uuid, e.inserted_at}
      )
      |> repo().all()
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {resource_uuid, entries} ->
        {_r, actor_uuid, _at} = Enum.min_by(entries, &elem(&1, 2), DateTime)
        {resource_uuid, actor_uuid}
      end)

    # Named as everywhere else a person is: full name, else staff name,
    # else email (`People.user_display_names/1`).
    names_by_user =
      earliest_actor_by_resource
      |> Map.values()
      |> PhoenixKitProjects.People.user_display_names()

    for {resource_uuid, actor_uuid} <- earliest_actor_by_resource,
        name = Map.get(names_by_user, actor_uuid),
        is_binary(name),
        into: %{} do
      {resource_uuid, name}
    end
  end

  @doc """
  The projects whose assignments use `task_uuid`, in one read — for a
  one-off task, the project that minted it. A writer that acts on a one-off
  through the library page asks each of these whether the viewer may.
  """
  @spec projects_using_task(binary()) :: [Project.t()]
  def projects_using_task(task_uuid) when is_binary(task_uuid) do
    repo().all(
      from(p in Project,
        join: a in Assignment,
        on: a.project_uuid == p.uuid,
        where: a.task_uuid == ^task_uuid,
        distinct: true
      )
    )
  end

  @doc """
  Batched usage stats for library tasks — how many assignments
  reference each task and when the most recent one was created.
  Tasks never used are absent from the map.
  """
  @spec task_usage([uuid()]) :: %{uuid() => %{count: non_neg_integer(), last_used: DateTime.t()}}
  def task_usage([]), do: %{}

  def task_usage(task_uuids) when is_list(task_uuids) do
    from(a in Assignment,
      where: a.task_uuid in ^task_uuids,
      group_by: a.task_uuid,
      select: {a.task_uuid, count(a.uuid), max(a.inserted_at)}
    )
    |> accepted_only()
    |> repo().all()
    |> Map.new(fn {task_uuid, count, last_used} ->
      {task_uuid, %{count: count, last_used: last_used}}
    end)
  end

  @doc """
  Batched usage stats for templates — how many projects were cloned
  from each and when the most recent clone happened. Counts rows in
  the projects table via the `created_from_template_uuid` back-link
  each clone carries in `settings` (durable, unlike the activity log),
  so deleting a cloned project does remove it from the count, and
  clones made before the back-link existed are invisible. Templates
  never used are absent from the map.
  """
  @spec template_usage([uuid()]) :: %{
          uuid() => %{count: non_neg_integer(), last_used: DateTime.t()}
        }
  def template_usage([]), do: %{}

  def template_usage(template_uuids) when is_list(template_uuids) do
    from(p in Project,
      where: p.is_template == false,
      where: fragment("? ->> 'created_from_template_uuid'", p.settings) in ^template_uuids,
      group_by: fragment("? ->> 'created_from_template_uuid'", p.settings),
      select:
        {fragment("? ->> 'created_from_template_uuid'", p.settings), count(p.uuid),
         max(p.inserted_at)}
    )
    |> repo().all()
    |> Map.new(fn {template_uuid, count, last_used} ->
      {template_uuid, %{count: count, last_used: last_used}}
    end)
  end

  # Case-insensitive substring filter over a project's primary
  # name/description AND every language's translated name/description
  # (a template renamed in the viewer's content language must stay
  # findable). ilike wildcards in the user's input are escaped so `%`
  # and `_` match literally. The jsonb_each subquery walks only the
  # name/description VALUES per language — never JSON keys, so
  # searching "name" doesn't match every row.
  defp maybe_search_name_description(query, search) when is_binary(search) do
    case String.trim(search) do
      "" ->
        query

      q ->
        pattern = "%" <> escape_like(q) <> "%"

        where(
          query,
          [p],
          ilike(p.name, ^pattern) or ilike(p.description, ^pattern) or ilike(p.key, ^pattern) or
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_each(?) AS t WHERE t.value->>'name' ILIKE ? OR t.value->>'description' ILIKE ?)",
              p.translations,
              ^pattern,
              ^pattern
            )
        )
    end
  end

  defp maybe_search_name_description(query, _), do: query

  @doc "Running projects (started, not archived, not yet completed)."
  @spec list_active_projects(keyword()) :: [Project.t()]
  def list_active_projects(opts \\ []) do
    Project
    |> where(
      [p],
      p.is_template == false and is_nil(p.archived_at) and
        (not is_nil(p.started_at) or lifecycle_off(p.settings) or ongoing_open(p)) and
        is_nil(p.completed_at)
    )
    |> exclude_subprojects()
    |> maybe_scope_to_viewer(Keyword.get(opts, :viewer))
    # Ongoing work made before it started itself has no start: it sorts
    # by the day it was made, not ahead of everything (NULLS FIRST).
    |> order_by([p], desc: coalesce(p.started_at, p.inserted_at))
    |> repo().all()
  end

  @doc "Completed projects (all tasks done), most recently completed first."
  @spec list_recently_completed_projects(pos_integer(), keyword()) :: [Project.t()]
  def list_recently_completed_projects(limit \\ 5, opts \\ []) do
    Project
    |> where(
      [p],
      p.is_template == false and is_nil(p.archived_at) and not is_nil(p.completed_at)
    )
    |> exclude_subprojects()
    |> maybe_scope_to_viewer(Keyword.get(opts, :viewer))
    |> order_by([p], desc: p.completed_at)
    |> limit(^limit)
    |> repo().all()
  end

  @doc "Scheduled projects waiting to start."
  @spec list_upcoming_projects(keyword()) :: [Project.t()]
  def list_upcoming_projects(opts \\ []) do
    Project
    |> where(
      [p],
      # With no lifecycle there is no start to wait for: such a project
      # is among the active (`list_active_projects/1`), not here as well.
      p.is_template == false and is_nil(p.archived_at) and is_nil(p.started_at) and
        p.start_mode == "scheduled" and not is_nil(p.scheduled_start_date) and
        not lifecycle_off(p.settings)
    )
    |> exclude_subprojects()
    |> maybe_scope_to_viewer(Keyword.get(opts, :viewer))
    |> order_by([p], asc: p.scheduled_start_date)
    |> repo().all()
  end

  @doc "Projects not yet started, in setup (immediate mode, not scheduled)."
  @spec list_setup_projects(keyword()) :: [Project.t()]
  def list_setup_projects(opts \\ []) do
    Project
    |> where(
      [p],
      p.is_template == false and is_nil(p.archived_at) and is_nil(p.started_at) and
        p.start_mode == "immediate" and not lifecycle_off(p.settings) and not ongoing_open(p)
    )
    |> exclude_subprojects()
    |> maybe_scope_to_viewer(Keyword.get(opts, :viewer))
    |> order_by([p], desc: p.inserted_at)
    |> repo().all()
  end

  @doc """
  Counts of assignments by status across active non-template projects.
  Returns a map like %{"waiting" => 3, "todo" => 5, "in_progress" => 2, "done" => 10}.

  Filters on `is_nil(p.archived_at)` to match the dashboard's intent —
  assignments inside archived projects shouldn't inflate the workload
  stats shown alongside `list_active_projects/0`.
  """
  @spec assignment_status_counts(keyword()) :: %{optional(String.t()) => non_neg_integer()}
  def assignment_status_counts(opts \\ []) do
    # `is_nil(a.child_project_uuid)` drops sub-project linking rows (V127):
    # they're rollup placeholders, not real work — the sub-project's own tasks
    # are counted in their own right. Counting the placeholder too would
    # double-count the sub-project in the workload tile.
    from(a in Assignment,
      join: p in Project,
      on: p.uuid == a.project_uuid,
      where: p.is_template == false and is_nil(p.archived_at) and is_nil(a.child_project_uuid),
      group_by: a.status,
      select: {a.status, count(a.uuid)}
    )
    # `:viewer` — the same scope as `list_projects/1`'s: a member's tiles
    # count the projects they can open, never the whole site's work.
    |> scope_assignments_to_viewer(Keyword.get(opts, :viewer))
    |> accepted_only()
    |> leaves_only()
    |> repo().all()
    |> Map.new()
  end

  @doc """
  Assignments currently assigned to the given user's staff record.
  Returns non-done assignments across all active projects, with project preloaded.

  The `rescue [Postgrex.Error, DBConnection.ConnectionError, Ecto.QueryError]`
  block at the bottom is **intentional**: a hard dep on
  `phoenix_kit_staff` means a Staff outage (missing tables in early
  install, sandbox-shutdown in tests, transient connection drop) would
  otherwise take the Projects dashboard down. The rescue degrades
  gracefully to "no assignments for this user" — the dashboard keeps
  rendering for everyone else's data. Don't "clean it up" by
  narrowing or removing.
  """
  @spec list_assignments_for_user(uuid()) :: [Assignment.t()]
  def list_assignments_for_user(user_uuid) do
    case PhoenixKitProjects.People.get_person_by_user_uuid(user_uuid, preload: []) do
      nil ->
        []

      person ->
        from(a in Assignment,
          join: p in Project,
          on: p.uuid == a.project_uuid,
          # The person among the task's assignees (V29: several).
          where: ^AssigneeSet.subject_exists("person", person.uuid),
          where:
            a.status != "done" and a.review_status == "accepted" and
              p.is_template == false and is_nil(p.archived_at),
          order_by: [asc: a.status, asc: a.inserted_at],
          # `parent: :task` — a subtask reads as "parent / title" on a plate.
          preload: [:task, :project, parent: :task]
        )
        |> repo().all()
    end
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError, Ecto.QueryError] ->
      Logger.warning(
        "[Projects] staff lookup failed for user #{user_uuid}: #{Exception.message(e)}"
      )

      []
  end

  @doc """
  Summary of an active project for the overview dashboard.
  Returns a map with progress stats.
  """
  @spec project_summary(Project.t()) :: map() | nil
  def project_summary(%Project{} = project) do
    project |> List.wrap() |> project_summaries() |> List.first()
  end

  @doc """
  Batched summaries for many projects — loads all their assignments in
  one query, then groups in memory. Preserves the input project order.
  """
  @spec project_summaries([Project.t()]) :: [map()]
  def project_summaries([]), do: []

  def project_summaries(projects) do
    uuids = Enum.map(projects, & &1.uuid)
    projects_by_uuid = Map.new(projects, &{&1.uuid, &1})

    counts_by_project =
      from(a in Assignment,
        where: a.project_uuid in ^uuids,
        group_by: [a.project_uuid, a.status],
        select: {a.project_uuid, a.status, count(a.uuid)}
      )
      |> accepted_only()
      |> leaves_only()
      |> repo().all()
      |> Enum.reduce(%{}, fn {project_uuid, status, n}, acc ->
        Map.update(acc, project_uuid, %{status => n}, fn inner ->
          Map.put(inner, status, n)
        end)
      end)

    # Per-project sum of `progress_pct` across all assignments. The
    # rollup is the average of all assignments' progress percentages
    # — a half-finished task contributes 50%, not 0%. Sum is fetched
    # batched in a single query alongside the status-count query
    # above so summaries stay O(1) per project.
    progress_sum_by_project =
      from(a in Assignment,
        where: a.project_uuid in ^uuids,
        group_by: a.project_uuid,
        select: {a.project_uuid, sum(a.progress_pct)}
      )
      |> accepted_only()
      |> leaves_only()
      |> repo().all()
      |> Map.new()

    work_by_project = batched_planned_work(projects_by_uuid, uuids)

    # Per-project sub-project linking rows (V127), split into "has content" vs
    # "empty" (the child project has no assignments of its own yet). An EMPTY
    # sub-project is **neutral** in the progress average — it shouldn't drag a
    # parent's % down before it has any tasks. We keep the full count for the
    # badge, but subtract the empty ones from the progress denominator.
    {subproject_counts_by_project, empty_subproject_counts_by_project} =
      subproject_count_maps(uuids)

    Enum.map(projects, fn p ->
      c = Map.get(counts_by_project, p.uuid, %{})
      done = Map.get(c, "done", 0)
      in_progress = Map.get(c, "in_progress", 0)
      todo = Map.get(c, "todo", 0)
      waiting = Map.get(c, "waiting", 0)
      total = done + in_progress + todo + waiting

      progress_sum = progress_sum_by_project |> Map.get(p.uuid, 0) |> Kernel.||(0)

      %{hours: total_hours, days: total_days} =
        Map.get(work_by_project, p.uuid, %{hours: 0.0, days: 0.0})

      # `Project.planned_end_for/2` skips weekend days for weekday-only
      # projects so the dashboard's `late` flag aligns with the project
      # page's planned-end date.
      planned_end = Project.planned_end_for(p, total_hours)

      # Empty sub-project linking rows contribute 0 progress and 1 to `total`;
      # drop them from the denominator so they don't pull the average down.
      empty_subs = Map.get(empty_subproject_counts_by_project, p.uuid, 0)
      progress_total = max(total - empty_subs, 0)

      %{
        project: p,
        total: total,
        done: done,
        in_progress: in_progress,
        progress_pct: if(progress_total > 0, do: round(progress_sum / progress_total), else: 0),
        total_hours: total_hours,
        # The same work in days, each row by its own measure (`WorkAmount`). A
        # sub-project's row is one row: all its hours turn into days by that
        # project's measure, those of steps with another one in it too.
        total_days: total_days,
        planned_end: planned_end,
        subproject_count: Map.get(subproject_counts_by_project, p.uuid, 0)
      }
    end)
  end

  # Returns `{counts_by_parent, empty_counts_by_parent}` for sub-project linking
  # rows in `parent_uuids`. "Empty" = the embedded child project has no
  # assignments of its own (no tasks, no nested sub-projects).
  defp subproject_count_maps(parent_uuids) do
    links =
      from(a in Assignment,
        where: a.project_uuid in ^parent_uuids and not is_nil(a.child_project_uuid),
        select: {a.project_uuid, a.child_project_uuid}
      )
      |> repo().all()

    counts = links |> Enum.frequencies_by(&elem(&1, 0))

    child_uuids = links |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    non_empty_children = non_empty_child_lookup(child_uuids)

    empty_counts =
      links
      |> Enum.reject(fn {_parent, child} -> Map.has_key?(non_empty_children, child) end)
      |> Enum.frequencies_by(&elem(&1, 0))

    {counts, empty_counts}
  end

  # `%{child_uuid => true}` for children that have any assignments. A plain map
  # (not a MapSet) keeps membership O(1) and dialyzer-transparent.
  defp non_empty_child_lookup([]), do: %{}

  defp non_empty_child_lookup(child_uuids) do
    from(a in Assignment,
      where: a.project_uuid in ^child_uuids,
      distinct: true,
      select: a.project_uuid
    )
    |> repo().all()
    |> Map.new(&{&1, true})
  end

  # Depth cap for the forest: the loader reads this many levels and the
  # builders stop constructing children at it — the linking guards keep
  # the sub-project graph acyclic, but a walk over persisted data must
  # not depend on it. `ScheduleLayout` applies the same bound.
  @max_subproject_depth 32

  @doc "How many levels of sub-projects the forest read and the tree builders descend."
  @spec max_subproject_depth() :: pos_integer()
  def max_subproject_depth, do: @max_subproject_depth

  @doc """
  Recursive **tree summary** for a project: its own task breakdown plus a nested
  summary for each embedded sub-project, all the way down (V127). Powers the
  hierarchical dashboard card.

  Each node has the shape:

      %{
        project: %Project{},
        task_total: integer,            # direct tasks (assignments with a task)
        task_done / task_in_progress / task_todo / task_waiting: integer,
        subproject_count: integer,      # direct sub-projects
        total: integer,                 # task_total + subproject_count
        progress_pct: integer,          # tasks (done=100) + non-empty children
        total_hours: float,
        planned_end: DateTime.t() | nil,
        children: [node, ...]           # one per sub-project, same shape
      }

  `total` + `progress_pct` + `planned_end` are kept so the existing dashboard
  tier/sort helpers read a node like the flat `project_summaries` map. The
  progress average counts each real task (done = 100, else its slider) and each
  **non-empty** child's rolled progress — empty sub-projects are neutral.

  One project: `project_tree_summaries/1` on a list of one. For several —
  a dashboard's running projects on a refresh tick — use the plural: it
  reads the whole forest's assignments in one query per depth level
  instead of one per node (the boss's #40 review: the widgets re-ran the
  Overview's N+1 on every tick, per viewer).
  """
  @spec project_tree_summary(Project.t()) :: map()
  def project_tree_summary(%Project{} = project) do
    [node] = project_tree_summaries([project])
    node
  end

  @doc """
  `project_tree_summary/1` for a list of projects, batched: the assignments
  of every project in the forest (the roots, their sub-projects, theirs, …)
  are read with `assignments_by_project/1` — one grouped query per depth
  level, bounded by `@max_subproject_depth` — and each node is built from
  that map. Same node shape, same order as the input; a project that has
  no assignments gets an empty node.
  """
  @spec project_tree_summaries([Project.t()]) :: [map()]
  def project_tree_summaries(projects) when is_list(projects) do
    by_project = assignments_by_project(Enum.map(projects, & &1.uuid))
    Enum.map(projects, &build_tree_node(&1, by_project, 0, %{}))
  end

  # `depth` and `path` bound the recursion the same way the loader bounds
  # its reads: a child at the depth cap is not built (its assignments were
  # never loaded, so it would read as falsely empty — codex, 2026-09-05),
  # and a project already on the path down to here is a cycle in bad
  # data, not a child — skipped, never recursed into. (`path` is a plain
  # map: dialyzer's opaqueness false positive on a literal MapSet.)
  defp build_tree_node(%Project{} = project, by_project, depth, path) do
    # Leaves only: a task with subtasks is counted through them.
    assignments = by_project |> Map.get(project.uuid, []) |> PhoenixKitProjects.Outline.leaves()
    {task_rows, link_rows} = Enum.split_with(assignments, &is_nil(&1.child_project_uuid))
    path = Map.put(path, project.uuid, true)

    children =
      if depth + 1 < @max_subproject_depth do
        link_rows
        |> Enum.filter(&(&1.child_project && not Map.has_key?(path, &1.child_project_uuid)))
        |> Enum.map(&build_tree_node(&1.child_project, by_project, depth + 1, path))
      else
        []
      end

    total_hours = node_hours(project, assignments)

    %{
      project: project,
      task_total: length(task_rows),
      task_done: Enum.count(task_rows, &(&1.status == "done")),
      task_in_progress: Enum.count(task_rows, &(&1.status == "in_progress")),
      task_todo: Enum.count(task_rows, &(&1.status == "todo")),
      task_waiting: Enum.count(task_rows, &(&1.status == "waiting")),
      subproject_count: length(link_rows),
      total: length(task_rows) + length(link_rows),
      progress_pct: node_progress(task_rows, children),
      total_hours: total_hours,
      planned_end: Project.planned_end_for(project, total_hours),
      children: children
    }
  end

  # Count-weighted progress: each real task contributes 100 when done else its
  # slider; each non-empty child contributes its own rolled progress. Empty
  # children are excluded so they don't drag the average down.
  defp node_progress(task_rows, children) do
    task_contribs =
      Enum.map(task_rows, fn a -> if a.status == "done", do: 100, else: a.progress_pct end)

    child_contribs = children |> Enum.reject(&empty_tree_node?/1) |> Enum.map(& &1.progress_pct)
    contribs = task_contribs ++ child_contribs

    case contribs do
      [] -> 0
      _ -> round(Enum.sum(contribs) / length(contribs))
    end
  end

  defp empty_tree_node?(%{task_total: 0, subproject_count: 0}), do: true
  defp empty_tree_node?(_), do: false

  # Sum of estimated hours across a project's assignments. Real tasks fall back
  # to their template's duration; sub-project linking rows carry the child's
  # rolled hours in their denormalized `estimated_duration` (minutes).
  defp node_hours(project, assignments) do
    Enum.reduce(assignments, 0.0, fn a, acc ->
      cw = if is_nil(a.counts_weekends), do: project.counts_weekends, else: a.counts_weekends

      {dur, unit} =
        cond do
          a.estimated_duration && a.estimated_duration_unit ->
            {a.estimated_duration, a.estimated_duration_unit}

          a.task ->
            {a.task.estimated_duration, a.task.estimated_duration_unit}

          true ->
            {nil, nil}
        end

      acc + Task.to_hours(dur, unit, cw)
    end)
  end

  # Batched sum of estimated work per project. Joins each assignment
  # to its task for the duration fallback (assignment.estimated_duration
  # takes precedence; otherwise task.estimated_duration). Returns
  # %{project_uuid => WorkAmount.t()}; projects without durations are absent.
  defp batched_planned_work(_projects_by_uuid, []), do: %{}

  defp batched_planned_work(projects_by_uuid, uuids) do
    # LEFT join (not inner) so sub-project linking rows — which have no task
    # template (V127) — aren't dropped. Their hours come from the denormalized
    # `estimated_duration` (the child project's rolled-up total, stored in
    # minutes), so the `a_dur && a_unit` branch below uses the assignment value
    # and never dereferences the nil task. Such hours are in the child
    # project's measure, so it is the child's that turns them into days.
    from(a in Assignment,
      left_join: t in assoc(a, :task),
      left_join: cp in assoc(a, :child_project),
      where: a.project_uuid in ^uuids,
      select: {
        a.project_uuid,
        a.estimated_duration,
        a.estimated_duration_unit,
        a.counts_weekends,
        t.estimated_duration,
        t.estimated_duration_unit,
        cp.counts_weekends
      }
    )
    |> accepted_only()
    |> leaves_only()
    |> repo().all()
    |> Enum.reduce(%{}, fn {puuid, a_dur, a_unit, a_cw, t_dur, t_unit, child_cw}, acc ->
      project = Map.get(projects_by_uuid, puuid)
      cw? = if is_nil(a_cw), do: project && project.counts_weekends, else: a_cw

      {dur, unit} =
        if a_dur && a_unit, do: {a_dur, a_unit}, else: {t_dur, t_unit}

      measure = if is_nil(child_cw), do: cw? == true, else: child_cw
      work = dur |> Task.to_hours(unit, cw?) |> WorkAmount.of(measure)
      Map.update(acc, puuid, work, &WorkAmount.add(&1, work))
    end)
  end

  @doc """
  Creates a new project by cloning a template. Copies all assignments
  (with their task links, descriptions, durations, assignees, weekends
  settings) and re-creates dependencies between the cloned assignments.
  """
  @spec create_project_from_template(uuid(), map()) ::
          {:ok, Project.t()}
          | {:error, :template_not_found | Ecto.Changeset.t() | term()}
  def create_project_from_template(template_uuid, project_attrs, opts \\ []) do
    # is_template guard (creation-panel find): a crafted uuid must not
    # clone an arbitrary project — with settings/extensions now carried,
    # the copied payload got wider.
    case get_project(template_uuid) do
      %Project{is_template: true} = template ->
        # The creation choices (`create_project/2`) are the caller's: a
        # preset's flags and "ongoing" overlay the template's settings.
        {project_attrs, preset} = take_creation_choices(stringify_top_keys(project_attrs))
        clone_template(template, project_attrs, Keyword.put(opts, :preset, preset))

      _ ->
        {:error, :template_not_found}
    end
  end

  defp stringify_top_keys(attrs) when is_map(attrs),
    do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  defp clone_template(template, project_attrs, opts) do
    # Capability carry (the creation-page brainstorm's union rule): the
    # TEMPLATE's own settings — feature flags, authz overrides, status
    # translation mode — are the base layer; caller-provided settings
    # overlay them (explicit choices win, flag by flag); the back-link key
    # is forced. It makes the clone countable by `template_usage/1` long
    # after the activity log's retention window has pruned the event.
    caller_settings = Map.get(project_attrs, "settings") || %{}

    features =
      Map.merge(
        Map.get(template.settings, "features") || %{},
        Map.get(caller_settings, "features") || %{}
      )

    settings =
      template.settings
      |> Map.merge(caller_settings)
      |> then(fn s -> if features == %{}, do: s, else: Map.put(s, "features", features) end)
      |> Map.put("created_from_template_uuid", template.uuid)

    # The form's explicit status-set choice wins; blank/absent inherits
    # the template's catalog (nil = shared). The clone reads it live
    # until it starts, then cements.
    status_entity_uuid =
      case Map.get(project_attrs, "status_entity_uuid") do
        uuid when is_binary(uuid) and uuid != "" -> uuid
        _ -> template.status_entity_uuid
      end

    attrs =
      Map.merge(project_attrs, %{
        "is_template" => "false",
        "counts_weekends" => to_string(template.counts_weekends),
        "settings" => settings,
        "status_entity_uuid" => status_entity_uuid
      })

    template_assignments = list_assignments(template.uuid)
    template_deps = list_all_dependencies(template.uuid)

    # `add_dependency/3`'s project lock covers the cloned edges: it is held
    # until this transaction commits.
    repo().transaction(fn ->
      project = attrs |> create_project_in_tx(opts) |> inherit_status_slug_in_tx(template)
      clone_opts = with_order_of([], project)
      uuid_map = clone_assignments_in_tx(template_assignments, project, clone_opts)
      clone_dependencies_in_tx(template_deps, template.uuid, uuid_map, clone_opts)
      project
    end)
    |> case do
      {:ok, project} ->
        # Every per-row create/dep broadcast inside the clone transaction was
        # suppressed (`broadcast: false`); emit one `:project_created` now that
        # the whole tree has committed, so a rollback leaks nothing and
        # subscribers still learn the new project exists.
        carry_template_extensions(template, project, opts)
        admit_project_assignees(project.uuid, opts)

        # After the carry, so a preset's "off" wins over the template's "on".
        if preset = Keyword.get(opts, :preset) do
          PhoenixKitProjects.Features.apply_preset_extensions(project, preset,
            actor_uuid: Keyword.get(opts, :actor_uuid)
          )
        end

        ProjectsPubSub.broadcast_project(:project_created, project_payload(project))
        start_ongoing({:ok, project})

      {:error, _reason} = err ->
        err
    end
  end

  # A clone's rows were written with `admit: false` inside its transaction;
  # their people are admitted once it has committed. A clone is rare, so
  # one pass per row with assignees.
  defp admit_project_assignees(project_uuid, opts) do
    for a <- list_assignments(project_uuid), AssigneeSet.keys(a) != [] do
      Members.admit_assignees(a, [], opts)
    end

    :ok
  end

  # Capability carry, extension half: the template's ENABLED extensions
  # (with their configs) come along onto the clone. Best-effort after
  # commit — a provider that vanished since the template was authored
  # must not fail the create (enable/4 already refuses unavailable
  # types). The creation form's own extension picks apply AFTER this and
  # win (its explicit disables simply never enable here: enable-only
  # carry can't turn something off).
  defp carry_template_extensions(template, project, opts) do
    template.uuid
    |> PhoenixKitProjects.Extensions.list_rows()
    |> Enum.filter(& &1.enabled)
    |> Enum.each(fn row ->
      PhoenixKitProjects.Extensions.enable(project.uuid, row.ext_key,
        instance_key: row.instance_key,
        config: row.config || %{},
        actor_uuid: Keyword.get(opts, :actor_uuid)
      )
    end)

    :ok
  rescue
    _ -> :ok
  end

  # Carry the template's selected status (a slug) onto the cloned project.
  # Uses the server-owned changeset directly (no broadcast — the project
  # was just created in this transaction and has no subscribers yet).
  defp inherit_status_slug_in_tx(project, %{current_status_slug: slug})
       when is_binary(slug) and slug != "" do
    case project
         |> Project.current_status_changeset(%{current_status_slug: slug})
         |> repo().update() do
      {:ok, updated} -> updated
      {:error, cs} -> repo().rollback(cs)
    end
  end

  defp inherit_status_slug_in_tx(project, _template), do: project

  defp create_project_in_tx(attrs, opts) do
    # `broadcast: false`: the project is created inside the clone transaction;
    # `clone_template/3` emits a single `:project_created` after commit.
    # `actor_uuid` rides through so the creator gets the owner seat (P2a).
    case create_project(attrs, broadcast: false, actor_uuid: Keyword.get(opts, :actor_uuid)) do
      {:ok, project} -> project
      {:error, cs} -> repo().rollback(cs)
    end
  end

  # Walked depth first, so a row's parent is cloned (and in the map) before
  # the row: a subtask of the source is a subtask of the copy.
  #
  # `clone_opts` goes down the whole recursion (the nested projects too);
  # with none, as `clone_template/3` does, the nested projects' settings come
  # whole and nobody owns them. `insert_template_copy/3` passes `:actor_uuid`
  # (an owner seat on every project that is not a template) and `settings:
  # :block` (only what `block_settings/1` keeps). `:strict`: `with_order_of/2`.
  defp clone_assignments_in_tx(source_assignments, project, clone_opts) do
    source_assignments
    |> PhoenixKitProjects.Outline.walk()
    |> Enum.reduce(%{}, fn {a, _depth}, acc ->
      parent_uuid = a.parent_uuid && Map.get(acc, a.parent_uuid)

      new_uuid =
        if is_nil(a.child_project_uuid) do
          clone_task_assignment_in_tx(a, project, parent_uuid)
        else
          clone_subproject_assignment_in_tx(a, project, parent_uuid, clone_opts)
        end

      Map.put(acc, a.uuid, new_uuid)
    end)
  end

  defp clone_task_assignment_in_tx(a, project, parent_uuid) do
    # `broadcast: false` — cloned inside the clone transaction; the post-commit
    # `:project_created` in `clone_template/2` signals the whole new tree.
    case create_assignment(
           %{
             "project_uuid" => project.uuid,
             "task_uuid" => clone_task_uuid(a.task_uuid),
             "status" => "waiting",
             "position" => a.position,
             "description" => a.description,
             # The row's own text in every language, and how urgent it is:
             # both are the template's, like the description beside them.
             "translations" => a.translations || %{},
             "priority" => a.priority,
             "estimated_duration" => a.estimated_duration,
             "estimated_duration_unit" => a.estimated_duration_unit,
             "counts_weekends" => a.counts_weekends,
             "optional" => a.optional,
             "assignees" => AssigneeSet.keys(a)
           },
           broadcast: false,
           admit: false
         ) do
      {:ok, new_a} ->
        # The source row's conditions (V33), unticked — a copy starts afresh.
        :ok = Checks.copy_rows(a.uuid, new_a.uuid)

        # Never cast (a place is the outline's to write): set here, the
        # parent being already cloned — the walk is depth first.
        if parent_uuid do
          from(x in Assignment, where: x.uuid == ^new_a.uuid)
          |> repo().update_all(set: [parent_uuid: parent_uuid])
        end

        new_a.uuid

      {:error, cs} ->
        repo().rollback(cs)
    end
  end

  # A library task is shared on purpose; a ONE-OFF task belongs to its one
  # project (its title and words live on the task row), so the clone gets a
  # copy of its own. Sharing it, a rename of the cloned task — or a delete
  # from the One-off lens — reached the template and every project made
  # from it. (`Repeats` copies an occurrence's one-off task the same way.)
  defp clone_task_uuid(nil), do: nil

  defp clone_task_uuid(task_uuid) do
    case repo().get(Task, task_uuid) do
      %Task{ad_hoc: true} = t ->
        attrs = %{
          "title" => t.title,
          "description" => t.description,
          "translations" => t.translations,
          "estimated_duration" => t.estimated_duration,
          "estimated_duration_unit" => t.estimated_duration_unit,
          "ad_hoc" => true
        }

        case %Task{} |> Task.changeset(attrs) |> repo().insert() do
          {:ok, copy} -> copy.uuid
          {:error, cs} -> repo().rollback(cs)
        end

      %Task{uuid: uuid} ->
        uuid

      nil ->
        task_uuid
    end
  end

  # A sub-project row in the source is **deep-cloned**: its child (a sub-template
  # when cloning a template) is recursively cloned into a fresh project, and a
  # new linking assignment is created pointing at the clone. The single-parent
  # unique index forbids reusing the same child, so the deep copy is mandatory.
  defp clone_subproject_assignment_in_tx(a, project, parent_uuid, clone_opts) do
    cloned_child =
      case get_project(a.child_project_uuid) do
        nil ->
          repo().rollback(:missing_child_project)

        child ->
          deep_clone_project_in_tx(
            child,
            %{"is_template" => to_string(project.is_template)},
            clone_opts
          )
      end

    link_attrs =
      cloned_child.uuid
      |> child_project_rollup()
      |> Map.merge(%{
        project_uuid: project.uuid,
        child_project_uuid: cloned_child.uuid,
        position: a.position
      })

    case %Assignment{} |> Assignment.subproject_changeset(link_attrs) |> repo().insert() do
      {:ok, new_link} ->
        # The linking changeset never casts a parent; a sub-project row
        # that sat under a task keeps its place.
        if parent_uuid do
          from(x in Assignment, where: x.uuid == ^new_link.uuid)
          |> repo().update_all(set: [parent_uuid: parent_uuid])
        end

        new_link.uuid

      {:error, cs} ->
        repo().rollback(cs)
    end
  end

  # Recursively clones `src` (template or project) into a brand-new project:
  # copies its scalar fields, clones every assignment (tasks AND nested
  # sub-projects, via `clone_assignments_in_tx/3`) and re-wires dependencies.
  # `overrides` lets the caller flip `is_template` for the instantiated copy.
  # `clone_opts`: see `clone_assignments_in_tx/3`.
  defp deep_clone_project_in_tx(%Project{} = src, overrides, clone_opts) do
    attrs =
      Map.merge(
        %{
          "name" => src.name,
          "description" => src.description,
          # A nested sub-project has no instantiation form to re-supply these,
          # so they must be carried from the source or the clone loses its
          # multilang content, workflow source/settings, and assignee. Mirrors
          # `clone_template/2` (status source) and extends it to the fields only
          # a clone-from-source — not a form — can preserve.
          "translations" => src.translations,
          "settings" => cloned_settings(src.settings, clone_opts),
          "status_entity_uuid" => src.status_entity_uuid,
          # The whole set (V30), not the one-assignee mirror.
          "assignees" => AssigneeSet.keys(src),
          "counts_weekends" => to_string(src.counts_weekends),
          "start_mode" => src.start_mode,
          "is_template" => "false"
        },
        overrides
      )

    # `inherit_status_slug_in_tx/2` carries the server-owned `current_status_slug`
    # (not a regular changeset field), same as the root template clone.
    new_project = attrs |> create_project_in_tx(clone_opts) |> inherit_status_slug_in_tx(src)
    src_assignments = list_assignments(src.uuid)
    src_deps = list_all_dependencies(src.uuid)
    clone_opts = with_order_of(clone_opts, new_project)
    uuid_map = clone_assignments_in_tx(src_assignments, new_project, clone_opts)
    clone_dependencies_in_tx(src_deps, src.uuid, uuid_map, clone_opts)
    new_project
  end

  # The settings a nested project is cloned with: all of them for a
  # template's clone, the block's own for an inserted block.
  defp cloned_settings(settings, clone_opts) do
    if Keyword.get(clone_opts, :settings) == :block,
      do: block_settings(settings),
      else: settings
  end

  # What an inserted block keeps of a template's `settings`: how it works
  # (the flags, how it ends, the task list, the status wording). Who may
  # see or do what (`authz`, `visibility`, `agents`), how it looks
  # (`header`, `cover_file_uuid`) and the clone's back-link are the new
  # sub-project's defaults, as for `create_subproject/3`.
  @block_settings_keys ~w(features completion outline use_status_translations)

  defp block_settings(settings), do: Map.take(settings, @block_settings_keys)

  # `strict: true` once the strict order acts on `copy` or on what it is made
  # for: a nested copy is linked under it only after its rows are wired, so it
  # cannot be asked of the copy itself.
  defp with_order_of(clone_opts, copy) do
    strict? =
      Keyword.get(clone_opts, :strict, false) or PhoenixKitProjects.Order.enabled?(copy.uuid)

    Keyword.put(clone_opts, :strict, strict?)
  end

  # A step held in the source is not copied: where the source's order acts, or
  # the copy's will, the chain is read through it (`Order.waits/3`), so the copy
  # waits past it. The written ones go first: one read through that would close
  # a circle with them is left out, and does not cost the whole copy.
  defp clone_dependencies_in_tx(deps, source_uuid, uuid_map, clone_opts) do
    pairs = Enum.map(deps, &{&1.assignment_uuid, &1.depends_on_uuid})
    strict? = Keyword.fetch!(clone_opts, :strict)

    all =
      for {row, on} <- PhoenixKitProjects.Order.waits(source_uuid, pairs, strict?),
          uuid <- on,
          do: {row, uuid}

    {written, read_through} = Enum.split_with(all, &(&1 in pairs))

    for {new_a, new_dep} <- copied_pairs(written, uuid_map),
        do: clone_one_dependency_in_tx(new_a, new_dep)

    for {new_a, new_dep} <- copied_pairs(read_through, uuid_map),
        not would_create_cycle?(new_a, new_dep),
        do: clone_one_dependency_in_tx(new_a, new_dep)
  end

  defp copied_pairs(pairs, uuid_map) do
    for {row, uuid} <- pairs,
        new_a = Map.get(uuid_map, row),
        new_dep = Map.get(uuid_map, uuid),
        do: {new_a, new_dep}
  end

  defp clone_one_dependency_in_tx(assignment_uuid, depends_on_uuid) do
    # `broadcast: false` — inside the clone transaction; the post-commit
    # `:project_created` covers the cloned tree.
    case add_dependency(assignment_uuid, depends_on_uuid, broadcast: false, copied: true) do
      {:ok, _} -> :ok
      {:error, cs} -> repo().rollback(cs)
    end
  end

  @doc """
  Stamps `started_at` on the project and broadcasts `:project_started`.

  `started_at` defaults to `DateTime.utc_now()`. Pass a `%DateTime{}` to
  backdate (the user picked an earlier date in the start-project modal)
  or future-date (the project is being prepared but the actual start
  is later than today).
  """
  @spec start_project(Project.t(), DateTime.t() | nil) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def start_project(%Project{} = p, started_at \\ nil) do
    started_at = started_at || DateTime.utc_now()

    # Stamp `started_at` AND cement the project's workflow statuses in one
    # transaction so a running project never exists with a half-copied
    # status set. `cement_project_statuses/2` is a no-op when entities is
    # unavailable or the project is already cemented (see Statuses).
    txn =
      repo().transaction(fn ->
        # Read under a lock whether it had started: a second Start (a stale
        # dialog, another tab) writes nothing — the schedule keeps the day it
        # really started on — and tells nobody again. `FOR NO KEY UPDATE`:
        # it serialises the starters without blocking the foreign-key checks
        # of rows being added to the project meanwhile.
        was_started? =
          repo().one(
            from(x in Project,
              where: x.uuid == ^p.uuid,
              lock: "FOR NO KEY UPDATE",
              select: x.started_at
            )
          ) != nil

        if was_started? do
          {get_project(p.uuid) || p, true}
        else
          case p |> Project.changeset(%{started_at: started_at}) |> repo().update() do
            {:ok, updated} ->
              PhoenixKitProjects.Statuses.cement_project_statuses(updated)
              {updated, false}

            {:error, changeset} ->
              repo().rollback(changeset)
          end
        end
      end)

    case txn do
      {:ok, {updated, true}} ->
        {:ok, updated}

      {:ok, {updated, false}} ->
        ProjectsPubSub.broadcast_project(:project_started, project_payload(updated))
        PhoenixKitProjects.Handoffs.project_started(updated)
        # After the notices: what this releases is released silently.
        PhoenixKitProjects.Handoffs.release_first(updated)
        {:ok, updated}

      {:error, _} = err ->
        err
    end
  end

  @doc "Soft-hides the project by stamping `archived_at`. Idempotent — re-archiving rewrites the timestamp."
  @spec archive_project(Project.t()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def archive_project(%Project{} = p) do
    with {:ok, updated} <-
           p |> Project.changeset(%{archived_at: DateTime.utc_now()}) |> repo().update() do
      ProjectsPubSub.broadcast_project(:project_archived, project_payload(updated))
      {:ok, updated}
    end
  end

  @doc "Unarchives the project by clearing `archived_at`, reversing `archive_project/1`."
  @spec unarchive_project(Project.t()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def unarchive_project(%Project{} = p) do
    with {:ok, updated} <-
           p |> Project.changeset(%{archived_at: nil}) |> repo().update() do
      ProjectsPubSub.broadcast_project(:project_unarchived, project_payload(updated))
      {:ok, updated}
    end
  end

  @doc """
  Called after an assignment status change. Checks whether all assignments
  in the project are done. If so, sets `completed_at`. If not (e.g., a task
  was reopened), clears it. Returns the (possibly updated) project.
  """
  @spec recompute_project_completion(uuid()) ::
          :ok
          | {:completed, Project.t()}
          | {:reopened, Project.t()}
          | {:unchanged, Project.t()}
          | {:error, term()}
  def recompute_project_completion(project_uuid) do
    recompute_project_completion(project_uuid, 0)
  end

  # Depth guard: the parent chain (V127 sub-projects) is finite and acyclic by
  # construction (single-parent unique index + inline-only creation), but cap
  # the upward walk defensively so corrupted data can never spin forever.
  @max_rollup_depth 64

  defp lock_project_row(project_uuid) do
    repo().one(
      from(p in Project,
        where: p.uuid == ^project_uuid,
        select: p.uuid,
        lock: "FOR NO KEY UPDATE"
      )
    )
  end

  defp recompute_project_completion(project_uuid, depth) do
    # The read + check + update run in a transaction under the project
    # row's lock, so two concurrent status changes (the last two tasks
    # ticked at once) cannot both read `completed_at: nil` and both mark the
    # project completed: the second waits, then reads the first's result
    # and finds nothing to change — one transition, one broadcast, one
    # audit row. `FOR NO KEY UPDATE` (as `Outline.with_project_lock/2`): it
    # never blocks an insert's foreign-key check on the row.
    result =
      repo().transaction(fn ->
        lock_project_row(project_uuid)

        case get_project(project_uuid) do
          nil ->
            :ok

          %Project{is_template: true} ->
            :ok

          project ->
            # A project with no lifecycle has no finish to reach. Checking
            # the last item off a shared checklist is not an achievement
            # to announce and file away — it is a checklist with
            # everything checked, and it stays exactly where it was.
            if PhoenixKitProjects.Features.on?(project, "lifecycle") do
              decide_completion(project)
            else
              :ok
            end
        end
      end)
      |> case do
        {:ok, res} -> res
        {:error, _} = err -> err
      end

    # Broadcast the completion transition AFTER the transaction commits, so a
    # rollback can't leak a `:project_completed`/`:project_reopened` for a
    # project that didn't actually settle. `mark_completed`/`mark_reopened`
    # only persist + return the transition; the broadcast lives here.
    case result do
      {:completed, project} ->
        ProjectsPubSub.broadcast_project(:project_completed, project_payload(project))

      {:reopened, project} ->
        ProjectsPubSub.broadcast_project(:project_reopened, project_payload(project))

      _ ->
        :ok
    end

    # After the project's own completion settles, push its rolled-up state onto
    # the parent's linking assignment (if this project is itself a sub-project)
    # and recompute the parent in turn — so completion/progress climbs the tree.
    propagate_rollup_to_parent(project_uuid, depth)

    result
  end

  # If `child_project_uuid` is embedded in some parent assignment, refresh that
  # linking row's denormalized rollup (status / progress / hours / completion)
  # from the child, then recompute the parent so the change keeps climbing.
  # Runs AFTER the child's own transaction commits, so the rollup reads the
  # settled child state.
  defp propagate_rollup_to_parent(_child_project_uuid, depth) when depth >= @max_rollup_depth do
    Logger.warning("[Projects] sub-project rollup depth cap hit (#{@max_rollup_depth}); stopping")
    :ok
  end

  # The link row is locked before the child is read, and written in the same
  # transaction: two rollups of one child (a Done and a reopen a moment
  # apart) take turns, and the later reads the child as the earlier left it.
  # Read first and written later, a slow rollup wrote an old "done" over the
  # reopen's open state (codex).
  defp propagate_rollup_to_parent(child_project_uuid, depth) do
    repo().transaction(fn ->
      with %Assignment{} = link <-
             repo().one(
               from(a in Assignment,
                 where: a.child_project_uuid == ^child_project_uuid,
                 lock: "FOR NO KEY UPDATE"
               )
             ),
           %{} = rollup <- child_project_rollup(child_project_uuid, link) do
        # What its finish unlocks, read before the write as the page's "next
        # up" reads it for a task ticked by hand.
        next_up = subproject_next_up(link, rollup)

        case link |> Assignment.subproject_changeset(rollup) |> repo().update() do
          {:ok, updated} -> {link, updated, next_up}
          {:error, _cs} -> :skip
        end
      else
        _ -> :skip
      end
    end)
    |> case do
      {:ok, {link, updated, next_up}} -> after_rollup(link, updated, next_up, depth)
      _ -> :ok
    end
  end

  defp after_rollup(link, updated, next_up, depth) do
    ProjectsPubSub.broadcast_assignment(:assignment_updated, %{
      uuid: updated.uuid,
      project_uuid: updated.project_uuid
    })

    PhoenixKitProjects.Handoffs.batch(fn ->
      broadcast_status_changed(updated, link.status, :auto)
    end)

    note_finished_subproject(updated, next_up)

    recompute_project_completion(updated.project_uuid, depth + 1)
  end

  # A sub-project that finishes by itself (`subproject_auto`) releases
  # nothing on its own (Max, 2026-10-31: "go with b"). What its finish
  # unlocks — the not-started rows nothing else holds up any more — is
  # noted for the page that handled the last Done (`collect_finished_subprojects/1`),
  # which opens the usual "next up" dialog for the person in front of it.
  # A process with no page (the API, a job) notes nothing: the rows stay
  # where they are until a person starts them.
  defp subproject_next_up(%Assignment{status: "done"}, _rollup), do: []

  defp subproject_next_up(%Assignment{} = link, %{status: "done"}),
    do: PhoenixKitProjects.Handoffs.would_ready(link.project_uuid, link.uuid)

  defp subproject_next_up(_link, _rollup), do: []

  @finished_subprojects :pkp_finished_subprojects

  @doc """
  Runs `fun` and returns `{result, finished}`: every sub-project row that
  finished by itself while it ran (its last task done, `subproject_auto`)
  and unlocked rows that still wait — `[%{link_uuid, project_uuid,
  row_uuids}]`, deepest first. A page wraps the step a person took in it
  and offers the "next up" dialog for those rows; nothing is released
  without that. Outside a wrapper nothing is collected.
  """
  @spec collect_finished_subprojects((-> result)) :: {result, [map()]} when result: term()
  def collect_finished_subprojects(fun) when is_function(fun, 0) do
    previous = Process.get(@finished_subprojects)
    Process.put(@finished_subprojects, [])

    try do
      result = fun.()
      {result, Enum.reverse(Process.get(@finished_subprojects) || [])}
    after
      if is_nil(previous),
        do: Process.delete(@finished_subprojects),
        else: Process.put(@finished_subprojects, previous)
    end
  end

  defp note_finished_subproject(_link, []), do: :ok

  defp note_finished_subproject(%Assignment{} = link, rows) do
    case Process.get(@finished_subprojects) do
      noted when is_list(noted) ->
        entry = %{
          link_uuid: link.uuid,
          project_uuid: link.project_uuid,
          row_uuids: Enum.map(rows, & &1.uuid)
        }

        Process.put(@finished_subprojects, [entry | noted])

      _ ->
        :ok
    end
  end

  # Computes the denormalized rollup a sub-project's linking assignment carries.
  # The child project is the source of truth; this snapshots its current
  # progress/hours/completion into the shape `subproject_changeset/2` casts.
  # Hours are stored in MINUTES (`round(total_hours * 60)`) so sub-hour child
  # totals survive the integer `estimated_duration` column without drift.
  # Without a linking row yet (one being made): nothing to keep.
  defp child_project_rollup(child_project_uuid), do: child_project_rollup(child_project_uuid, nil)

  defp child_project_rollup(child_project_uuid, link) do
    case get_project(child_project_uuid) do
      nil -> nil
      child -> child |> build_child_rollup(project_summary(child), link) |> keep_hand_status(link)
    end
  end

  # "Sub-project status follows its tasks" (`subproject_auto`, on by
  # default — Max, 2026-10-30) is the PARENT's switch: off, the row's status
  # is set by hand like a task's and only the figures follow the child.
  defp keep_hand_status(rollup, nil), do: rollup

  defp keep_hand_status(rollup, link) do
    if PhoenixKitProjects.Features.on?(link.project_uuid, "subproject_auto"),
      do: rollup,
      else: Map.drop(rollup, [:status, :completed_at])
  end

  # The linking row's `estimated_duration` is an int4 of MINUTES; a child whose
  # tasks add up past it (a few absurd estimates) rolls up to the column's
  # ceiling rather than raising from the database and leaving the parent stale.
  @max_rollup_minutes 2_147_483_647

  defp build_child_rollup(child, summary, link) do
    total_hours = rollup_val(summary, :total_hours, 0.0)
    status = rollup_status(child, summary, link)

    # A completed sub-project reads as 100% even though the module's
    # `progress_pct` is the average of the per-task sliders (completing a task
    # doesn't move its slider) — otherwise a "done" row would show 0%. For an
    # in-progress sub-project the rolled-up slider average is the right number.
    # An ongoing child with every task done is "caught up": 100% on a row
    # that is not done, so the parent stays open.
    progress =
      cond do
        status == "done" -> 100
        caught_up?(child, summary) -> 100
        true -> rollup_val(summary, :progress_pct, 0)
      end

    %{
      status: status,
      progress_pct: progress,
      estimated_duration: min(round(total_hours * 60), @max_rollup_minutes),
      estimated_duration_unit: "minutes",
      track_progress: true,
      completed_at: child.completed_at
    }
  end

  # A sub-project's denormalized status, the way a task's moves: "done" once
  # the child is completed or every one of its tasks is done (an ongoing
  # child never finishes), "in_progress" once any work has started, and
  # before that it stays where its row is — "waiting" until someone
  # releases it, then "can be started" (the boss, 2026-10-30: sub-projects
  # get the same statuses as tasks, Waiting included).
  defp rollup_status(%{completed_at: %DateTime{}}, _summary, _link), do: "done"

  defp rollup_status(child, summary, link) do
    total = rollup_val(summary, :total, 0)
    done = rollup_val(summary, :done, 0)
    in_progress = rollup_val(summary, :in_progress, 0)
    progress = rollup_val(summary, :progress_pct, 0)

    # Ongoing work is under way from the day it is made, with or without
    # a task begun (a template's row describes nothing live).
    under_way? = Project.ongoing?(child) and Map.get(child, :is_template) != true

    cond do
      not Project.ongoing?(child) and total > 0 and done == total -> "done"
      under_way? or (total > 0 and (done > 0 or in_progress > 0 or progress > 0)) -> "in_progress"
      match?(%{status: "waiting"}, link) -> "waiting"
      true -> "todo"
    end
  end

  @doc "Whether an ongoing project has every task done — nothing open, nothing ended."
  @spec caught_up?(Project.t()) :: boolean()
  def caught_up?(%Project{} = project), do: caught_up?(project, project_summary(project))

  defp caught_up?(project, summary) do
    total = rollup_val(summary, :total, 0)
    Project.ongoing?(project) and total > 0 and rollup_val(summary, :done, 0) == total
  end

  defp rollup_val(nil, _key, default), do: default
  defp rollup_val(summary, key, _default) when is_map(summary), do: Map.fetch!(summary, key)

  defp decide_completion(project) do
    # A task with subtasks is the sum of them: only the rows with nothing
    # under them are counted, here as everywhere a project counts its work.
    assignments = project.uuid |> list_assignments() |> PhoenixKitProjects.Outline.leaves()
    total = length(assignments)
    done = Enum.count(assignments, &(&1.status == "done"))

    cond do
      # Ongoing work never ends on its own: every task done is "all caught
      # up", and the client's next idea reopens nothing because nothing
      # closed. A person completes it by hand.
      Project.ongoing?(project) ->
        {:unchanged, project}

      total > 0 and done == total and project.completed_at == nil ->
        mark_completed(project)

      done != total and project.completed_at != nil ->
        mark_reopened(project)

      true ->
        {:unchanged, project}
    end
  end

  # Persists completion and returns the transition; the `:project_completed`
  # broadcast is emitted by `recompute_project_completion/2` after its
  # transaction commits (never from inside the tx).
  defp mark_completed(project) do
    case project |> Project.changeset(%{completed_at: DateTime.utc_now()}) |> repo().update() do
      {:ok, updated} -> {:completed, updated}
      other -> other
    end
  end

  # Persists reopening and returns the transition; the `:project_reopened`
  # broadcast is emitted by `recompute_project_completion/2` after commit.
  defp mark_reopened(project) do
    case project |> Project.changeset(%{completed_at: nil}) |> repo().update() do
      {:ok, updated} -> {:reopened, updated}
      other -> other
    end
  end

  @doc """
  What picking a template brings — the creation form's server-rendered
  preview (the brainstorm's "preview consequences" consensus): task
  count, the first few task titles (by position), the extensions the
  clone will carry, and how many feature flags the template pins.
  Cheap enough to run on selection; `nil` for an unknown uuid.
  """
  @spec template_preview(uuid()) :: map() | nil
  def template_preview(template_uuid) when is_binary(template_uuid) do
    case get_project(template_uuid) do
      %Project{is_template: true} = template ->
        assignments = list_assignments(template.uuid)

        sample =
          assignments
          |> Enum.sort_by(& &1.position)
          |> Enum.take(5)
          |> Enum.map(&Assignment.label(&1, PhoenixKitProjects.L10n.current_content_lang()))
          |> Enum.reject(&is_nil/1)

        ext_rows =
          template.uuid
          |> PhoenixKitProjects.Extensions.list_rows()
          |> Enum.filter(& &1.enabled)

        %{
          task_count: length(assignments),
          sample_titles: sample,
          extensions: Enum.map(ext_rows, & &1.ext_key),
          extension_configs: Map.new(ext_rows, fn row -> {row.ext_key, row.config || %{}} end),
          features: Map.get(template.settings, "features", %{}),
          flag_count: template.settings |> Map.get("features", %{}) |> map_size(),
          counts_weekends: template.counts_weekends == true
        }

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  def template_preview(_), do: nil

  # ── Assignments ────────────────────────────────────────────────────

  @assignment_preloads [
    :task,
    # The row's own project, for its key: a task's ref is `KEY-number`
    # (`Assignment.ref/1`), and a list can mix a parent's rows with its
    # sub-projects'. One read for the whole list.
    :project,
    :assigned_team,
    :assigned_department,
    :completed_by,
    assigned_person: [:user]
  ]

  # Every assignee (V29), with what names it, in one statement per list.
  defp assignment_preloads do
    @assignment_preloads ++
      [
        assignee_links: AssigneeSet.link_query(),
        # Deep-preload the embedded child's assignees (V128; V30: its set) so
        # a sub-project row can show who the sub-project is assigned to.
        child_project: [
          :assigned_team,
          :assigned_department,
          assigned_person: [:user],
          assignee_links: AssigneeSet.link_query(:project)
        ]
      ]
  end

  @assignee_preloads [:assigned_team, :assigned_department, assigned_person: [:user]]

  @doc "Fetches a project with its assignee associations preloaded (V128)."
  @spec get_project_with_assignee(uuid()) :: Project.t() | nil
  def get_project_with_assignee(id) do
    case get_project(id) do
      nil ->
        nil

      project ->
        repo().preload(
          project,
          @assignee_preloads ++ [assignee_links: AssigneeSet.link_query(:project)]
        )
    end
  end

  @doc "Lists assignments within a project, ordered by position, with related records preloaded."
  @spec list_assignments(uuid()) :: [Assignment.t()]
  def list_assignments(project_uuid) do
    Assignment
    |> where([a], a.project_uuid == ^project_uuid and a.review_status == "accepted")
    |> order_by([a], asc: a.position, asc: a.inserted_at)
    |> preload(^assignment_preloads())
    |> repo().all()
  end

  @doc """
  The accepted assignments of a set of projects AND every sub-project
  beneath them, as `%{project_uuid => [Assignment.t()]}` — each list in
  `list_assignments/1` order with the same preloads. One `WHERE project_uuid
  IN (…)` read per depth level: the roots, then the children the linking
  rows name, then theirs, until a level names nothing new (or
  #{@max_subproject_depth} levels). A project with no rows maps to `[]`.
  The batched base the tree summaries and `ScheduleLayout.trees/1` read
  from, so a dashboard of N projects costs O(depth) queries, not O(nodes).

  `depth: 1` reads the given projects' own rows only (one statement) — for
  a caller that shows a project's tasks and not what is nested under them.
  `preload:` replaces the preloads, for one that needs less than a row drawn;
  the walk itself needs `:child_project`.
  """
  @spec assignments_by_project([uuid()], keyword()) :: %{uuid() => [Assignment.t()]}
  def assignments_by_project(project_uuids, opts \\ []) when is_list(project_uuids) do
    depth = opts |> Keyword.get(:depth, @max_subproject_depth) |> min(@max_subproject_depth)
    preloads = Keyword.get_lazy(opts, :preload, &assignment_preloads/0)
    load_forest(Enum.uniq(project_uuids), %{}, depth, preloads)
  end

  defp load_forest([], acc, _hops, _preloads), do: acc
  defp load_forest(_uuids, acc, 0, _preloads), do: acc

  defp load_forest(uuids, acc, hops, preloads) do
    rows =
      Assignment
      |> where([a], a.project_uuid in ^uuids and a.review_status == "accepted")
      |> order_by([a], asc: a.position, asc: a.inserted_at)
      |> preload(^preloads)
      |> repo().all()

    # Every asked-for uuid gets an entry, so a later lookup never re-queries.
    grouped = Map.new(uuids, &{&1, []}) |> Map.merge(Enum.group_by(rows, & &1.project_uuid))
    acc = Map.merge(acc, grouped)

    next =
      rows
      |> Enum.map(& &1.child_project_uuid)
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(acc, &1)))
      |> Enum.uniq()

    load_forest(next, acc, hops - 1, preloads)
  end

  defp maybe_pending_review(changeset, :pending) do
    Ecto.Changeset.put_change(changeset, :review_status, "pending")
  end

  defp maybe_pending_review(changeset, _accepted), do: changeset

  @doc """
  Accepts or rejects a submission that is waiting on a decision.

  Only ever moves a row OUT of `pending`: accepting an accepted task is a
  no-op, and nothing here can push accepted work back into the queue, which
  would make a decision somebody already took look undecided.

  Rejected rows are kept rather than deleted. A public intake needs to be
  able to answer "what did strangers send us, and what did we do about it",
  and a deleted row answers neither.
  """
  @spec review_assignment(uuid(), :accepted | :rejected, keyword()) ::
          {:ok, Assignment.t()} | {:error, term()}
  def review_assignment(assignment_uuid, decision, opts \\ [])
      when is_binary(assignment_uuid) and decision in [:accepted, :rejected] do
    case repo().get(Assignment, assignment_uuid) do
      nil ->
        {:error, :not_found}

      %Assignment{review_status: "pending"} = assignment ->
        assignment
        |> decide_pending(decision)
        |> case do
          {:ok, updated} ->
            log_activity(%{
              action: "projects.submission_#{decision}",
              actor_uuid: Keyword.get(opts, :actor_uuid),
              resource_type: "assignment",
              resource_uuid: updated.uuid,
              metadata: %{"project_uuid" => updated.project_uuid}
            })

            # Held back while it waited for review: its people are admitted
            # now that it is a task.
            if decision == :accepted, do: Members.admit_assignees(updated, [], opts)

            ProjectsPubSub.broadcast_assignment(:assignment_updated, %{
              uuid: updated.uuid,
              project_uuid: updated.project_uuid
            })

            {:ok, updated}

          {:already, nil} ->
            {:error, :not_found}

          {:already, already} ->
            {:ok, already}
        end

      already ->
        {:ok, already}
    end
  end

  # Written only while the row is still pending: two reviewers who both read
  # `pending` could each record their decision, the later overwriting the
  # earlier with both audited (codex). The one who loses the race gets the
  # row as the first decided it, as for any already decided row.
  defp decide_pending(%Assignment{uuid: uuid}, decision) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    from(a in Assignment,
      where: a.uuid == ^uuid and a.review_status == "pending",
      select: a
    )
    |> repo().update_all(set: [review_status: Atom.to_string(decision), updated_at: now])
    |> case do
      {1, [updated]} -> {:ok, updated}
      {0, _} -> {:already, repo().get(Assignment, uuid)}
    end
  end

  @doc """
  Submissions still awaiting a decision, newest first.

  Separate from `list_assignments/1` on purpose: these are not tasks yet,
  so nothing that draws the project should be able to pick them up by
  accident.
  """
  @spec list_pending_reviews(uuid()) :: [Assignment.t()]
  def list_pending_reviews(project_uuid) when is_binary(project_uuid) do
    Assignment
    |> where([a], a.project_uuid == ^project_uuid and a.review_status == "pending")
    |> order_by([a], desc: a.inserted_at)
    |> preload(^assignment_preloads())
    |> repo().all()
  end

  @doc "Fetches an assignment by uuid with related records preloaded, or `nil` if not found."
  @spec get_assignment(uuid()) :: Assignment.t() | nil
  def get_assignment(id) do
    case Refs.parse(id) do
      {:uuid, uuid} ->
        Assignment |> preload(^assignment_preloads()) |> repo().get(uuid)

      {:task, key, number} ->
        with %Project{uuid: project_uuid} <- project_by_key(key) do
          Assignment
          |> where([a], a.project_uuid == ^project_uuid and a.number == ^number)
          |> preload(^assignment_preloads())
          |> repo().one()
        end

      _ ->
        nil
    end
  end

  @doc """
  Fetches the assignments among `uuids` that belong to `project_uuid`, in a
  single query. Used to authorize multi-endpoint operations (e.g. dependency
  removal, which must confirm BOTH endpoints live in the viewed project)
  without one round-trip per uuid. No preloads — callers only check scope.
  """
  @spec scoped_assignments([uuid()], uuid()) :: [Assignment.t()]
  def scoped_assignments(uuids, project_uuid) when is_list(uuids) do
    uuids = Enum.flat_map(uuids, &uuid_or_none/1)

    Assignment
    |> where([a], a.uuid in ^uuids and a.project_uuid == ^project_uuid)
    |> repo().all()
  end

  # A posted id list may hold anything: only the uuids are looked up.
  defp uuid_or_none(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> [uuid]
      :error -> []
    end
  end

  @doc "Returns a changeset for the given assignment."
  @spec change_assignment(Assignment.t(), map()) :: Ecto.Changeset.t()
  def change_assignment(%Assignment{} = a, attrs \\ %{}), do: Assignment.changeset(a, attrs)

  @doc """
  Inserts an assignment and broadcasts `:assignment_created`.

  Pass `broadcast: false` to skip the broadcast — used by callers inserting
  inside a larger transaction (template clone, closure-pull) that emit their
  own event after the transaction commits. Those callers pass `admit: false`
  too and call `Members.admit_assignees/3` after the commit: admission
  writes, logs and notifies, none of which belongs inside their
  transaction. `:actor_uuid` names who the admission is logged for.

  `checks: [%{"phase", "title"}]` gives the new row its conditions (V33),
  none of them ticked, in one transaction with the row: a list that is not
  valid (`Checks.limit/0`, a phase, a text) is a changeset error and nothing
  is written. A condition the system answers (`"mode"`, `"check_key"`,
  `"params"`) is a right of its own: `system_rights?: true` (what
  `Authz.settings?/1` says of the caller; **without the option, `false`**) —
  except what the task's library defaults hold, which is a copy and is let
  through. Without it the row has none — a library task's defaults come
  with `create_assignment_from_template/3`. `nil` or no option is the same
  as `[]` here; a value that is not a list is a changeset error
  (`Checks.error_message(:invalid)`).

  A row made `in_progress` or `done` with conditions that are not ticked is
  refused (`{:error, {:refused, reasons}}`, nothing written). Where the
  strict order acts (`Gate.hold_back?/1`) a new row is made at most `todo`
  (`progress_pct` 0): it is placed in the list after it is written, so what
  it waits on cannot be judged yet — starting it is an ordinary move.
  """
  @spec create_assignment(map(), keyword()) ::
          {:ok, Assignment.t()}
          | {:error, Ecto.Changeset.t() | {:refused, [Gate.reason()]}}
  def create_assignment(attrs, opts \\ []) do
    # Auto-assign the next position so a fresh add lands at the
    # bottom of the project's manually-reordered timeline. Caller-
    # supplied positions win — covers `clone_template/2` (which
    # preserves the source assignment's position) and any future
    # programmatic batch insert that wants explicit ordering.
    project_uuid = Map.get(attrs, "project_uuid") || Map.get(attrs, :project_uuid)

    attrs =
      attrs
      |> put_default_position(fn -> next_assignment_position(project_uuid) end)
      |> hold_back_status(project_uuid)

    # Sorted on creation by default: somebody sitting in the admin who adds
    # a task has, by the act of adding it, decided it belongs here. Callers
    # that receive work from OUTSIDE — the public portal — pass
    # `sorted: false`, and that is what fills the triage queue.
    #
    # Not castable, deliberately, for the same reason `source` is not: it
    # records a decision a person made, so it must come from trusted code
    # rather than from whatever the caller put in a params map.
    with {:ok, a} <-
           %Assignment{}
           |> Assignment.changeset(attrs)
           |> maybe_pending_review(Keyword.get(opts, :review, :accepted))
           |> insert_with_checks(Keyword.get(opts, :checks), opts) do
      # Whoever it is assigned to can open the project (Max, 2026-11-19).
      # A caller inside a transaction passes `admit: false` and admits after
      # its commit (`Members.admit_users/3`).
      if Keyword.get(opts, :admit, true), do: Members.admit_assignees(a, [], opts)

      if Keyword.get(opts, :broadcast, true) do
        ProjectsPubSub.broadcast_assignment(:assignment_created, %{
          uuid: a.uuid,
          project_uuid: a.project_uuid
        })
      end

      {:ok, a}
    end
  end

  # The row and its conditions in one write, for a task only: a sub-project's
  # row has none of its own (`Checks.replace/3`). With none, the plain insert in
  # no transaction of its own: a caller already inside one (the clone, the
  # closure) rolls back on the error as it always did.
  defp insert_with_checks(changeset, checks, _opts) when checks in [nil, []],
    do: repo().insert(changeset)

  defp insert_with_checks(changeset, checks, opts) do
    check_opts = [
      system_rights?: Keyword.get(opts, :system_rights?, false),
      library: library_defaults(changeset)
    ]

    case normalize_new_checks(changeset, checks, check_opts) do
      {:ok, _} ->
        repo().transaction(fn ->
          with {:ok, a} <- repo().insert(changeset),
               :ok <- Checks.insert_defaults(checks, a.uuid, check_opts),
               :ok <- check_new_row(a, checks) do
            a
          else
            {:error, %Ecto.Changeset{} = cs} ->
              repo().rollback(cs)

            {:error, {:refused, _} = refused} ->
              repo().rollback(refused)

            {:error, reason} when is_atom(reason) ->
              repo().rollback(checks_error(changeset, reason))
          end
        end)

      {:error, reason} ->
        {:error, checks_error(changeset, reason)}
    end
  end

  defp normalize_new_checks(changeset, checks, check_opts) do
    if Ecto.Changeset.get_field(changeset, :child_project_uuid),
      do: {:error, :not_a_task},
      else: Checks.normalize(checks, check_opts)
  end

  # The defaults of the library task the row is made from: what a row takes
  # of them is a copy. Nothing for a row with no task, or one that is gone.
  defp library_defaults(changeset) do
    with uuid when is_binary(uuid) <- Ecto.Changeset.get_field(changeset, :task_uuid),
         %Task{checks: checks} <- repo().get(Task, uuid) do
      checks
    else
      _ -> []
    end
  end

  # A row made started or done with conditions still to tick: refused. Only
  # its conditions are judged — it has no place in the list yet, so the
  # order is not (`hold_back_status/2` keeps it from being made started). A
  # row made with none has nothing to judge, and the project is not read.
  defp check_new_row(%Assignment{status: status} = a, checks)
       when status in ["in_progress", "done"] and checks not in [nil, []] do
    ctx = Gate.context(a.project_uuid, order: false)
    row = %{uuid: a.uuid, status: "waiting", child_project_uuid: a.child_project_uuid}

    case Gate.refusals(ctx, [row], status) do
      refused when map_size(refused) == 0 -> :ok
      refused -> {:error, {:refused, refused |> Map.values() |> List.flatten()}}
    end
  end

  defp check_new_row(%Assignment{}, _checks), do: :ok

  # Where the strict order acts, a new row is at most `todo` and at 0%. Done
  # on the attrs, before the changeset: `stamp_started` runs on it. Only
  # when the row asks for more (the project is not read otherwise).
  defp hold_back_status(attrs, project_uuid) do
    with {:ok, status} <- fetch_attr(attrs, :status),
         true <- status in ["in_progress", "done"],
         true <- is_binary(project_uuid) and Gate.hold_back?(project_uuid) do
      attrs
      |> put_attr(:status, "todo")
      |> put_attr(:progress_pct, 0)
    else
      _ -> attrs
    end
  end

  # Writes under the key the map already uses (a changeset cast takes atoms
  # or strings, never both).
  defp put_attr(attrs, field, value) do
    if Map.has_key?(attrs, field),
      do: Map.put(attrs, field, value),
      else: Map.put(attrs, Atom.to_string(field), value)
  end

  # `checks:` in a caller's options. `nil` or no option is "not sent": what
  # the project takes of the library task's conditions where there is one.
  # `[]` is "none". Anything else that is not a list is refused by
  # `Checks.normalize/1` (`:invalid`).
  defp checks_or_library(opts, %Task{} = task, project_uuid) do
    case Keyword.get(opts, :checks) do
      nil -> Checks.from_library(task, project_uuid)
      checks -> checks
    end
  end

  defp given_checks(opts) do
    case Keyword.get(opts, :checks) do
      nil -> []
      checks -> checks
    end
  end

  # The changeset the form shows for a list of conditions that was refused:
  # the text is about the conditions, and it stays an insert's.
  defp checks_error(%Ecto.Changeset{} = changeset, reason) do
    changeset
    |> Ecto.Changeset.add_error(:checks, Checks.error_message(reason))
    |> Map.put(:action, :insert)
  end

  @doc """
  Creates a library task AND its assignment in `project_uuid` in one
  transaction — the write behind "add a task that is not in the library
  yet", whether it comes from the full form (a reusable library task) or
  from a project's quick-add composer (a one-off, `ad_hoc: true` task).

  Inside the transaction: the project row is locked (`FOR NO KEY UPDATE`) so two
  people adding at the same time cannot both claim the same bottom
  `position`; the task is inserted; the assignment is inserted pointing at
  it. NOTHING else — no broadcast, no activity log, so a rollback can never
  leave a phantom event on someone else's screen or an audit line for a
  row that does not exist. The `:task_created` / `:assignment_created`
  broadcasts fire after commit; activity logging stays with the caller,
  which knows the actor.

  `assignment_attrs` may carry `"description"`, `"estimated_duration"`,
  `"estimated_duration_unit"`, the assignee fields, `"status"`,
  `"priority"`, `"position"`; `"project_uuid"` and `"task_uuid"` are set
  here. Returns `{:ok, %{task: task, assignment: assignment}}`,
  `{:error, :task | :assignment, changeset}` on validation failure, or
  `{:error, :project, :not_found}`.

  `checks: [%{"phase", "title"}]` (V33) gives the new row its conditions, none
  ticked, in the same transaction; a library task (not `ad_hoc`) keeps the
  same list as its defaults. `nil` or no option is "no conditions", a value
  that is not a list is refused: a list that is not valid is an `:assignment`
  changeset error and nothing is written. A condition the system answers
  needs `system_rights?: true` (without the option, `false`), for the row
  and for the library task's defaults alike.

  A row made `in_progress` or `done` with conditions not ticked is refused
  too — `{:error, :assignment, {:refused, reasons}}`, nothing written — and
  where the strict order acts the row is made at most `todo`, as for
  `create_assignment/2`.
  """
  @spec create_task_with_assignment(uuid(), map(), map(), keyword()) ::
          {:ok, %{task: Task.t(), assignment: Assignment.t()}}
          | {:error, :task | :assignment, Ecto.Changeset.t() | {:refused, [Gate.reason()]}}
          | {:error, :project, :not_found}
  def create_task_with_assignment(
        project_uuid,
        task_attrs,
        assignment_attrs \\ %{},
        opts \\ []
      )
      when is_binary(project_uuid) and is_map(task_attrs) and is_map(assignment_attrs) do
    result =
      repo().transaction(fn ->
        # Serialises concurrent adds to ONE project (and only that one):
        # the bottom position is read inside the lock, so no two adds can
        # land on the same number. `next_assignment_position/1` is an
        # unlocked max() everywhere else — good enough for a form page,
        # not for a composer built to be hammered.
        # `FOR NO KEY UPDATE`, not `FOR UPDATE`: the numbering trigger of an
        # insert elsewhere in this project takes the counter, then its foreign
        # key asks this row FOR KEY SHARE — which `FOR UPDATE` blocks, and the
        # two deadlocked. Lockers still exclude each other.
        case repo().one(
               from(p in Project, where: p.uuid == ^project_uuid, lock: "FOR NO KEY UPDATE")
             ) do
          nil ->
            repo().rollback({:project, :not_found})

          %Project{} ->
            insert_task_then_assignment(
              project_uuid,
              task_attrs,
              assignment_attrs,
              given_checks(opts),
              Keyword.get(opts, :system_rights?, false)
            )
        end
      end)

    case result do
      {:ok, %{task: task, assignment: assignment} = created} ->
        # Whoever it is assigned to can open the project (Max, 2026-11-19).
        Members.admit_assignees(assignment, [], opts)
        ProjectsPubSub.broadcast_task(:task_created, %{uuid: task.uuid, title: task.title})

        ProjectsPubSub.broadcast_assignment(:assignment_created, %{
          uuid: assignment.uuid,
          project_uuid: assignment.project_uuid
        })

        {:ok, created}

      {:error, {step, reason}} ->
        {:error, step, reason}
    end
  end

  # The locked half of `create_task_with_assignment/3`. Either insert
  # failing rolls the transaction back with `{step, changeset}`, so the
  # bare `{:ok, _} =` matches never see an error tuple.
  defp insert_task_then_assignment(project_uuid, task_attrs, assignment_attrs, checks, rights?) do
    with {:error, reason} <- Checks.normalize(checks, system_rights?: rights?) do
      # Built from what the form sent, so the form keeps what was typed; the
      # errors of the fields only the insert can fill (the task) are not its.
      shown =
        %Assignment{}
        |> Assignment.changeset(
          assignment_attrs
          |> stringify_keys()
          |> Map.put("project_uuid", project_uuid)
        )
        |> Map.put(:errors, [])

      repo().rollback({:assignment, checks_error(shown, reason)})
    end

    task_attrs =
      task_attrs
      |> stringify_keys()
      |> put_library_checks(checks)
      |> put_default_position(&next_task_position/0)

    {:ok, task} =
      insert_or_rollback(:task, Task.changeset(%Task{}, task_attrs, system_rights?: rights?))

    assignment_attrs =
      assignment_attrs
      |> stringify_keys()
      |> Map.put("project_uuid", project_uuid)
      |> Map.put("task_uuid", task.uuid)
      |> put_default_position(fn -> next_assignment_position(project_uuid) end)
      |> hold_back_status(project_uuid)

    {:ok, assignment} =
      insert_or_rollback(:assignment, Assignment.changeset(%Assignment{}, assignment_attrs))

    # Validated above, so this cannot refuse.
    :ok = Checks.insert_defaults(checks, assignment.uuid, system_rights?: rights?)

    with {:error, refused} <- check_new_row(assignment, checks),
         do: repo().rollback({:assignment, refused})

    %{task: task, assignment: assignment}
  end

  # A library task keeps the conditions of the row it was made with as its
  # defaults; a one-off task (it exists for its one row) does not.
  defp put_library_checks(task_attrs, []), do: task_attrs

  defp put_library_checks(task_attrs, checks) do
    case Ecto.Type.cast(:boolean, Map.get(task_attrs, "ad_hoc")) do
      {:ok, true} -> task_attrs
      _ -> Map.put(task_attrs, "checks", checks)
    end
  end

  defp insert_or_rollback(step, changeset) do
    case repo().insert(changeset) do
      {:ok, record} -> {:ok, record}
      {:error, cs} -> repo().rollback({step, cs})
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  @doc """
  Adds a **one-off** task by title (`ad_hoc: true`, so it never shows in
  the library) into `project_uuid` at the bottom of the plan — the
  by-title shortcut over `create_task_with_assignment/3` for hosts and
  scripts (the add-task sheet builds the full attrs itself). Trims the
  title; a blank one is a `:task` changeset error like any other
  validation failure. Broadcasts after commit, logs nothing — see
  `create_task_with_assignment/3`.

  The title is ALL it sets. The assignment takes the schema's own defaults
  (`status: "todo"`, `priority: "normal"`, `progress_pct: 0`) plus the
  computed bottom position — no assignee, no estimate, and nothing read
  off the project. `opts` is accepted for call compatibility and ignored;
  a caller that needs any of the above wants
  `create_task_with_assignment/3` directly.
  """
  @spec quick_add_assignment(uuid(), String.t(), keyword()) ::
          {:ok, %{task: Task.t(), assignment: Assignment.t()}}
          | {:error, :task | :assignment, Ecto.Changeset.t()}
          | {:error, :project, :not_found}
  def quick_add_assignment(project_uuid, title, _opts \\ []) when is_binary(title) do
    create_task_with_assignment(
      project_uuid,
      %{"title" => String.trim(title), "ad_hoc" => true},
      %{}
    )
  end

  @max_parent_depth 8

  @doc """
  The ancestors of a sub-project, ROOT FIRST — the projects whose plans
  embed it, walking up through the linking assignments
  (`child_project_uuid`, unique per child, so a project has at most one
  parent). A top-level project has none. Used for the admin header's
  breadcrumb trail (`Projects / Parent / Child`).

  Bounded to #{@max_parent_depth} hops: the linking guards keep the
  parent graph acyclic, but a walk over persisted data should never be
  able to spin regardless.
  """
  @spec parent_chain(uuid()) :: [Project.t()]
  def parent_chain(project_uuid) when is_binary(project_uuid) do
    do_parent_chain(project_uuid, [], @max_parent_depth)
  end

  @doc """
  One or more projects and their descendants, roots first — bounded to
  #{@max_parent_depth} levels like `parent_chain/1`, so a walk over
  persisted data can never spin.
  """
  @spec subtree_uuids(uuid() | [uuid()]) :: [uuid()]
  def subtree_uuids(project_uuid) when is_binary(project_uuid) do
    subtree_uuids([project_uuid])
  end

  def subtree_uuids(project_uuids) when is_list(project_uuids) do
    do_subtree(Enum.uniq(project_uuids), [], @max_parent_depth)
  end

  @doc """
  The parent of each of `project_uuids` and of every project above them:
  `%{project_uuid => parent_uuid | nil}`, one read per level (bounded like
  `parent_chain/1`), so a set of sub-projects costs the depth of the tree in
  reads, never one walk per project.
  """
  @spec parent_map([uuid()]) :: %{uuid() => uuid() | nil}
  def parent_map(project_uuids) when is_list(project_uuids),
    do:
      do_parent_map(
        project_uuids |> Enum.filter(&is_binary/1) |> Enum.uniq(),
        %{},
        @max_parent_depth
      )

  @doc """
  Each of `project_uuids` with the projects above it, nearest first:
  `%{project_uuid => [project | above]}`; one that is not found is absent.
  The reads grow with the depth of the tree, as `parent_map/1`'s.
  """
  @spec lines([uuid()]) :: %{uuid() => [Project.t()]}
  def lines([]), do: %{}

  def lines(project_uuids) when is_list(project_uuids) do
    parents = parent_map(project_uuids)

    projects =
      from(p in Project, where: p.uuid in ^Map.keys(parents))
      |> repo().all()
      |> Map.new(&{&1.uuid, &1})

    for uuid <- project_uuids,
        line = line_of(uuid, parents, projects, []),
        line != [],
        into: %{} do
      {uuid, line}
    end
  end

  # `seen` ends a stored loop.
  defp line_of(uuid, parents, projects, seen) do
    case projects do
      %{^uuid => project} ->
        if uuid in seen,
          do: [],
          else: [project | line_of(parents[uuid], parents, projects, [uuid | seen])]

      _ ->
        []
    end
  end

  defp do_parent_map([], acc, _hops), do: acc
  defp do_parent_map(level, acc, 0), do: Enum.reduce(level, acc, &Map.put_new(&2, &1, nil))

  defp do_parent_map(level, acc, hops) do
    parents =
      repo().all(
        from(a in Assignment,
          where: a.child_project_uuid in ^level,
          select: {a.child_project_uuid, a.project_uuid}
        )
      )
      |> Map.new()

    acc = Enum.reduce(level, acc, &Map.put(&2, &1, parents[&1]))

    next =
      parents |> Map.values() |> Enum.uniq() |> Enum.reject(&Map.has_key?(acc, &1))

    do_parent_map(next, acc, hops - 1)
  end

  defp do_subtree([], acc, _hops), do: Enum.reverse(acc)
  defp do_subtree(level, acc, 0), do: Enum.reverse(Enum.reverse(level) ++ acc)

  defp do_subtree(level, acc, hops) do
    children =
      repo().all(
        from(a in Assignment,
          where: a.project_uuid in ^level and not is_nil(a.child_project_uuid),
          select: a.child_project_uuid
        )
      )
      |> Enum.reject(&(&1 in acc or &1 in level))

    do_subtree(children, Enum.reverse(level) ++ acc, hops - 1)
  end

  @doc "Projects visible through membership or inheritance, stopping at every template."
  @spec visible_project_uuids(uuid(), term()) :: [uuid()]
  def visible_project_uuids(user_uuid, reach \\ nil)

  def visible_project_uuids(user_uuid, reach) when is_binary(user_uuid) do
    user_uuid
    |> PhoenixKitProjects.Members.accessible_project_uuids(reach)
    |> viewable_subtrees_uuids()
  end

  @doc """
  What a viewer of `project_uuids` may read through them: those projects and
  every sub-project nested under them, never a template and never anything
  under one — the same rule as `Authz`'s inherited `:view`, which stops at a
  template ancestor. Every list, count and mention check that asks "what
  can this person open" goes through here, so none of them can offer a
  project whose page refuses the viewer (zai, 2026-11-25). One read per
  level.
  """
  @spec viewable_subtrees_uuids([uuid()]) :: [uuid()]
  def viewable_subtrees_uuids([]), do: []

  def viewable_subtrees_uuids(project_uuids) when is_list(project_uuids) do
    roots =
      repo().all(
        from(p in Project,
          where: p.uuid in ^Enum.uniq(project_uuids) and p.is_template == false,
          select: p.uuid
        )
      )

    do_viewable_subtree(roots, [], @max_parent_depth)
  end

  defp do_viewable_subtree([], acc, _hops), do: Enum.reverse(acc)
  defp do_viewable_subtree(level, acc, 0), do: Enum.reverse(Enum.reverse(level) ++ acc)

  defp do_viewable_subtree(level, acc, hops) do
    children =
      repo().all(
        from(a in Assignment,
          join: p in Project,
          on: p.uuid == a.child_project_uuid,
          where: a.project_uuid in ^level and p.is_template == false,
          select: p.uuid
        )
      )
      |> Enum.reject(&(&1 in acc or &1 in level))

    do_viewable_subtree(children, Enum.reverse(level) ++ acc, hops - 1)
  end

  @doc "The sub-projects embedded directly in a project, in plan order."
  @spec child_projects(uuid()) :: [Project.t()]
  def child_projects(project_uuid) when is_binary(project_uuid) do
    repo().all(
      from(a in Assignment,
        join: p in Project,
        on: p.uuid == a.child_project_uuid,
        where: a.project_uuid == ^project_uuid,
        order_by: [asc: a.position, asc: a.inserted_at],
        select: p
      )
    )
  end

  defp do_parent_chain(_uuid, acc, 0), do: acc

  defp do_parent_chain(uuid, acc, hops) do
    parent =
      repo().one(
        from(a in Assignment,
          join: p in Project,
          on: p.uuid == a.project_uuid,
          where: a.child_project_uuid == ^uuid,
          select: p,
          limit: 1
        )
      )

    case parent do
      nil -> acc
      %Project{} = p -> do_parent_chain(p.uuid, [p | acc], hops - 1)
    end
  end

  @doc """
  Adds a **sub-project** to `parent_project_uuid`: creates a fresh child
  project (named via `child_attrs`) and links it into the parent's timeline as
  an assignment whose `child_project_uuid` points at the new child. The child
  starts empty (immediate-start); add its own tasks by opening it. The linking
  assignment behaves like any task — drag, dependencies — and its
  status/progress/hours roll up from the child (see `child_project_rollup/1`).

  The child **inherits the parent's `is_template` flag**: a sub-project added to
  a template is itself a sub-template, and `create_project_from_template/2`
  deep-clones the whole sub-template subtree into real child projects when the
  parent template is instantiated.

  Both inserts run in one transaction. Returns
  `{:ok, %{child_project: Project.t(), assignment: Assignment.t()}}`.

  Inline-only creation makes a cycle structurally impossible (the child is
  brand-new and can't already be an ancestor), so no cycle guard runs here. A
  future "link existing project as a sub-project" path MUST add an ancestor
  check before assigning `child_project_uuid`.

  `actor_uuid:` — who creates it. They get the owner seat on the new
  project, as `create_project/2` gives the creator of any project; without
  it the person who made a sub-project held no role on it and its own Open
  link answered "Project not found" (kimi).
  """
  @spec create_subproject(uuid(), map(), keyword()) ::
          {:ok, %{child_project: Project.t(), assignment: Assignment.t()}}
          | {:error, :parent_not_found | :too_deep | Ecto.Changeset.t()}
  def create_subproject(parent_project_uuid, child_attrs, opts \\ []) do
    case get_project(parent_project_uuid) do
      nil ->
        {:error, :parent_not_found}

      parent ->
        if room_for_subproject?(parent),
          do: do_create_subproject(parent, child_attrs, opts),
          else: {:error, :too_deep}
    end
  end

  defp do_create_subproject(%Project{} = parent, child_attrs, opts) do
    parent_project_uuid = parent.uuid

    # The child copies the parent's completion mode unless told otherwise:
    # a copy, so changing the parent later never flips live children. The
    # default (`auto`) is the absence of the key, so nothing is written for
    # it — a clone's settings stay exactly what the template held.
    settings =
      case {Map.get(child_attrs, "settings", %{}), Project.completion(parent)} do
        {%{"completion" => _} = given, _} -> given
        {given, "manual"} -> Map.put(given, "completion", "manual")
        {given, _} -> given
      end

    attrs =
      child_attrs
      |> Map.merge(%{
        "is_template" => to_string(parent.is_template),
        "start_mode" => "immediate",
        "settings" => settings
      })

    repo().transaction(fn ->
      # Under the link lock `move_project/2` and `link_subproject/2` take,
      # the room checked again: checked only before, a move deepening the
      # parent meanwhile let the child land past the depth the tree reads
      # walk (codex).
      lock_subproject_links()
      unless room_for_subproject?(parent), do: repo().rollback(:too_deep)

      child =
        case create_project(attrs, Keyword.take(opts, [:actor_uuid])) do
          {:ok, c} -> c
          {:error, cs} -> repo().rollback(cs)
        end

      link_attrs =
        child.uuid
        |> child_project_rollup()
        |> Map.merge(%{
          project_uuid: parent_project_uuid,
          child_project_uuid: child.uuid,
          position: next_assignment_position(parent_project_uuid)
        })

      link =
        case %Assignment{} |> Assignment.subproject_changeset(link_attrs) |> repo().insert() do
          {:ok, a} -> a
          {:error, cs} -> repo().rollback(cs)
        end

      %{child_project: child, assignment: link}
    end)
    |> case do
      {:ok, %{assignment: link} = result} ->
        ProjectsPubSub.broadcast_assignment(:assignment_created, %{
          uuid: link.uuid,
          project_uuid: link.project_uuid
        })

        # The child was made inside the transaction, where an ongoing one
        # could not be started (`start_ongoing/1`).
        {:ok, child} = start_ongoing({:ok, result.child_project})
        {:ok, %{result | child_project: child}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Links an **existing** standalone project into `parent_project_uuid` as a
  sub-project (V127) — the "nest this project" path, alongside the create-new
  `create_subproject/2`. The child keeps its whole subtree, and drops off the
  top-level list once linked.

  Guards: the child must exist, not be the parent, match the parent's
  `is_template`, not be archived, not already be a sub-project (the
  single-parent unique index), and not be an **ancestor** of the parent
  (which would create a cycle). Errors: `:not_found`, `:self_link`,
  `:kind_mismatch`, `:archived`, `:already_subproject`, `:would_create_cycle`.
  """
  @spec link_subproject(uuid(), uuid()) ::
          {:ok, %{child_project: Project.t(), assignment: Assignment.t()}}
          | {:error,
             :not_found
             | :self_link
             | :kind_mismatch
             | :archived
             | :already_subproject
             | :would_create_cycle
             | :too_deep
             | Ecto.Changeset.t()}
  # Arbitrary fixed key for the transaction-scoped advisory lock that serializes
  # sub-project links. Global (links are rare admin actions), so two reciprocal
  # links can't interleave their ancestor checks.
  @subproject_link_lock 8_126_126

  def link_subproject(parent_project_uuid, child_project_uuid) do
    repo().transaction(fn ->
      # Without this lock, concurrent `A → B` and `B → A` links each pass the
      # ancestor check (neither is yet the other's ancestor) and both insert,
      # creating a cycle. The advisory lock serializes link operations so the
      # second sees the first's committed row.
      repo().query!("SELECT pg_advisory_xact_lock($1)", [@subproject_link_lock])

      with {:ok, parent} <- fetch_project(parent_project_uuid),
           {:ok, child} <- fetch_project(child_project_uuid),
           :ok <- validate_link(parent, child),
           {:ok, result} <- do_link_subproject(parent, child) do
        result
      else
        {:error, reason} -> repo().rollback(reason)
      end
    end)
    |> case do
      {:ok, %{assignment: link} = result} ->
        # Broadcast + roll up AFTER the transaction commits — a rollback (cycle
        # guard, unique-index race) must not leak an `:assignment_created` for a
        # link that never persisted. `recompute_project_completion/1` runs its
        # own transaction over the committed state.
        ProjectsPubSub.broadcast_assignment(:assignment_created, %{
          uuid: link.uuid,
          project_uuid: link.project_uuid
        })

        recompute_project_completion(link.project_uuid)
        {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_project(uuid) do
    case get_project(uuid) do
      nil -> {:error, :not_found}
      project -> {:ok, project}
    end
  end

  defp validate_link(%Project{uuid: same}, %Project{uuid: same}), do: {:error, :self_link}

  defp validate_link(%Project{} = parent, %Project{} = child) do
    cond do
      parent.is_template != child.is_template -> {:error, :kind_mismatch}
      # The picker never offers an archived project; a forged submit must
      # not nest one either.
      not is_nil(child.archived_at) -> {:error, :archived}
      child.uuid in project_ancestor_uuids(parent.uuid) -> {:error, :would_create_cycle}
      too_deep?(parent, child) -> {:error, :too_deep}
      true -> :ok
    end
  end

  # `parent_chain/1` and `subtree_uuids/1` walk #{@max_parent_depth} levels: a
  # project nested deeper than that falls out of its root's reach (an API
  # key, the crumbs, the hours of the tree). So the deepest project under
  # `child` must still be within that many steps of the root once `child`
  # hangs under `parent`.
  defp too_deep?(%Project{} = parent, %Project{} = child) do
    above = length(project_ancestor_uuids(parent.uuid)) + 1
    above + levels_below([child.uuid], 0) > @max_parent_depth
  end

  @doc """
  May a NEW sub-project (nothing under it yet) go under `parent`? The same
  limit as linking an existing one (`link_subproject/2`'s `:too_deep`): a
  project nested deeper than `parent_chain/1` walks falls out of its root's
  reach. Asked by `create_subproject/2` and the task-to-sub-project
  conversion.
  """
  @spec room_for_subproject?(Project.t()) :: boolean()
  def room_for_subproject?(%Project{} = parent),
    do: length(project_ancestor_uuids(parent.uuid)) + 1 <= @max_parent_depth

  defp levels_below(_level, depth) when depth > @max_parent_depth, do: depth

  defp levels_below(level, depth) do
    case repo().all(
           from(a in Assignment,
             where: a.project_uuid in ^level and not is_nil(a.child_project_uuid),
             select: a.child_project_uuid
           )
         ) do
      [] -> depth
      children -> levels_below(children, depth + 1)
    end
  end

  defp do_link_subproject(parent, child) do
    link_attrs =
      child.uuid
      |> child_project_rollup()
      |> Map.merge(%{
        project_uuid: parent.uuid,
        child_project_uuid: child.uuid,
        position: next_assignment_position(parent.uuid)
      })

    case %Assignment{} |> Assignment.subproject_changeset(link_attrs) |> repo().insert() do
      {:ok, link} ->
        # Broadcast + recompute happen in `link_subproject/2` after the
        # transaction commits (see the `|> case` there) — never inside the tx.
        {:ok, %{child_project: child, assignment: link}}

      {:error, %Ecto.Changeset{} = cs} ->
        # The partial-unique index on `child_project_uuid` means "already a
        # sub-project of someone".
        if Enum.any?(cs.errors, fn {field, _} -> field == :child_project_uuid end) do
          {:error, :already_subproject}
        else
          {:error, cs}
        end
    end
  end

  @doc """
  Inserts a copy of the root template `template_uuid` into `parent_project_uuid`
  as a block: the copy is a sub-project of the target (a sub-template in a
  template, a project in a project) and its row is the last one of the
  target's top level, with no dependencies. The template itself stays where
  it is.

  The copy is the clone's (`create_project_from_template/3`): the rows
  waiting, their dependencies and their conditions without ticks, the nested
  blocks too. What differs is the block's own: `settings` of every level are
  cut down to how the block works (`features`, `completion`, `outline`,
  `use_status_translations`) — who may see or do what, and how it looks, are
  a new sub-project's defaults —; the target's manual completion is taken
  when the template has none; the template's extensions stay with it; and
  `actor_uuid:` becomes the owner of every project of the copy when it is in
  a project (a template has no members).

  Answers `{:ok, %{child_project: copy, assignment: link}}` or
  `{:error, reason}`: `:parent_not_found`, `:parent_archived`,
  `:template_not_found`, `:not_root_template` (not a template, or somebody's
  sub-template), `:template_archived`, `:self` (a template into itself or
  into its own tree), `:too_deep`, `:subprojects_off`,
  `:missing_child_project` (the template changed meanwhile) or a changeset.
  Nothing is written on an error. Rights are the caller's, as for
  `create_subproject/3`.
  """
  @spec insert_template_copy(uuid() | String.t(), uuid() | String.t(), keyword()) ::
          {:ok, %{child_project: Project.t(), assignment: Assignment.t()}}
          | {:error,
             :parent_not_found
             | :parent_archived
             | :template_not_found
             | :not_root_template
             | :template_archived
             | :self
             | :too_deep
             | :subprojects_off
             | :missing_child_project
             | Ecto.Changeset.t()}
  def insert_template_copy(parent_project_uuid, template_uuid, opts \\ []) do
    # The link lock first, then the target's row (the order every taker
    # keeps). The template is not locked: changed meanwhile, the copy ends
    # in `:missing_child_project` or a changeset.
    result =
      with_subproject_links_lock(fn ->
        case copy_block_in_lock(parent_project_uuid, template_uuid, opts) do
          {:ok, done} -> done
          {:error, reason} -> repo().rollback(reason)
        end
      end)

    with {:ok, {copy, link, template}} <- result do
      for uuid <- subtree_uuids(copy.uuid), do: admit_project_assignees(uuid, opts)

      # Made inside the transaction, where an ongoing copy cannot be started
      # (`start_ongoing/1`); the blocks nested in it are not, as in the clone.
      {:ok, copy} = start_ongoing({:ok, copy})

      # The copy's root is a new project, as `create_subproject/3`'s child is;
      # the levels inside it are told by it, as a clone's are.
      ProjectsPubSub.broadcast_project(:project_created, project_payload(copy))

      ProjectsPubSub.broadcast_assignment(:assignment_created, %{
        uuid: link.uuid,
        project_uuid: link.project_uuid
      })

      recompute_project_completion(link.project_uuid)
      log_block_inserted(link, copy, template, opts)

      {:ok, %{child_project: copy, assignment: link}}
    end
  end

  defp copy_block_in_lock(parent_project_uuid, template_uuid, opts) do
    with {:ok, parent} <- lock_block_target(parent_project_uuid),
         {:ok, template} <- fetch_block_source(template_uuid),
         :ok <- block_not_into_itself(parent, template),
         :ok <- block_has_room(parent, template),
         :ok <- block_subprojects_on(parent) do
      {:ok, copy_block(parent, template, opts)}
    end
  end

  defp lock_block_target(project_uuid) do
    with %Project{uuid: uuid} <- get_project(project_uuid),
         %Project{} = parent <-
           repo().one(from(p in Project, where: p.uuid == ^uuid, lock: "FOR NO KEY UPDATE")) do
      if is_nil(parent.archived_at), do: {:ok, parent}, else: {:error, :parent_archived}
    else
      _ -> {:error, :parent_not_found}
    end
  end

  # Somebody's sub-template is a block, not a template of the library: told
  # first, an archived one too.
  defp fetch_block_source(template_uuid) do
    case get_project(template_uuid) do
      nil ->
        {:error, :template_not_found}

      %Project{} = template ->
        cond do
          not template.is_template or sub_project?(template) -> {:error, :not_root_template}
          template.archived_at -> {:error, :template_archived}
          true -> {:ok, template}
        end
    end
  end

  defp sub_project?(%Project{uuid: uuid}),
    do: repo().exists?(from(a in Assignment, where: a.child_project_uuid == ^uuid))

  # Only a template can meet its own tree: a project's tree holds no templates.
  defp block_not_into_itself(%Project{is_template: true} = parent, template) do
    if template.uuid in [parent.uuid | project_ancestor_uuids(parent.uuid)],
      do: {:error, :self},
      else: :ok
  end

  defp block_not_into_itself(_parent, _template), do: :ok

  defp block_has_room(parent, template),
    do: if(too_deep?(parent, template), do: {:error, :too_deep}, else: :ok)

  defp block_subprojects_on(parent) do
    if PhoenixKitProjects.Features.on?(parent, "subprojects"),
      do: :ok,
      else: {:error, :subprojects_off}
  end

  defp copy_block(%Project{} = parent, %Project{} = template, opts) do
    clone_opts = [
      actor_uuid: Keyword.get(opts, :actor_uuid),
      settings: :block,
      strict: PhoenixKitProjects.Order.enabled?(parent.uuid)
    ]

    overrides = %{
      "is_template" => to_string(parent.is_template),
      "start_mode" => "immediate",
      "settings" => block_root_settings(parent, template)
    }

    copy = deep_clone_project_in_tx(template, overrides, clone_opts)

    link_attrs =
      copy.uuid
      |> child_project_rollup()
      |> Map.merge(%{
        project_uuid: parent.uuid,
        child_project_uuid: copy.uuid,
        position: next_assignment_position(parent.uuid)
      })

    link =
      case %Assignment{} |> Assignment.subproject_changeset(link_attrs) |> repo().insert() do
        {:ok, link} -> link
        {:error, cs} -> repo().rollback(cs)
      end

    {copy, link, template}
  end

  # The copy ends as its target does unless the template says how: ongoing
  # work stays ongoing (as `do_create_subproject/3`'s child).
  defp block_root_settings(parent, template) do
    settings = block_settings(template.settings)

    if Project.completion(parent) == "manual" and not Map.has_key?(settings, "completion"),
      do: Map.put(settings, "completion", "manual"),
      else: settings
  end

  # After the commit, so a rolled-back copy leaves no line. `tell: false`: a
  # block tells nobody (as `log_link`).
  defp log_block_inserted(link, copy, template, opts) do
    PhoenixKitProjects.Activity.log("projects.block_inserted",
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "assignment",
      resource_uuid: link.uuid,
      tell: false,
      metadata: %{
        "task" => copy.name,
        "project_uuid" => link.project_uuid,
        "template_uuid" => template.uuid,
        "template_name" => template.name,
        "child_project_uuid" => copy.uuid
      }
    )

    :ok
  end

  @doc """
  Projects eligible to be linked as a sub-project of `parent` (V127): standalone
  (not already a sub-project), same `is_template`, not archived, not the parent,
  and not one of the parent's ancestors (cycle-safe). Ordered by name for a
  picker.

  With a `scope`, only the projects that scope may see (`list_projects_for/2`'s
  rule: everything for a site admin, otherwise membership or a group grant).
  A picker that lists private titles has already leaked them, and nesting a
  project you cannot open would bring it under one you can. `:all` (the
  default) is the unfiltered set, for callers that are not a viewer.
  Templates are a shared library with no membership, so nesting one
  template under another is not narrowed.
  """
  @spec available_projects_to_link(Project.t(), term()) :: [Project.t()]
  def available_projects_to_link(%Project{} = parent, scope \\ :all) do
    parent
    |> link_candidates(scope)
    |> order_by([p], asc: p.name, asc: p.uuid)
    |> repo().all()
  end

  @doc """
  The one project `available_projects_to_link/2` would offer with this
  uuid, or nil — the same rule, asked for one row (a save re-checks the
  pick without listing every candidate).
  """
  @spec linkable_project(Project.t(), term(), term()) :: Project.t() | nil
  def linkable_project(%Project{} = parent, scope, uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} ->
        parent |> link_candidates(scope) |> where([p], p.uuid == ^uuid) |> repo().one()

      :error ->
        nil
    end
  end

  defp link_candidates(parent, scope) do
    excluded = [parent.uuid | project_ancestor_uuids(parent.uuid)]

    Project
    |> where([p], p.is_template == ^parent.is_template and is_nil(p.archived_at))
    |> where([p], p.uuid not in ^excluded)
    |> exclude_subprojects()
    |> scope_link_candidates(if parent.is_template, do: :all, else: scope)
  end

  defp scope_link_candidates(query, :all), do: query

  defp scope_link_candidates(query, scope) do
    cond do
      PhoenixKitProjects.Authz.admin_all?(scope) ->
        query

      user_uuid = PhoenixKitProjects.Authz.subject_user_uuid_of(scope) ->
        maybe_scope_to_viewer(query, user_uuid)

      true ->
        from(p in query, where: false)
    end
  end

  @doc """
  Detaches a sub-project from its parent (V127) — the non-destructive inverse of
  the cascade in `delete_assignment/1`. Deletes **only the linking assignment**,
  leaving the child project + its whole subtree intact; it becomes a standalone
  top-level project again. Recomputes the former parent (one fewer rolled-up
  item). The strict order's chain is kept, as `delete_assignment/1` keeps it.
  """
  @spec detach_subproject(Assignment.t()) :: {:ok, Assignment.t()} | {:error, term()}
  def detach_subproject(%Assignment{child_project_uuid: child_uuid} = link)
      when is_binary(child_uuid) do
    held = PhoenixKitProjects.Handoffs.held_up(link.project_uuid)

    with {:ok, deleted} <- with_subproject_links_lock(fn -> detach_in_lock(link) end) do
      ProjectsPubSub.broadcast_assignment(:assignment_deleted, %{
        uuid: deleted.uuid,
        project_uuid: deleted.project_uuid
      })

      recompute_project_completion(deleted.project_uuid)
      PhoenixKitProjects.Handoffs.let_go(deleted.project_uuid, held)

      # The child is standalone again — nudge any project list to refresh.
      case get_project(child_uuid) do
        nil -> :ok
        child -> ProjectsPubSub.broadcast_project(:project_updated, project_payload(child))
      end

      {:ok, deleted}
    end
  end

  defp detach_in_lock(link) do
    bridge_dependencies(link.project_uuid, [link.uuid])

    case repo().delete(link) do
      {:ok, deleted} -> deleted
      {:error, cs} -> repo().rollback(cs)
    end
  end

  @doc """
  The assignment that embeds `project_uuid` in its parent's plan, or `nil`
  for a top-level project. A project has at most one (the partial unique
  index on `child_project_uuid`).
  """
  @spec subproject_link(uuid()) :: Assignment.t() | nil
  def subproject_link(project_uuid) when is_binary(project_uuid) do
    repo().one(from(a in Assignment, where: a.child_project_uuid == ^project_uuid, limit: 1))
  end

  @doc """
  Moves a project to another place in the tree: `:top` makes it a
  top-level project (what `detach_subproject/1` does from the parent's
  side), a project uuid nests it under that project — whether it was
  top-level or another project's sub-project before. The project keeps its
  tasks, its own sub-projects, members, keys and ledger; only the row that
  embeds it in a parent's plan is removed and (for a new parent) written
  again at the end of that parent's list. The strict order's chain in the old
  parent is kept, as `delete_assignment/1` keeps it.

  One transaction under the same advisory lock as `link_subproject/2`, so a
  move can never leave the project with two parents or lose it between
  them, and two crossing moves cannot close a cycle.

  Returns `{:ok, %{project: p, from: old_parent | nil, to: new_parent | nil}}`.
  Errors: `:not_found`, `:already_there` (the target is where it already
  is), and `link_subproject/2`'s `:self_link`, `:kind_mismatch`,
  `:archived`, `:would_create_cycle`.
  """
  @spec move_project(uuid(), :top | uuid()) ::
          {:ok, %{project: Project.t(), from: Project.t() | nil, to: Project.t() | nil}}
          | {:error, atom() | Ecto.Changeset.t()}
  def move_project(project_uuid, target) when is_binary(project_uuid) do
    was_in =
      repo().one(
        from(a in Assignment,
          where: a.child_project_uuid == ^project_uuid,
          select: a.project_uuid
        )
      )

    held = PhoenixKitProjects.Handoffs.held_up(was_in)

    repo().transaction(fn ->
      repo().query!("SELECT pg_advisory_xact_lock($1)", [@subproject_link_lock])

      with {:ok, project} <- fetch_project(project_uuid),
           link = subproject_link(project_uuid),
           {:ok, to} <- move_target(target, project, link),
           :ok <- drop_link(link),
           {:ok, new_link} <- place_under(to, project) do
        from = link && get_project(link.project_uuid)
        %{project: project, from: from, to: to, old_link: link, new_link: new_link}
      else
        {:error, reason} -> repo().rollback(reason)
      end
    end)
    |> case do
      {:ok, %{old_link: old_link, new_link: new_link} = result} ->
        after_move(result.project, old_link, new_link)
        # What waited on it there.
        if was_in, do: PhoenixKitProjects.Handoffs.let_go(was_in, held)
        {:ok, Map.drop(result, [:old_link, :new_link])}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp move_target(:top, _project, nil), do: {:error, :already_there}
  defp move_target(:top, _project, _link), do: {:ok, nil}

  defp move_target(parent_uuid, _project, %Assignment{project_uuid: parent_uuid}),
    do: {:error, :already_there}

  defp move_target(parent_uuid, project, _link) when is_binary(parent_uuid) do
    with {:ok, parent} <- fetch_project(parent_uuid),
         :ok <- validate_link(parent, project) do
      {:ok, parent}
    end
  end

  defp move_target(_target, _project, _link), do: {:error, :not_found}

  defp drop_link(nil), do: :ok

  # `stale_error_field`: a delete that got there first (it does not take the
  # link lock) is a refusal, not a raise.
  defp drop_link(%Assignment{} = link) do
    bridge_dependencies(link.project_uuid, [link.uuid])

    case repo().delete(link, stale_error_field: :uuid) do
      {:ok, _} -> :ok
      {:error, cs} -> {:error, cs}
    end
  end

  defp place_under(nil, _project), do: {:ok, nil}

  defp place_under(%Project{} = parent, %Project{} = project) do
    with {:ok, %{assignment: link}} <- do_link_subproject(parent, project), do: {:ok, link}
  end

  # Broadcasts and rollups run on the committed state, like
  # `link_subproject/2` and `detach_subproject/1`: the old parent has one row
  # fewer, the new one a row more, and every project list is nudged because
  # the project entered or left the top level.
  defp after_move(%Project{} = project, old_link, new_link) do
    if old_link do
      ProjectsPubSub.broadcast_assignment(:assignment_deleted, %{
        uuid: old_link.uuid,
        project_uuid: old_link.project_uuid
      })

      recompute_project_completion(old_link.project_uuid)
    end

    if new_link do
      ProjectsPubSub.broadcast_assignment(:assignment_created, %{
        uuid: new_link.uuid,
        project_uuid: new_link.project_uuid
      })

      recompute_project_completion(new_link.project_uuid)
    end

    ProjectsPubSub.broadcast_project(:project_updated, project_payload(project))
  end

  # Ancestor project uuids of `project_uuid`, walking up the linking-assignment
  # chain (parent of X = the project whose linking row embeds X). Order
  # unspecified; guards against a corrupt cycle by tracking visited uuids.
  defp project_ancestor_uuids(project_uuid), do: walk_ancestors(project_uuid, [])

  defp walk_ancestors(uuid, acc) do
    case repo().one(
           from(a in Assignment, where: a.child_project_uuid == ^uuid, select: a.project_uuid)
         ) do
      nil ->
        acc

      parent_uuid ->
        if parent_uuid in acc, do: acc, else: walk_ancestors(parent_uuid, [parent_uuid | acc])
    end
  end

  @doc """
  Next available `position` for a new assignment within the given
  project — one past the current per-project max, falling back to
  `1` on an empty project.
  """
  @spec next_assignment_position(uuid() | nil) :: integer()
  def next_assignment_position(nil), do: 1

  def next_assignment_position(project_uuid) do
    case repo().one(
           from(a in Assignment, where: a.project_uuid == ^project_uuid, select: max(a.position))
         ) do
      nil -> 1
      n -> n + 1
    end
  end

  @doc """
  Creates the root assignment AND any closure-pulled assignments in one
  serializable transaction, then wires `Dependency` rows according to
  the `TaskDependency` graph between the resulting assignments.

  Drives the assignment-form's "this task pulls in N more" UX: the user
  picks a task, the closure tree shows what'll be dragged in, the user
  optionally prunes nodes via `excluded_task_uuids`, and on save this
  function lands the kept set atomically.

  ## Parameters

    * `root_task_uuid` — the task the user explicitly picked.
    * `project_uuid` — target project.
    * `attrs` — the form's `assignment` params, used for the root
      assignment's description/duration/assignee/etc. overrides.
    * `opts`:
        - `:excluded_task_uuids` — `MapSet` of task uuids the user
          unticked in the closure tree. Excluded tasks are skipped, but
          their template-dep edges that touch *kept* tasks are still
          wired (so removing a leaf doesn't break upstream wiring).
          Defaults to `MapSet.new()`.
        - `:checks` — the conditions (V33) of the root assignment, as for
          `create_assignment/2`; without it the root takes its library
          task's, and pulled-in rows always take their own task's: both only
          where the project's `conditions` switch is on
          (`Checks.from_library/2`).

  Returns `{:ok, %{root: assignment, extras: [assignment, ...]}}` on
  success or `{:error, reason}` on failure. The transaction rolls back
  cleanly on any failure — partial closure inserts won't leak.

  Tasks already represented by an assignment in the project are
  *reused* (not duplicated) when wiring deps; a closure node whose
  task already has an assignment becomes a wiring target without
  triggering an insert.
  """
  @spec create_assignments_with_closure(uuid(), uuid(), map(), keyword()) ::
          {:ok, %{root: Assignment.t(), extras: [Assignment.t()]}}
          | {:error, term()}
  def create_assignments_with_closure(root_task_uuid, project_uuid, attrs, opts \\ []) do
    excluded = Keyword.get(opts, :excluded_task_uuids, MapSet.new())
    tree = task_closure(root_task_uuid, project_uuid)

    if is_nil(tree) do
      {:error, :task_not_found}
    else
      # One transaction for the rows and their edges; `add_dependency/3`'s
      # project lock is held until it commits.
      repo().transaction(fn ->
        do_create_assignments_with_closure(tree, project_uuid, attrs, excluded, opts)
      end)
      |> case do
        {:ok, %{root: root, extras: extras} = result} ->
          # Every per-row create/dep broadcast inside the serializable closure
          # transaction was suppressed (`broadcast: false`); emit the
          # `:assignment_created` events now the batch has committed, so a
          # rollback leaks nothing.
          for a <- [root | extras], not is_nil(a) do
            Members.admit_assignees(a, [], opts)

            ProjectsPubSub.broadcast_assignment(:assignment_created, %{
              uuid: a.uuid,
              project_uuid: a.project_uuid
            })
          end

          {:ok, result}

        {:error, _reason} = err ->
          err
      end
    end
  end

  defp do_create_assignments_with_closure(tree, project_uuid, attrs, excluded, opts) do
    closure_tasks = flatten_closure(tree)
    root_uuid = tree.task.uuid

    # Map task_uuid → assignment_uuid for ALL tasks in the closure that
    # already have an assignment in the project. Built up as we
    # insert; seeded with what already exists so wiring spans new +
    # pre-existing rows uniformly.
    existing_map = existing_task_assignment_map(project_uuid, Map.keys(closure_tasks))

    # Insertion order = post-order DFS of the kept subtree: deepest
    # leaves first, the user's pick (root) last. Each `create_*` call
    # auto-assigns `next_assignment_position(project_uuid)`, so the
    # row order on disk matches execution order — prerequisites land
    # at lower positions, the picked task at the highest.
    insertion_order = topological_insertion_order(tree, excluded)

    {root, extras_rev, final_map} =
      Enum.reduce(insertion_order, {nil, [], existing_map}, fn task_uuid,
                                                               {root_acc, extras_acc, map} ->
        cond do
          # Reuse: another assignment for this task already exists in
          # the project AND it isn't the user's explicit pick. Wiring
          # will reference the existing uuid; no insert.
          Map.has_key?(map, task_uuid) and task_uuid != root_uuid ->
            {root_acc, extras_acc, map}

          # Root: insert with the form's attrs (description, duration,
          # assignee, etc.). Always inserts even if a prior assignment
          # exists — the user's explicit pick is an "I want a new
          # assignment for this" action.
          task_uuid == root_uuid ->
            full_attrs =
              attrs
              |> Map.put("task_uuid", task_uuid)
              |> Map.put("project_uuid", project_uuid)

            # `broadcast: false` — created inside the serializable closure
            # transaction; `create_assignments_with_closure/4` emits the
            # `:assignment_created` events after commit.
            # The conditions (V33) go in `opts`, not in `attrs` — `cast` would
            # drop the key: the caller's own list, else the library task's.
            checks = checks_or_library(opts, tree.task, project_uuid)

            case create_assignment(full_attrs,
                   broadcast: false,
                   admit: false,
                   checks: checks,
                   system_rights?: Keyword.get(opts, :system_rights?, false)
                 ) do
              {:ok, a} -> {a, extras_acc, Map.put(map, task_uuid, a.uuid)}
              {:error, reason} -> repo().rollback(reason)
            end

          # Closure-pulled task: insert with template defaults.
          true ->
            case create_assignment_from_template(
                   task_uuid,
                   %{"project_uuid" => project_uuid, "status" => "waiting"},
                   broadcast: false,
                   admit: false
                 ) do
              {:ok, a} -> {root_acc, [a | extras_acc], Map.put(map, task_uuid, a.uuid)}
              {:error, reason} -> repo().rollback(reason)
            end
        end
      end)

    kept_out = begun_edges(existing_map, final_map)
    wire_closure_dependencies(tree, final_map, excluded, kept_out)

    %{root: root, extras: Enum.reverse(extras_rev)}
  end

  # Post-order DFS of the closure tree, returning a list of task
  # uuids in execution order: deepest leaves first, root last. Skips
  # excluded subtrees entirely (cascading model — an excluded
  # ancestor implies its descendants are also out, matching the
  # form's render-time cascade). Cycle nodes terminate without
  # contributing.
  #
  # `seen` only tracks tasks that contributed an insert (or skipped
  # because the user explicitly excluded them on every path). Skips
  # that come purely from an ancestor-exclusion are NOT recorded in
  # `seen`, so a diamond where the same descendant is reachable via
  # both an excluded and a non-excluded parent still emits the
  # descendant once when traversal reaches it via the non-excluded
  # branch.
  defp topological_insertion_order(tree, excluded) do
    {acc_rev, _seen} = do_topo(tree, excluded, false, MapSet.new(), [])
    Enum.reverse(acc_rev)
  end

  defp do_topo(%{cycle?: true}, _excluded, _ancestor_excluded?, seen, acc), do: {acc, seen}

  defp do_topo(%{task: task, children: children}, excluded, ancestor_excluded?, seen, acc) do
    cond do
      MapSet.member?(seen, task.uuid) ->
        {acc, seen}

      ancestor_excluded? ->
        # Pure ancestor-exclusion skip — don't poison `seen`, so a
        # sibling branch reaching this same task can still emit it.
        # Recurse with `ancestor_excluded?: true` so the cascade still
        # blocks inserts down this branch.
        Enum.reduce(children, {acc, seen}, fn child, {a, s} ->
          do_topo(child, excluded, true, s, a)
        end)

      MapSet.member?(excluded, task.uuid) ->
        # User explicitly excluded this task. Mark it `seen` so other
        # branches reaching the same task won't re-emit it, and
        # cascade the exclusion to descendants.
        seen = MapSet.put(seen, task.uuid)

        Enum.reduce(children, {acc, seen}, fn child, {a, s} ->
          do_topo(child, excluded, true, s, a)
        end)

      true ->
        seen = MapSet.put(seen, task.uuid)

        {acc, seen} =
          Enum.reduce(children, {acc, seen}, fn child, {a, s} ->
            do_topo(child, excluded, false, s, a)
          end)

        # Build the list in reverse; `topological_insertion_order/2`
        # reverses once at the end. Prepending stays O(1) per node;
        # an `acc ++ [_]` here would be O(n²) over the closure depth.
        {[task.uuid | acc], seen}
    end
  end

  defp existing_task_assignment_map(project_uuid, task_uuids) do
    from(a in Assignment,
      where: a.project_uuid == ^project_uuid and a.task_uuid in ^task_uuids,
      select: {a.task_uuid, a.uuid}
    )
    |> repo().all()
    |> Map.new()
  end

  # Walks the closure tree top-down adding `Dependency` rows for every
  # template edge whose endpoints both have an assignment in the
  # project (after excludes). Skipped pairs (one or both excluded /
  # missing) are silently dropped — the dep can't exist if either
  # side doesn't.
  # A row already begun or done never comes to wait on one this call adds
  # (`begun`, `added`), as `template_dep_dependents/1` has it.
  defp wire_closure_dependencies(
         %{task: parent, children: children, cycle?: cycle?},
         map,
         excluded,
         kept_out
       ) do
    if cycle? do
      :ok
    else
      Enum.each(children, fn child ->
        wire_child_dependency(parent, child, map, excluded, kept_out)
        wire_closure_dependencies(child, map, excluded, kept_out)
      end)
    end
  end

  defp begun_edges(existing_map, final_map) do
    existing = Map.values(existing_map)

    begun =
      from(a in Assignment,
        where: a.uuid in ^existing and a.status in ["in_progress", "done"],
        select: a.uuid
      )
      |> repo().all()

    %{begun: begun, added: Map.values(final_map) -- existing}
  end

  defp wire_child_dependency(parent, child, map, excluded, kept_out) do
    child_task_uuid = child.task.uuid

    # Skip the parent→child edge entirely when the child is a
    # cycle terminator. The child *is* an already-visited ancestor;
    # adding this edge would close the cycle in the project's
    # dependency graph and trigger `add_dependency/2`'s cycle guard,
    # rolling back the whole closure insert. The cycle node itself
    # didn't contribute an insert (per `do_topo/5`), so there's no
    # row to wire to anyway.
    if child.cycle? or
         MapSet.member?(excluded, parent.uuid) or
         MapSet.member?(excluded, child_task_uuid) do
      :ok
    else
      parent_assignment = Map.get(map, parent.uuid)
      child_assignment = Map.get(map, child_task_uuid)

      if parent_assignment in kept_out.begun and child_assignment in kept_out.added,
        do: :ok,
        else: wire_assignment_dependency(parent_assignment, child_assignment)
    end
  end

  defp wire_assignment_dependency(nil, _), do: :ok
  defp wire_assignment_dependency(_, nil), do: :ok

  defp wire_assignment_dependency(parent_assignment, child_assignment) do
    # An edge the walk reaches twice (a shared node under two parents, a
    # pair already in the project) is skipped BEFORE the insert: inside this
    # transaction a unique violation aborts it — every later statement then
    # fails with "transaction rolling back", which nothing rescues.
    if dependency_exists?(parent_assignment, child_assignment),
      do: :ok,
      else: insert_closure_dependency(parent_assignment, child_assignment)
  end

  defp insert_closure_dependency(parent_assignment, child_assignment) do
    # `broadcast: false` — wired inside the closure transaction; the post-commit
    # `:assignment_created` events trigger the subscriber refresh.
    case add_dependency(parent_assignment, child_assignment, broadcast: false) do
      {:ok, _} ->
        :ok

      # Duplicate pair = idempotent; cycle = halt.
      {:error, %Ecto.Changeset{} = cs} ->
        if duplicate_constraint?(cs), do: :ok, else: repo().rollback(cs)
    end
  end

  @doc """
  Creates an assignment pre-populated from the task template's defaults
  (description, duration, default assignee, conditions). The caller's attrs
  override any template values; `checks:` in `opts` replaces the task's
  default conditions (`checks: []` means none). Without it they are taken
  only where the project's `conditions` switch is on (`Checks.from_library/2`).
  """
  @spec create_assignment_from_template(uuid(), map(), keyword()) ::
          {:ok, Assignment.t()}
          | {:error, :task_not_found | {:refused, [Gate.reason()]} | Ecto.Changeset.t()}
  def create_assignment_from_template(task_uuid, attrs, opts \\ []) do
    case get_task(task_uuid) do
      nil ->
        {:error, :task_not_found}

      task ->
        attrs = drop_blanks(attrs)

        defaults = %{
          "task_uuid" => task.uuid,
          "description" => task.description,
          "estimated_duration" => task.estimated_duration,
          "estimated_duration_unit" => task.estimated_duration_unit
        }

        # The library task's default set (V30) is the new task's — unless
        # the caller names who it is for.
        defaults =
          if Enum.any?(
               ~w(assignees assigned_team_uuid assigned_department_uuid assigned_person_uuid),
               &Map.has_key?(attrs, &1)
             ),
             do: defaults,
             else: Map.put(defaults, "assignees", AssigneeSet.keys(task))

        merged = Map.merge(defaults, attrs)

        # The library task's conditions (V33) are the new row's, copied
        # without ticks — unless the caller names its own, or the project
        # adds none.
        opts =
          Keyword.put(opts, :checks, checks_or_library(opts, task, merged["project_uuid"]))

        create_assignment(merged, opts)
    end
  end

  defp drop_blanks(map) do
    map
    |> Enum.reject(fn {_k, v} -> v == "" or v == nil end)
    |> Map.new()
  end

  @doc """
  Form-safe update for user-submitted attrs. Does NOT apply completion
  fields (`completed_by_uuid`, `completed_at`) even if they appear in
  `attrs` — they are silently dropped by `Assignment.changeset/2`.

  Use `update_assignment_status/2` instead when updating from server
  code that legitimately owns those fields (completion transitions,
  progress updates).

  The `_form` suffix is a deliberate smell: if you reach for this
  function, double-check whether your caller is really a form handler.

  `checks: [%{uuid?, phase, title}]` (V33) sets the task's whole list of
  conditions in the same transaction as the row (`Checks.replace/3`; the
  form sends its section with the rest of its fields). A list that is the
  task's own changes nothing and takes no new lock. Otherwise the project
  is locked, then the row (as a status change locks them), then the list
  is written; a refusal — `:limit`, `:invalid`, `:closed` (a done task, or
  one under a done task: so "add a condition and close it" in one save is
  refused whole), `:not_a_task` — writes nothing at all. The history line of
  the change is written once the transaction has committed.

  A save that changes the status or the conditions of a task that has gone to
  another project since `a` was read is `{:error, :stale}`, nothing written.

  A status the form moves forward (to `in_progress`, or to `done`) is
  refused while the task's conditions are not ticked or, where the strict
  order acts, something it waits on is open: `{:error, {:refused, reasons}}`
  (`Gate`), nothing written — the checks list included.

  `checks: nil` (or no option) is "the form did not send them": the conditions
  are left alone. `checks: []` is "none": the list is emptied. Anything else
  that is not a list is `{:error, :invalid}`, nothing written.

  `checks_known: [uuid]` is what the form saw when it was opened: only a
  condition in that list and missing from `checks` is deleted, so one added
  by somebody else since survives a save from an old form. Without it the
  list sent is the whole list.

  `system_rights?: true` — the caller may make, change and remove the
  conditions the system answers (`Authz.settings?/1`). **Without it,
  `false`**: such a condition may only be sent back as it is (an element of
  a known `uuid` with no `"mode"` is left as it is, whatever the form
  saw); anything else is `{:error, :system_rights}`, nothing written.
  """
  @spec update_assignment_form(Assignment.t(), map(), keyword()) ::
          {:ok, Assignment.t()}
          | {:error,
             Ecto.Changeset.t()
             | :limit
             | :system_rights
             | :check_disabled
             | :invalid
             | :closed
             | :not_a_task
             | :not_found
             | :stale
             | {:refused, [Gate.reason()]}}
  def update_assignment_form(%Assignment{} = a, attrs, opts \\ []) do
    ask_system(a, Assignment.changeset(a, attrs))

    # One hand-off pass for the row and whatever the tick rules move with it.
    PhoenixKitProjects.Handoffs.batch(fn -> do_update_assignment_form(a, attrs, opts) end)
  end

  @doc """
  Corrects when a task's work really began and ended (`started_at`,
  `completed_at`) — a late "Done" moved back to when it happened. Only the
  two times are written (`Assignment.times_changeset/2`: neither in the
  future, the end not before the start); the status and who did it stay.
  """
  @spec correct_assignment_times(Assignment.t(), map()) ::
          {:ok, Assignment.t()} | {:error, Ecto.Changeset.t()}
  def correct_assignment_times(%Assignment{} = a, attrs) do
    result =
      repo().transaction(fn ->
        fresh =
          repo().one!(from(x in Assignment, where: x.uuid == ^a.uuid, lock: "FOR NO KEY UPDATE"))

        case fresh |> Assignment.times_changeset(attrs) |> repo().update() do
          {:ok, updated} -> updated
          {:error, cs} -> repo().rollback(cs)
        end
      end)

    with {:ok, updated} <- result do
      ProjectsPubSub.broadcast_assignment(:assignment_updated, %{
        uuid: updated.uuid,
        project_uuid: updated.project_uuid
      })

      {:ok, updated}
    end
  end

  defp do_update_assignment_form(a, attrs, opts) do
    was_keys = AssigneeSet.keys(a)

    with {:ok, {updated, was, check_changes}} <-
           write_form(
             a,
             Assignment.changeset(a, attrs),
             Keyword.get(opts, :checks),
             Keyword.get(opts, :checks_known),
             Keyword.get(opts, :system_rights?, false)
           ) do
      updated =
        if updated.status != was, do: status_changed(updated, %{a | status: was}), else: updated

      # Whoever it is now assigned to can open the project (Max, 2026-11-19).
      # Only the keys added by this write are looked at.
      if Keyword.get(opts, :admit, true),
        do: Members.admit_assignees(updated, was_keys, opts)

      if Keyword.get(opts, :broadcast, true) do
        ProjectsPubSub.broadcast_assignment(:assignment_updated, %{
          uuid: updated.uuid,
          project_uuid: updated.project_uuid
        })

        broadcast_status_changed(updated, was)
      end

      # The page event above is this save's own (and the caller's to turn off).
      Checks.log_changes(check_changes,
        assignment: updated,
        actor_uuid: Keyword.get(opts, :actor_uuid),
        broadcast: false
      )

      {:ok, updated}
    end
  end

  # The form's write: the row, and the list of conditions when the form sent
  # one that is not the task's. `nil` is "not sent" — the conditions are left
  # alone; `[]` is "none"; a value that is not a list is refused.
  defp write_form(a, cs, nil, _known, _rights?), do: write_row(a, cs)

  defp write_form(a, cs, checks, known, rights?) when is_list(checks) do
    if Checks.unchanged?(a.uuid, checks, known: known, system_rights?: rights?) do
      write_row(a, cs)
    else
      repo().transaction(fn ->
        # Project, then row, as a status change takes them; the list last.
        case locked_update(cs, a, nil, nil) do
          :stale ->
            repo().rollback(:stale)

          {:refused, reasons} ->
            repo().rollback({:refused, reasons})

          {updated, locked_status} ->
            replace_checks(a, cs, updated, locked_status, checks, known, rights?)
        end
      end)
    end
  end

  defp write_form(_a, _cs, _checks, _known, _rights?), do: {:error, :invalid}

  # The status the row HAD matters only when this write changed it: the
  # caller's struct can be stale, and a ghost change would settle the outline
  # and tell the pages of a transition that never happened.
  defp replace_checks(a, cs, updated, locked_status, checks, known, rights?) do
    was = if Map.has_key?(cs.changes, :status), do: locked_status, else: a.status

    case Checks.replace(updated, checks, known: known, system_rights?: rights?) do
      {:ok, changes} -> {updated, was, changes}
      {:error, reason} -> repo().rollback(reason)
    end
  end

  defp write_row(a, cs) do
    with {:ok, {updated, was}} <- update_tracking_status(cs, a), do: {:ok, {updated, was, []}}
  end

  # Writes the changeset and says which status the row HAD. A caller's
  # struct can be stale (another tab, the API); when the write changes the
  # status the old one is read from the row itself, locked in the same
  # transaction, so the event never claims a transition that did not happen.
  #
  # With `expect` (the status the caller saw) the locked status must still
  # be that one, or nothing is written: `{:error, :stale}`. The same answer when
  # the row has gone to another project since it was read. Answered without
  # a rollback — nothing was written — so a caller's own transaction around
  # it (the next-up confirm) is not poisoned and may go on. A move the
  # conditions or the strict order stop (`Gate`) is answered the same way:
  # `{:error, {:refused, reasons}}`, nothing written.
  defp update_tracking_status(
         %Ecto.Changeset{} = cs,
         %Assignment{} = a,
         expect \\ nil,
         attrs \\ nil
       ) do
    if Map.has_key?(cs.changes, :status) or is_binary(expect) or names_status?(attrs) do
      case repo().transaction(fn -> locked_update(cs, a, expect, attrs) end) do
        {:ok, :stale} -> {:error, :stale}
        {:ok, {:refused, reasons}} -> {:error, {:refused, reasons}}
        other -> other
      end
    else
      with {:ok, updated} <- repo().update(cs), do: {:ok, {updated, a.status}}
    end
  end

  defp names_status?(attrs) when is_map(attrs), do: match?({:ok, _}, fetch_attr(attrs, :status))
  defp names_status?(_), do: false

  defp locked_update(cs, a, expect, attrs) do
    # The project row first, then the task's: the order every writer of the
    # list takes (`Outline.with_project_lock/2`, the reorder, and the
    # settling that follows this write). Locked the other way round inside
    # one transaction (the next-up dialog's), a Done and a reorder of the
    # same task waited on each other until Postgres aborted one (codex).
    repo().one(
      from(p in Project,
        where: p.uuid == ^a.project_uuid,
        select: p.uuid,
        lock: "FOR NO KEY UPDATE"
      )
    )

    {was, child_project_uuid, optional?, project_uuid} =
      repo().one(
        from(x in Assignment,
          where: x.uuid == ^a.uuid,
          select: {x.status, x.child_project_uuid, x.optional, x.project_uuid},
          lock: "FOR NO KEY UPDATE"
        )
      ) || {a.status, a.child_project_uuid, a.optional, a.project_uuid}

    row = %{uuid: a.uuid, status: was, child_project_uuid: child_project_uuid}

    cond do
      # The project locked and about to be judged is the one the row has left:
      # its conditions and its place in the order are in another.
      project_uuid != a.project_uuid ->
        :stale

      is_binary(expect) and was != expect ->
        :stale

      skip?(attrs) and not skippable?(row, optional?, a) ->
        repo().rollback(
          Ecto.Changeset.add_error(cs, :skipped, Assignment.not_skippable_message())
        )

      true ->
        # Refused before anything is written (`stamp_started` and the rest of
        # the changeset's work never run), without a rollback: like `:stale`.
        case refused(a.project_uuid, row, written_status(cs, was, attrs), skip?(attrs)) do
          [] -> update_or_rollback(against_row(cs, was, attrs), was)
          reasons -> {:refused, reasons}
        end
    end
  end

  defp skip?(attrs) when is_map(attrs), do: fetch_attr(attrs, :skipped) == {:ok, true}
  defp skip?(_), do: false

  # Of the row as locked: an optional task, still open, with no open task
  # under it (those would close with it, as done work).
  defp skippable?(%{status: was, child_project_uuid: child} = row, optional?, a) do
    optional? and was != "done" and is_nil(child) and
      PhoenixKitProjects.Outline.would_tick_below(Map.put(row, :project_uuid, a.project_uuid)) ==
        []
  end

  # The status this write leaves the row in: the one the caller names (judged
  # against the row as locked, as `against_row/3` does), else the changeset's
  # own change, else the row's.
  defp written_status(cs, was, attrs) do
    if names_status?(attrs),
      do: Ecto.Changeset.get_field(cs, :status),
      else: Map.get(cs.changes, :status, was)
  end

  # Only a move forward is judged (`Gate`); a write that changes nothing is
  # not.
  defp refused(project_uuid, %{status: was} = row, to, skip?)
       when to in ["in_progress", "done"] and was != to do
    reasons = Gate.transition_refusals(project_uuid, row, to)
    if skip?, do: Enum.filter(reasons, &(&1.kind == :order)), else: reasons
  end

  defp refused(_project_uuid, _row, _to, _skip?), do: []

  # Judged against the row as locked, not the caller's struct: when the
  # status the caller names differs from the row's, the status and the
  # completion stamps it names are written even where the struct already
  # held them (a reopen from a stale `in_progress` copy kept `completed_at`;
  # one from a stale `todo` copy cleared the stamps and left the row done —
  # codex). When the row already has that status nothing is forced.
  defp against_row(%Ecto.Changeset{} = cs, was, attrs) when is_map(attrs) do
    target = Ecto.Changeset.get_field(cs, :status)

    if names_status?(attrs) and target != was do
      cs
      |> Ecto.Changeset.force_change(:status, target)
      |> Ecto.Changeset.force_change(:skipped, skip?(attrs))
      |> force_completion_stamps(attrs)
    else
      cs
    end
  end

  defp against_row(cs, _was, _attrs), do: cs

  defp update_or_rollback(cs, was) do
    case repo().update(cs) do
      {:ok, updated} ->
        if was == "done" and updated.status != "done", do: Checks.untick_reopened([updated.uuid])
        {updated, was}

      {:error, changeset} ->
        repo().rollback(changeset)
    end
  end

  # `{:projects, :assignment_status_changed, %{uuid, project_uuid, from, to}}`
  # — only when the status really moved. The rows `Outline.settle/3` changes
  # announce themselves from the outline (`Outline.with_project_lock/2`).
  # `cause` is `:direct` when the caller logs the change itself, `:auto` for a
  # rollup no caller sees; `Handoffs` writes the latter's history line and,
  # for both, tells the people downstream.
  defp broadcast_status_changed(updated, from, cause \\ :direct)

  defp broadcast_status_changed(%Assignment{status: to} = updated, from, cause) when from != to do
    change = %{uuid: updated.uuid, project_uuid: updated.project_uuid, from: from, to: to}

    change =
      if to == "done" and updated.skipped, do: Map.put(change, :skipped, true), else: change

    ProjectsPubSub.broadcast_assignment(:assignment_status_changed, change)
    PhoenixKitProjects.Handoffs.status_changed(change, cause)
  end

  defp broadcast_status_changed(_updated, _from, _cause), do: :ok

  # A status changed through the form: the completion stamps follow it as
  # they do on every other path (a reopen clears them, a tick sets them),
  # the rows around it settle, and the project's own completion is
  # recomputed — the form has no page around it to do that.
  defp status_changed(%Assignment{} = updated, %Assignment{} = was) do
    stamps =
      cond do
        updated.status == "done" ->
          [
            completed_at:
              updated.completed_at || DateTime.utc_now() |> DateTime.truncate(:second),
            progress_pct: 100
          ]

        was.status == "done" ->
          [completed_at: nil, completed_by_uuid: nil, progress_pct: 0]

        true ->
          []
      end

    updated =
      if stamps == [] do
        updated
      else
        {_, _} =
          from(x in Assignment, where: x.uuid == ^updated.uuid) |> repo().update_all(set: stamps)

        struct(updated, stamps)
      end

    settle_outline(updated, was.status)
    recompute_project_completion(updated.project_uuid)
    updated
  end

  @doc """
  Stamps server-owned provenance on a task — who created it, who started
  it (a person and/or an API key) — without touching anything else and
  without a broadcast: the row's content did not change.
  """
  @spec stamp_assignment(Assignment.t(), map()) :: {:ok, Assignment.t()} | {:error, term()}
  def stamp_assignment(%Assignment{} = a, attrs) when is_map(attrs) do
    a
    |> Assignment.status_changeset(
      Map.take(
        attrs,
        ~w(created_by_uuid created_by_key_uuid started_by_uuid started_by_key_uuid words_by_key_uuid)a
      )
    )
    |> repo().update()
  end

  @task_interactions "phoenix_kit_project_task_interactions"
  @table_prefix Application.compile_env(:phoenix_kit, :prefix)

  @doc """
  Links a task to a client interaction (V20). The link is a row of its own
  — a token kept only in the description vanished with any rewrite of it
  (the panel's sweep) — and the description ALSO gains the mention token
  `#[crm_interaction:uuid|label]` when it does not carry one, so the forms
  and the backlink index see the link as they always did. Idempotent.
  `opts`: `:actor_uuid`, `:key_uuid` (who added it).
  """
  @spec link_interaction(Assignment.t(), String.t(), String.t(), keyword()) ::
          {:ok, Assignment.t()} | {:error, term()}
  def link_interaction(%Assignment{} = a, interaction_uuid, label, opts \\ []) do
    row = %{
      assignment_uuid: Ecto.UUID.dump!(a.uuid),
      interaction_uuid: Ecto.UUID.dump!(interaction_uuid),
      added_by_uuid: opts |> Keyword.get(:actor_uuid) |> dump_uuid(),
      added_by_key_uuid: opts |> Keyword.get(:key_uuid) |> dump_uuid(),
      inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
    }

    # One transaction, the task row locked: two links at once both land
    # their tokens, and a token that cannot be written leaves no join row.
    repo().transaction(fn ->
      fresh =
        repo().one!(from(x in Assignment, where: x.uuid == ^a.uuid, lock: "FOR UPDATE"))
        |> repo().preload(:task)

      repo().insert_all(@task_interactions, [row], on_conflict: :nothing, prefix: @table_prefix)

      case ensure_interaction_token(fresh, interaction_uuid, label, opts) do
        {:ok, updated} -> updated
        {:error, reason} -> repo().rollback(reason)
      end
    end)
  end

  @doc "Removes the link (the token stays in the text as plain history). `:ok` either way."
  @spec unlink_interaction(Assignment.t(), String.t()) :: :ok
  def unlink_interaction(%Assignment{} = a, interaction_uuid) do
    repo().delete_all(
      from(j in @task_interactions,
        where:
          j.assignment_uuid == type(^a.uuid, Ecto.UUID) and
            j.interaction_uuid == type(^interaction_uuid, Ecto.UUID)
      )
      |> with_table_prefix()
    )

    :ok
  rescue
    _ -> :ok
  end

  @doc "The interaction uuids a task is linked to, oldest link first."
  @spec interactions_of(Assignment.t() | binary()) :: [String.t()]
  def interactions_of(%Assignment{uuid: uuid}), do: interactions_of(uuid)

  def interactions_of(uuid) when is_binary(uuid) do
    repo().all(
      from(j in @task_interactions,
        where: j.assignment_uuid == type(^uuid, Ecto.UUID),
        order_by: [asc: j.inserted_at],
        select: type(j.interaction_uuid, Ecto.UUID)
      )
      |> with_table_prefix()
    )
  rescue
    _ -> []
  end

  @doc """
  The interaction uuid of every task ↔ interaction link on the tasks of
  `project_uuids`, one per link (a meeting three tasks point at is there
  three times).
  """
  @spec interaction_links_in([binary()]) :: [String.t()]
  def interaction_links_in(project_uuids) when is_list(project_uuids) do
    repo().all(
      from(j in @task_interactions,
        join: a in Assignment,
        on: a.uuid == j.assignment_uuid,
        where: a.project_uuid in ^project_uuids,
        select: type(j.interaction_uuid, Ecto.UUID)
      )
      |> with_table_prefix()
    )
  rescue
    _ -> []
  end

  @doc "Interaction uuids per task uuid for a displayed set, one query."
  @spec interactions_for_assignments([binary()]) :: %{binary() => [String.t()]}
  def interactions_for_assignments([]), do: %{}

  def interactions_for_assignments(uuids) when is_list(uuids) do
    repo().all(
      from(j in @task_interactions,
        where: j.assignment_uuid in type(^uuids, {:array, Ecto.UUID}),
        order_by: [asc: j.inserted_at],
        select: {type(j.assignment_uuid, Ecto.UUID), type(j.interaction_uuid, Ecto.UUID)}
      )
      |> with_table_prefix()
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  rescue
    _ -> %{}
  end

  @doc "The tasks linked to an interaction, as assignments (task preloaded), oldest link first."
  @spec tasks_for_interaction(binary()) :: [Assignment.t()]
  def tasks_for_interaction(interaction_uuid) when is_binary(interaction_uuid) do
    uuids =
      repo().all(
        from(j in @task_interactions,
          where: j.interaction_uuid == type(^interaction_uuid, Ecto.UUID),
          order_by: [asc: j.inserted_at],
          select: type(j.assignment_uuid, Ecto.UUID)
        )
        |> with_table_prefix()
      )

    by_uuid =
      Assignment
      |> where([a], a.uuid in ^uuids)
      |> preload([:task, :child_project])
      |> repo().all()
      |> Map.new(&{&1.uuid, &1})

    uuids |> Enum.map(&Map.get(by_uuid, &1)) |> Enum.reject(&is_nil/1)
  rescue
    _ -> []
  end

  @doc """
  The description carries every linked interaction's token (one re-added
  after a rewrite dropped it), so the mention index and the forms agree
  with the join table. `labels` maps interaction uuid → label for new tokens.
  """
  @spec ensure_interaction_tokens(Assignment.t(), %{String.t() => String.t()}, keyword()) ::
          {:ok, Assignment.t()}
  def ensure_interaction_tokens(%Assignment{} = a, labels, opts \\ []) do
    Enum.reduce(interactions_of(a), {:ok, a}, fn uuid, {:ok, acc} ->
      case ensure_interaction_token(acc, uuid, Map.get(labels, uuid, "interaction"), opts) do
        {:ok, next} -> {:ok, next}
        _ -> {:ok, acc}
      end
    end)
  end

  # The token goes where the task's own words live: on the TASK row for a
  # one-off task (what the API's title/description edits and the forms
  # write), on the assignment for a shared library task — with a copy of
  # the library text, so the override does not hide it.
  defp ensure_interaction_token(%Assignment{} = a, interaction_uuid, label, opts) do
    a = if Ecto.assoc_loaded?(a.task), do: a, else: repo().preload(a, :task)
    {field_owner, description} = token_home(a)

    linked? =
      description
      |> Token.parse()
      |> Enum.any?(&(&1.type == "crm_interaction" and &1.uuid == interaction_uuid))

    if linked? do
      {:ok, a}
    else
      safe_label = label |> to_string() |> String.replace(~r/[|\]]/, " ") |> String.slice(0, 120)
      token = "#[crm_interaction:#{interaction_uuid}|#{safe_label}]"
      text = if description == "", do: token, else: description <> "\n" <> token

      result =
        case field_owner do
          :task ->
            with {:ok, _} <- update_task(a.task, %{description: text}, broadcast: false),
                 do: {:ok, repo().preload(get_assignment(a.uuid) || a, :task, force: true)}

          :assignment ->
            update_assignment_form(a, %{description: text})
        end

      with {:ok, updated} <- result do
        _ =
          PhoenixKit.Mentions.sync("project_task", updated.uuid, text,
            field: "description",
            actor_uuid: Keyword.get(opts, :actor_uuid)
          )

        {:ok, updated}
      end
    end
  end

  defp token_home(%Assignment{task: %Task{ad_hoc: true} = task, description: nil}),
    do: {:task, task.description || ""}

  defp token_home(%Assignment{} = a),
    do: {:assignment, a.description || library_description(a) || ""}

  defp library_description(%Assignment{task: %Task{description: d}}) when is_binary(d), do: d

  defp library_description(%Assignment{task_uuid: uuid}) when is_binary(uuid) do
    case repo().get(Task, uuid) do
      %Task{description: d} when is_binary(d) -> d
      _ -> nil
    end
  end

  defp library_description(_), do: nil

  defp dump_uuid(nil), do: nil
  defp dump_uuid(uuid), do: Ecto.UUID.dump!(uuid)

  defp with_table_prefix(query),
    do:
      if(is_binary(@table_prefix),
        do: Ecto.Query.put_query_prefix(query, @table_prefix),
        else: query
      )

  @doc "When an ongoing project caught up: the latest completion among its tasks, nil when not caught up."
  @spec caught_up_since(Project.t()) :: DateTime.t() | nil
  def caught_up_since(%Project{} = project) do
    caught_up_since(project, caught_up?(project))
  end

  @doc """
  `caught_up?/1` and `caught_up_since/1` for many projects in a fixed number
  of reads (the batched summaries and one grouped read of the last
  completion): `%{project_uuid => %{project, caught_up, caught_up_since}}`.
  A list of sub-project rows asks this, never one summary per row.
  """
  @spec caught_up_states([uuid()]) :: %{uuid() => map()}
  def caught_up_states([]), do: %{}

  def caught_up_states(project_uuids) when is_list(project_uuids) do
    projects = repo().all(from(p in Project, where: p.uuid in ^Enum.uniq(project_uuids)))
    summaries = project_summaries(projects)

    last_done =
      from(a in Assignment,
        where: a.project_uuid in ^Enum.map(projects, & &1.uuid) and a.review_status == "accepted",
        group_by: a.project_uuid,
        select: {a.project_uuid, max(a.completed_at)}
      )
      |> repo().all()
      |> Map.new()

    projects
    |> Enum.zip(summaries)
    |> Map.new(fn {p, summary} ->
      caught_up = caught_up?(p, summary)

      {p.uuid,
       %{project: p, caught_up: caught_up, caught_up_since: if(caught_up, do: last_done[p.uuid])}}
    end)
  rescue
    _ -> %{}
  end

  defp caught_up_since(%Project{} = project, caught_up) do
    if caught_up do
      repo().one(
        from(a in Assignment,
          where: a.project_uuid == ^project.uuid and a.review_status == "accepted",
          select: max(a.completed_at)
        )
      )
    end
  rescue
    _ -> nil
  end

  @doc "A position above every row of the project, for a task added at the top."
  @spec top_assignment_position(uuid()) :: integer()
  def top_assignment_position(project_uuid) do
    case repo().one(
           from(a in Assignment, where: a.project_uuid == ^project_uuid, select: min(a.position))
         ) do
      nil -> 0
      min -> min - 1
    end
  end

  @doc """
  Server-trusted update that additionally casts `completed_by_uuid` and
  `completed_at`. Only call from server code (never pass raw form attrs),
  since the caller vouches for those fields.

  ## Options

    * `:expect` — the status the caller saw (a page's row, a dialog opened
      a while ago). The row is locked and compared first; when its status
      is no longer that one — somebody started it meanwhile — nothing is
      written and the answer is `{:error, :stale}`, so a stale screen
      never overwrites a newer status.

  With or without it a task that has gone to another project since `a` was
  read (its parent made a sub-project, or a task again) is `{:error, :stale}`:
  it is judged by the project it lies in, never by the one it left.

  A move forward — to `in_progress` from `waiting` / `todo`, or to `done` —
  is refused while the task's conditions are not ticked (those "before it
  starts"; both kinds for `done`) or, where the strict order acts, something
  it waits on is open: `{:error, {:refused, reasons}}` (`Gate`), nothing
  written, and `refusal_text/2` says it. Closing a task judges the open
  tasks under it too: they close with it.

  `status: "done"` with `skipped: true` marks an `optional` task as not
  needed: the order is asked, the conditions are not — work that is not done
  has nothing to meet. So whoever may mark a task as optional and move it can
  close it past a condition, one the system answers included; the task then
  says that it was not needed (`skipped`). Refused (a changeset) for any other
  row, a done one, or one with open tasks under it.
  """
  @spec update_assignment_status(Assignment.t(), map(), keyword()) ::
          {:ok, Assignment.t()}
          | {:error, Ecto.Changeset.t() | :stale | {:refused, [Gate.reason()]}}
  def update_assignment_status(%Assignment{} = a, attrs, opts \\ []) do
    # A step marked as not needed is not judged on its conditions.
    unless skip?(attrs), do: ask_system(a, Assignment.status_changeset(a, attrs))

    PhoenixKitProjects.Handoffs.batch(fn -> do_update_assignment_status(a, attrs, opts) end)
  end

  # The door of the system's conditions (`SystemChecks`): a task that moves
  # forward is judged on ticks as fresh as the question just asked, so the
  # host is asked here — outside the write's transaction and its locks.
  # The target is the changeset's (the progress slider reaches `done`
  # without naming a status), not the raw attrs'.
  defp ask_system(%Assignment{} = a, %Ecto.Changeset{valid?: true} = cs),
    do: PhoenixKitProjects.SystemChecks.before_move(a, Ecto.Changeset.get_field(cs, :status))

  defp ask_system(_a, _cs), do: :ok

  defp do_update_assignment_status(a, attrs, opts) do
    with {:ok, {updated, was}} <-
           a
           |> Assignment.status_changeset(attrs)
           |> update_tracking_status(a, Keyword.get(opts, :expect), attrs) do
      settle_outline(updated, was)

      ProjectsPubSub.broadcast_assignment(:assignment_updated, %{
        uuid: updated.uuid,
        project_uuid: updated.project_uuid
      })

      broadcast_status_changed(updated, was)

      {:ok, updated}
    end
  end

  # The completion stamps a caller names are written whatever the struct it
  # holds says. Cast against a stale struct, a reopen's `completed_at: nil`
  # was "no change" when the struct was read before someone else completed
  # the task — the row ended up `todo` with a completion time (codex).
  @completion_stamps [:completed_at, :completed_by_uuid]
  defp force_completion_stamps(%Ecto.Changeset{valid?: true} = cs, attrs) when is_map(attrs) do
    Enum.reduce(@completion_stamps, cs, fn field, acc ->
      # The cast value (a time already truncated to the column), forced so
      # the update writes it even when the stale struct held the same.
      case fetch_attr(attrs, field) do
        {:ok, _} -> Ecto.Changeset.force_change(acc, field, Ecto.Changeset.get_field(acc, field))
        :error -> acc
      end
    end)
  end

  defp force_completion_stamps(cs, _attrs), do: cs

  defp fetch_attr(attrs, field) do
    case Map.fetch(attrs, field) do
      {:ok, _} = found -> found
      :error -> Map.fetch(attrs, Atom.to_string(field))
    end
  end

  # A status change reaches the rows around the task (`Outline.settle/3`):
  # ticking it ticks what is under it, the last subtask ticked ticks its
  # parent, reopening it reopens what it sits under. When that touched
  # other rows, viewers are told once that the list changed.
  defp settle_outline(%Assignment{} = updated, was) do
    case PhoenixKitProjects.Outline.settle(updated, was, updated.completed_by_uuid) do
      [] ->
        :ok

      _changed ->
        ProjectsPubSub.broadcast_assignment(:assignment_reordered, %{
          project_uuid: updated.project_uuid
        })
    end
  rescue
    e ->
      Logger.warning("[Projects] outline settle failed: #{Exception.message(e)}")
      :ok
  end

  @doc """
  Re-indexes the supplied assignment uuids into positions `1..N`
  within the given project. Used by the project-show timeline DnD
  handler.

  All uuids must belong to `project_uuid` — UUIDs that exist in
  another project (or don't exist) abort the whole batch with
  `{:error, :not_in_project}`. Duplicates in the input are deduped
  last-write-wins.

  Two-pass write inside a transaction (negatives → positives) so
  any future unique index on `(project_uuid, position)` would be
  honoured. Returns `:ok` / `{:error, :too_many_uuids}` /
  `{:error, :not_in_project}` / `{:error, term()}`. Audit rows are
  written for every outcome.

  The `@reorder_max_uuids` cap is checked against the **raw input
  list length**, before dedup — a payload over the cap signals a
  misbehaving client (real users can't drag 1000+ rows in one
  batched event), so the rejection is a guard, not a real-user
  constraint. Same shape as `reorder_tasks/2`.
  """
  @spec reorder_assignments(uuid(), [uuid()], keyword()) ::
          :ok | {:error, :too_many_uuids | :not_in_project | term()}
  def reorder_assignments(project_uuid, ordered_uuids, opts \\ [])

  def reorder_assignments(_project_uuid, ordered_uuids, opts)
      when is_list(ordered_uuids) and length(ordered_uuids) > @reorder_max_uuids do
    log_reorder_rejected("assignment", :too_many_uuids, length(ordered_uuids), opts)
    {:error, :too_many_uuids}
  end

  def reorder_assignments(project_uuid, ordered_uuids, opts)
      when is_binary(project_uuid) and is_list(ordered_uuids) do
    unique_uuids = dedupe_uuids(ordered_uuids)

    case assignment_scope_check(project_uuid, unique_uuids) do
      :empty ->
        :ok

      :ok ->
        case locked_assignment_positions(project_uuid, unique_uuids) do
          {:ok, count} ->
            log_reorder_success(
              "assignment",
              List.first(unique_uuids),
              count,
              Keyword.put(opts, :metadata, %{"project_uuid" => project_uuid})
            )

            # The gantt and the list lay tasks out in `position` order, so a
            # reorder is visible state — broadcast it so OTHER open views reload
            # (the acting view already reloaded itself).
            if Keyword.get(opts, :broadcast, true) do
              ProjectsPubSub.broadcast_assignment(:assignment_reordered, %{
                project_uuid: project_uuid
              })
            end

            :ok

          {:error, reason} ->
            log_reorder_db_error("assignment", unique_uuids, opts)
            {:error, reason}
        end

      {:error, :not_in_project} = err ->
        log_reorder_rejected("assignment", :not_in_project, length(unique_uuids), opts)
        err
    end
  end

  defp assignment_scope_check(_project_uuid, []), do: :empty

  defp assignment_scope_check(project_uuid, unique_uuids) do
    rows =
      from(a in Assignment, where: a.uuid in ^unique_uuids, select: a.project_uuid)
      |> repo().all()

    cond do
      rows == [] -> :empty
      Enum.all?(rows, &(&1 == project_uuid)) -> :ok
      true -> {:error, :not_in_project}
    end
  end

  # Under the project lock the typed list's saves take, so the two writers
  # of `position` never interleave (zai).
  defp locked_assignment_positions(project_uuid, unique_uuids) do
    case PhoenixKitProjects.Outline.with_project_lock(project_uuid, fn _project ->
           write_assignment_positions(project_uuid, unique_uuids)
         end) do
      {:ok, {:ok, count}} -> {:ok, count}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # Only rows still in this project: the scope check ran before the lock,
  # and a task converted into a sub-project meanwhile has moved its branch
  # to the child, whose order this plan must not rewrite (codex).
  defp write_assignment_positions(project_uuid, unique_uuids) do
    repo().transaction(fn ->
      pairs = Enum.with_index(unique_uuids, 1)

      Enum.each(pairs, fn {uuid, idx} ->
        from(a in Assignment, where: a.uuid == ^uuid and a.project_uuid == ^project_uuid)
        |> repo().update_all(set: [position: -idx])
      end)

      pairs
      |> Enum.reduce(0, fn {uuid, idx}, total ->
        {n, _} =
          from(a in Assignment, where: a.uuid == ^uuid and a.project_uuid == ^project_uuid)
          |> repo().update_all(set: [position: idx])

        total + n
      end)
    end)
  end

  @doc """
  Whether `assignment` (as stored now) holds nothing but its title: a task
  row with no description in any language, no subtasks, no comments, no
  files, no conditions and no time. The outline deletes its draft row when the person
  clears its title (Backspace on the blank line, or leaving it blank) only
  if this holds — the client's say-so is not enough, a row may have been
  filled in since (the task's popup, another tab, the API). The title is
  not asked: clearing it is the act itself, and the hook sends the drop
  instead of saving the blank title first.
  """
  @spec empty_draft?(Assignment.t()) :: boolean()
  def empty_draft?(%Assignment{child_project_uuid: nil, uuid: uuid}) when is_binary(uuid) do
    case repo().one(from(a in Assignment, where: a.uuid == ^uuid, preload: [:task])) do
      %Assignment{child_project_uuid: nil} = a ->
        blank_texts?(a, [:description]) and
          (is_nil(a.task) or (a.task.ad_hoc and blank_texts?(a.task, [:description]))) and
          not holds_anything?(uuid)

      _ ->
        false
    end
  rescue
    _ -> false
  end

  def empty_draft?(_), do: false

  defp blank_texts?(record, fields) do
    translated =
      for {_lang, %{} = t} <- record.translations || %{},
          field <- fields,
          do: t[Atom.to_string(field)]

    Enum.all?(Enum.map(fields, &Map.get(record, &1)) ++ translated, &blank_text?/1)
  end

  defp blank_text?(nil), do: true
  defp blank_text?(text) when is_binary(text), do: String.trim(text) == ""
  defp blank_text?(_), do: false

  defp holds_anything?(uuid) do
    repo().exists?(from(a in Assignment, where: a.parent_uuid == ^uuid)) or
      repo().exists?(
        from(f in PhoenixKitProjects.Schemas.AssignmentFile, where: f.assignment_uuid == ^uuid)
      ) or
      repo().exists?(
        from(w in PhoenixKitProjects.Schemas.WorkEntry, where: w.assignment_uuid == ^uuid)
      ) or Checks.any?(uuid) or
      Map.get(comment_rows(uuid), uuid, 0) > 0
  end

  # Any comment, published or not: a draft row with a held comment is not
  # empty either. Without the comments module there are none.
  defp comment_rows(uuid) do
    if Code.ensure_loaded?(PhoenixKitComments.Comment) do
      from(c in PhoenixKitComments.Comment,
        where: c.resource_type == "assignment" and c.resource_uuid == ^uuid,
        group_by: c.resource_uuid,
        select: {c.resource_uuid, count(c.uuid)}
      )
      |> repo().all()
      |> Map.new()
    else
      %{}
    end
  end

  @doc """
  Deletes an assignment and broadcasts `:assignment_deleted`.

  Where the strict order acts the chain is kept: what waited on a deleted row
  takes on what that row waited on. Whose turn has come by the delete goes on
  (`Handoffs.let_go/2`).

  For a **sub-project** linking row (`child_project_uuid` set, V127) this tears
  the child project subtree down too — "removing the sub-project task removes
  the sub-project", matching the boss's "same as a task" semantics. The linking
  row is deleted first (the `child_project_uuid` FK is `ON DELETE RESTRICT`, so
  the child can't be removed while it's still referenced), then the child tree
  via `delete_project_tree_in_tx/1`. Both in one transaction.

  `expect_below:` (a list of uuids) — the rows the caller checked and
  agreed to take with a task (the API's `cascade=true`, its per-row
  policy). Decided again under the project lock: if what sits under the
  task is no longer exactly that, nothing is deleted and the answer is
  `{:error, :branch_changed}` — a subtask moved under it meanwhile was
  deleted unseen and unchecked (codex).
  """
  @spec delete_assignment(Assignment.t(), keyword()) ::
          {:ok, Assignment.t()} | {:error, Ecto.Changeset.t() | term()}
  def delete_assignment(%Assignment{} = a, opts \\ []) do
    # Judged once the whole branch is gone, so no row about to be deleted is
    # released meanwhile.
    held = PhoenixKitProjects.Handoffs.held_up(a.project_uuid)

    with {:ok, deleted} <- do_delete_assignment(a, opts) do
      PhoenixKitProjects.Handoffs.let_go(deleted.project_uuid, held)
      {:ok, deleted}
    end
  end

  defp do_delete_assignment(%Assignment{child_project_uuid: nil} = a, opts) do
    delete_task_branch(
      a,
      Keyword.get(opts, :expect_below),
      Keyword.get(opts, :refuse_subproject, false)
    )
  end

  defp do_delete_assignment(%Assignment{child_project_uuid: child_uuid} = a, _opts),
    do: delete_subproject_row(a, child_uuid)

  @doc """
  Does a sub-project sit somewhere under this task (at any depth of its
  subtasks)? Deleting the task would take that whole project with it, so
  the screens and the API refuse it and ask for the sub-project to be
  moved or deleted on its own first — a sub-project's own row says what
  its delete does; a task's subtask count does not.
  """
  @spec subproject_below?(Assignment.t()) :: boolean()
  def subproject_below?(%Assignment{uuid: uuid, project_uuid: project_uuid}) do
    from(x in Assignment,
      where: x.project_uuid == ^project_uuid,
      select: %{uuid: x.uuid, parent_uuid: x.parent_uuid, child: x.child_project_uuid}
    )
    |> repo().all()
    |> PhoenixKitProjects.Outline.descendants(uuid)
    |> Enum.any?(&(not is_nil(&1.child)))
  end

  defp delete_task_branch(%Assignment{} = a, expect_below, refuse_subproject \\ false) do
    # Read and deleted under the project lock the task writers take. The
    # project lock alone does not stop an insert (its foreign keys only
    # share the rows), so the task and every row of its branch are locked
    # FOR UPDATE too, and the branch is read again until it holds still: a
    # subtask added meanwhile is either seen here or waits and then fails
    # its foreign key — never cascaded away unseen (codex, vibe).
    PhoenixKitProjects.Outline.with_project_lock(a.project_uuid, fn _project ->
      a = lock_fresh_task_row(a)
      below = lock_branch(a)

      cond do
        is_list(expect_below) and
            MapSet.new(below, & &1.uuid) != MapSet.new(expect_below) ->
          repo().rollback(:branch_changed)

        refuse_subproject and Enum.any?(below, &(not is_nil(&1.child))) ->
          repo().rollback(:subproject_below)

        Enum.any?(below, &(not is_nil(&1.child))) ->
          {:row_by_row, below}

        true ->
          delete_branch_in_lock(a, Enum.map(below, & &1.uuid))
      end
    end)
    |> case do
      {:ok, {:row_by_row, below}} ->
        delete_branch_row_by_row(a, below)

      {:ok, {:deleted, deleted, below_uuids, files, one_offs}} ->
        after_branch_delete(deleted, below_uuids, files, one_offs)

      {:error, _} = error ->
        error
    end
  end

  # The row as it is now, locked: the caller's struct may predate a move
  # into another project (its parent made a sub-project) or the row's own
  # conversion into a sub-project's link. Deleting by the stale struct then
  # read the branch in the wrong project and deleted the row by its key
  # anyway — a converted row's sub-project left standalone, or a moved
  # row's subtasks cascaded away unannounced. Either is refused.
  defp lock_fresh_task_row(%Assignment{uuid: uuid, project_uuid: project_uuid}) do
    case from(x in Assignment, where: x.uuid == ^uuid, lock: "FOR UPDATE") |> repo().one() do
      nil -> repo().rollback(:not_found)
      %Assignment{project_uuid: ^project_uuid, child_project_uuid: nil} = fresh -> fresh
      %Assignment{} -> repo().rollback(:branch_changed)
    end
  end

  defp lock_branch(%Assignment{} = a), do: lock_branch(a, [a.uuid], 5)

  defp lock_branch(%Assignment{} = a, locked, tries) do
    from(x in Assignment, where: x.uuid in ^locked, lock: "FOR UPDATE", select: x.uuid)
    |> repo().all()

    below = branch_below(a)
    now = [a.uuid | Enum.map(below, & &1.uuid)]

    cond do
      MapSet.subset?(MapSet.new(now), MapSet.new(locked)) -> below
      tries <= 0 -> repo().rollback(:branch_changed)
      true -> lock_branch(a, Enum.uniq(locked ++ now), tries - 1)
    end
  end

  defp branch_below(%Assignment{} = a) do
    from(x in Assignment,
      where: x.project_uuid == ^a.project_uuid,
      select: %{uuid: x.uuid, parent_uuid: x.parent_uuid, child: x.child_project_uuid}
    )
    |> repo().all()
    |> PhoenixKitProjects.Outline.descendants(a.uuid)
  end

  # A branch of plain tasks in one write, whatever its size (zai: a hundred
  # subtasks were a few hundred statements and a hundred reloads). Portal
  # files and one-off tasks are read here and removed after the commit.
  defp delete_branch_in_lock(%Assignment{} = a, below_uuids) do
    uuids = [a.uuid | below_uuids]
    files = PhoenixKitProjects.Portal.attachment_files_for_assignments(uuids)

    one_offs =
      from(x in Assignment,
        join: t in assoc(x, :task),
        where: x.uuid in ^uuids and t.ad_hoc == true,
        select: x.task_uuid
      )
      |> repo().all()

    bridge_dependencies(a.project_uuid, uuids)
    from(x in Assignment, where: x.uuid in ^below_uuids) |> repo().delete_all()

    case repo().delete(a, stale_error_field: :uuid) do
      {:ok, deleted} -> {:deleted, deleted, below_uuids, files, one_offs}
      {:error, cs} -> repo().rollback(cs)
    end
  end

  # After the commit: the files, the one-off tasks, and each row announced
  # (deepest first, the task last), so an open view of any of them closes.
  defp after_branch_delete(deleted, below_uuids, files, one_offs) do
    PhoenixKitProjects.Portal.delete_files(files)
    Enum.each(one_offs, &delete_one_off_task/1)

    Enum.each(Enum.reverse(below_uuids) ++ [deleted.uuid], fn uuid ->
      ProjectsPubSub.broadcast_assignment(:assignment_deleted, %{
        uuid: uuid,
        project_uuid: deleted.project_uuid
      })
    end)

    {:ok, deleted}
  end

  # A sub-project somewhere below: each row through `delete_assignment/1`,
  # deepest first, so the sub-project row takes its project along (the
  # screens refuse this case; the API's cascade can reach it).
  defp delete_branch_row_by_row(%Assignment{} = a, below) do
    # The chain is re-wired for the whole branch first.
    {:ok, _} =
      repo().transaction(fn ->
        bridge_dependencies(a.project_uuid, [a.uuid | Enum.map(below, & &1.uuid)])
      end)

    below
    |> Enum.reverse()
    |> Enum.each(fn %{uuid: uuid} ->
      case repo().get(Assignment, uuid) do
        nil -> :ok
        %Assignment{child_project_uuid: nil} = row -> delete_one_assignment(row)
        row -> delete_subproject_row(row, row.child_project_uuid)
      end
    end)

    # The task itself under the lock, and only with nothing left below: a
    # subtask moved under it while the rows above were deleted one by one
    # is refused (:branch_changed), not cascaded away unseen (vibe).
    delete_task_branch(a, [])
  end

  # The strict order's chain across a delete, or a block taken out of the plan,
  # inside its transaction: each row outside `gone` that waits on one of them
  # also waits on what that one waited on, by itself or through the tasks above
  # it, followed through `gone` (`Order.beyond/3`) — but not through a done one,
  # which held nothing up. Not where it would close a circle.
  defp bridge_dependencies(project_uuid, [first | _] = gone) do
    if PhoenixKitProjects.Order.enabled?(project_uuid) do
      # `add_dependency/3`'s lock: one writer of the graph at a time.
      lock_project_dependencies(first)

      deps =
        from(d in Dependency,
          join: a in Assignment,
          on: a.uuid == d.assignment_uuid,
          where: a.project_uuid == ^project_uuid,
          select: {d.assignment_uuid, d.depends_on_uuid}
        )
        |> repo().all()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      places =
        from(a in Assignment,
          where: a.project_uuid == ^project_uuid,
          select: {a.uuid, {a.parent_uuid, a.status}}
        )
        |> repo().all()
        |> Map.new()

      open = Enum.reject(gone, &match?({_parent, "done"}, places[&1]))
      parents = Map.new(places, fn {uuid, {parent, _status}} -> {uuid, parent} end)
      chain = PhoenixKitProjects.Order.chain(deps, parents, open)

      for {row, on} <- deps,
          row not in gone,
          Enum.any?(on, &(&1 in open)),
          uuid <- (PhoenixKitProjects.Order.beyond(row, on, chain) -- on) -- gone,
          not closes_circle?(project_uuid, row, uuid, []) do
        %Dependency{}
        |> Dependency.changeset(%{assignment_uuid: row, depends_on_uuid: uuid})
        |> repo().insert!()
      end
    end

    :ok
  end

  @doc false
  # A task made a sub-project, inside its transaction: each of `uuids`, which
  # waited on a task that went down with it, waits on its row `block`. Not the
  # block's own row, and not where that would close a circle.
  @spec wait_on_block(uuid(), [uuid()], uuid()) :: :ok
  def wait_on_block(project_uuid, uuids, block) do
    for uuid <- uuids -- [block], not closes_circle?(project_uuid, uuid, block, []) do
      %Dependency{}
      |> Dependency.changeset(%{assignment_uuid: uuid, depends_on_uuid: block})
      |> repo().insert!(on_conflict: :nothing)
    end

    :ok
  end

  defp delete_subproject_row(%Assignment{} = a, child_uuid) do
    files = PhoenixKitProjects.Portal.attachment_files_for_projects(subtree_uuids(child_uuid))

    repo().transaction(fn ->
      bridge_dependencies(a.project_uuid, [a.uuid])

      deleted =
        case repo().delete(a) do
          {:ok, d} -> d
          {:error, cs} -> repo().rollback(cs)
        end

      deleted_projects =
        case get_project(child_uuid) do
          nil -> []
          child -> delete_project_tree_in_tx(child)
        end

      {deleted, deleted_projects}
    end)
    |> case do
      {:ok, {deleted, deleted_projects}} ->
        PhoenixKitProjects.Portal.delete_files(files)

        # Broadcast AFTER commit (mirrors `delete_project/1`): the linking-row
        # delete and the child subtree both have to survive the transaction
        # before any subscriber is told they're gone.
        ProjectsPubSub.broadcast_assignment(:assignment_deleted, %{
          uuid: deleted.uuid,
          project_uuid: deleted.project_uuid
        })

        Enum.each(deleted_projects, fn d ->
          ProjectsPubSub.broadcast_project(:project_deleted, project_payload(d))
        end)

        {:ok, deleted}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp delete_one_assignment(%Assignment{} = a) do
    # Before the row goes: the portal submission cascades with it, and
    # once that is gone nothing points at the screenshots it carried.
    PhoenixKitProjects.Portal.delete_attachments_for(a.uuid)

    with {:ok, deleted} <- repo().delete(a, stale_error_field: :uuid) do
      delete_one_off_task(deleted.task_uuid)

      ProjectsPubSub.broadcast_assignment(:assignment_deleted, %{
        uuid: deleted.uuid,
        project_uuid: deleted.project_uuid
      })

      {:ok, deleted}
    end
  end

  # A one-off task exists only for its row (the typed list removes it the
  # same way): once no row uses it, it goes. A library task stays.
  defp delete_task_row(%Task{} = t, attempts) do
    repo().transaction(fn ->
      task =
        from(x in Task, where: x.uuid == ^t.uuid, lock: "FOR UPDATE")
        |> repo().one()

      cond do
        is_nil(task) ->
          :gone

        repo().exists?(from(a in Assignment, where: a.task_uuid == ^t.uuid)) ->
          repo().rollback(:in_use)

        true ->
          case repo().delete(task) do
            {:ok, deleted} -> deleted
            {:error, cs} -> repo().rollback(cs)
          end
      end
    end)
    |> case do
      {:ok, :gone} -> {:ok, t}
      {:error, :in_use} when attempts > 1 -> delete_task(t, attempts - 1) |> unwrap_task_retry()
      {:error, :in_use} -> {:error, :in_use}
      other -> other
    end
  end

  # A retry already announced and returned its own result.
  defp unwrap_task_retry(result), do: {:retried, result}

  defp delete_one_off_task(nil), do: :ok

  defp delete_one_off_task(task_uuid) do
    from(t in Task,
      as: :task,
      where: t.uuid == ^task_uuid and t.ad_hoc == true,
      where:
        not exists(from(a in Assignment, where: a.task_uuid == parent_as(:task).uuid, select: 1))
    )
    |> repo().delete_all()

    :ok
  end

  @doc """
  Marks an assignment done, stamping `completed_by_uuid` and `completed_at`.
  Refused (`{:error, {:refused, reasons}}`, or `{:error, :stale}` for a task that
  has gone to another project) as `update_assignment_status/3`
  refuses a move to `done`. One that is done already is returned as it is:
  the first person and time stay. A caller that writes the act into the history
  asks `close_assignment/2`, which tells the two apart.
  """
  @spec complete_assignment(Assignment.t(), uuid() | nil) ::
          {:ok, Assignment.t()}
          | {:error, Ecto.Changeset.t() | :not_found | :stale | {:refused, [Gate.reason()]}}
  def complete_assignment(%Assignment{} = a, completed_by_uuid) do
    with {:already, done} <- close_assignment(a, completed_by_uuid), do: {:ok, done}
  end

  @doc """
  `complete_assignment/2`, with `{:already, assignment}` where somebody closed
  it first, a moment ago included, and nothing was written.
  """
  @spec close_assignment(Assignment.t(), uuid() | nil) ::
          {:ok, Assignment.t()}
          | {:already, Assignment.t()}
          | {:error, Ecto.Changeset.t() | :not_found | :stale | {:refused, [Gate.reason()]}}
  def close_assignment(%Assignment{} = a, completed_by_uuid) do
    case repo().one(
           from(x in Assignment, where: x.uuid == ^a.uuid, select: {x.status, x.project_uuid})
         ) do
      nil ->
        {:error, :not_found}

      {"done", _project_uuid} ->
        case get_assignment(a.uuid) do
          nil -> {:error, :not_found}
          done -> {:already, done}
        end

      {_was, project_uuid} when project_uuid != a.project_uuid ->
        {:error, :stale}

      {was, _project_uuid} ->
        attrs = %{
          status: "done",
          completed_by_uuid: completed_by_uuid,
          completed_at: DateTime.utc_now()
        }

        # The row as just read, not the caller's struct: somebody may close it
        # between the two.
        case update_assignment_status(a, attrs, expect: was) do
          {:error, :stale} -> close_assignment(a, completed_by_uuid)
          result -> result
        end
    end
  end

  @doc "Reverts an assignment to `todo` and clears its completion fields."
  @spec reopen_assignment(Assignment.t()) ::
          {:ok, Assignment.t()} | {:error, Ecto.Changeset.t() | :stale}
  def reopen_assignment(%Assignment{} = a) do
    update_assignment_status(a, %{
      status: "todo",
      completed_by_uuid: nil,
      completed_at: nil
    })
  end

  @refusal_names 5

  @doc """
  What a refusal (`{:refused, reasons}`, `Gate`) says to a person: the
  conditions still to tick, and the tasks still to close, each named (the
  first few). Not for the history: a refusal writes no line.

  `viewer` (see `mask_refusals/2`) leaves out the name of an open task of a
  project the viewer cannot open: "the previous step outside this project"
  is said instead. `:unrestricted` says every name (reasons already masked,
  or a caller with no viewer); no viewer (`nil`) names nobody.

  A condition the system answers says why it is still open, in the host's own
  words (`CheckCatalog.reason_text/1`, in the locale of the calling process);
  `hints: false` leaves that out — the API gives the code and no text.

  The names are said in the reader's language (`localize_refusals/1`);
  `localize: false` keeps the stored ones, as the API does.
  """
  @spec refusal_text([Gate.reason()], term(), keyword()) :: String.t()
  def refusal_text(reasons, viewer, opts \\ []) when is_list(reasons) do
    hints? = Keyword.get(opts, :hints, true)

    reasons = mask_refusals(reasons, viewer)

    reasons =
      if Keyword.get(opts, :localize, true),
        do: reasons |> localize_refusals() |> Gate.mark_empty(),
        else: reasons

    {checks, order} = Enum.split_with(reasons, &(&1.kind == :check))
    {hidden, order} = Enum.split_with(order, &Map.get(&1, :hidden, false))
    # A person cannot tick a condition the system answers: it is told what it
    # waits for, not to tick it.
    # (the host's text is made once per condition)
    {system, checks} = split_system_texts(checks, hints?)

    [
      refusal_part(checks, & &1.title, fn list ->
        gettext("Tick the conditions first: %{list}", list: list)
      end),
      refusal_part(system, fn {reason, text} -> "#{reason.title} — #{text}" end, fn list ->
        gettext("First: %{list}", list: list)
      end),
      refusal_part(order, &refusal_name/1, fn list ->
        gettext("Close these first: %{list}", list: list)
      end),
      if(hidden != [], do: gettext("Close the previous step outside this project first."))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # A block without a task is never done by itself: its name alone does not say
  # what to do about it.
  defp refusal_name(%{empty: true, label: label}),
    do: gettext("%{block} (has no tasks)", block: label || "?")

  defp refusal_name(%{label: label}), do: label || "?"

  @doc """
  The reasons with their words in the calling process's language: an open
  row's `label` from its task's or sub-project's translations (one read for
  all of them), a system condition's `title` from its check
  (`Checks.shown_title/1`). A masked reason (no uuid) stays as it is.
  """
  @spec localize_refusals([map()]) :: [map()]
  def localize_refusals(reasons) when is_list(reasons) do
    lang = PhoenixKitProjects.L10n.current_content_lang()

    labels =
      refusal_labels(
        for(
          %{kind: :order, uuid: uuid} <- reasons,
          match?({:ok, _}, Ecto.UUID.cast(uuid)),
          do: uuid
        ),
        lang
      )

    Enum.map(reasons, fn
      %{kind: :order, uuid: uuid, label: label} = reason ->
        %{reason | label: labels[uuid] || label}

      %{kind: :check} = reason ->
        %{reason | title: PhoenixKitProjects.Checks.shown_title(reason)}

      reason ->
        reason
    end)
  end

  defp refusal_labels([], _lang), do: %{}

  defp refusal_labels(uuids, lang) do
    from(a in Assignment, where: a.uuid in ^uuids, preload: [:task, :child_project])
    |> repo().all()
    |> Map.new(&{&1.uuid, Assignment.label(&1, lang)})
  rescue
    # A refusal is still said, with the stored names.
    _ -> %{}
  end

  @doc """
  The reasons of a refusal as a viewer may be told them: an open task of a
  project the viewer cannot open is not named — its reason keeps only its
  `kind` and `project_uuid` and says `hidden: true`. What the viewer cannot
  open is a parent's row above the project they work in: strict order
  follows the links upwards, and the title of a row in a project they have
  no part in is not theirs to read.

  `viewer` is a scope (a person: may it `:view` that project) or a function
  `project_uuid -> boolean` (an API key's reach); `nil` is no viewer and
  names nobody. `:unrestricted` keeps every name — for a caller that has
  masked the reasons already, or that has no viewer to protect. Each project
  is asked once.
  """
  @spec mask_refusals([Gate.reason()], term()) :: [Gate.reason() | map()]
  def mask_refusals(reasons, :unrestricted), do: reasons

  def mask_refusals(reasons, viewer) when is_list(reasons) do
    open = open_projects(reasons, viewer)

    Enum.map(reasons, fn
      %{kind: :order, project_uuid: uuid} = reason ->
        if Map.fetch!(open, uuid),
          do: reason,
          else: %{kind: :order, project_uuid: uuid, hidden: true}

      reason ->
        reason
    end)
  end

  @doc """
  Which of the projects the order reasons name `viewer` may open:
  `%{project_uuid => boolean}`, each project asked once (the rule of
  `mask_refusals/2`). For a caller that masks many lists of reasons — a
  page — and asks once, then masks each with `fn uuid -> open[uuid] end`.
  """
  @spec open_projects([Gate.reason()], term()) :: %{binary() => boolean()}
  def open_projects(reasons, viewer) when is_list(reasons) do
    for uuid <- order_projects(reasons), into: %{} do
      {uuid, viewer == :unrestricted or viewer_opens?(viewer, uuid)}
    end
  end

  # `uniq: true` of a comprehension dedups what the body made, after the
  # body ran: the projects are made unique first, so each is asked once.
  defp order_projects(reasons),
    do: reasons |> Enum.flat_map(&order_project/1) |> Enum.uniq()

  defp order_project(%{kind: :order, project_uuid: uuid}), do: [uuid]
  defp order_project(_reason), do: []

  defp viewer_opens?(fun, uuid) when is_function(fun, 1), do: fun.(uuid) == true

  defp viewer_opens?(scope, uuid) do
    case get_project(uuid) do
      %Project{} = project -> PhoenixKitProjects.Authz.can?(scope, project, :view)
      _ -> false
    end
  end

  # A condition the system answers says why it is still open: "Paid — awaiting
  # the payment". The host's text is made here, in the viewer's process.
  # `{[{reason, text}], [reason]}`: the conditions the system answers that have
  # a text to say, and the rest.
  defp split_system_texts(checks, false), do: {[], checks}

  defp split_system_texts(checks, true) do
    {with_text, plain} =
      checks
      |> Enum.map(&{&1, PhoenixKitProjects.CheckCatalog.reason_text(&1)})
      |> Enum.split_with(fn {_reason, text} -> is_binary(text) and text != "" end)

    {with_text, Enum.map(plain, &elem(&1, 0))}
  end

  defp refusal_part([], _name, _text), do: nil

  defp refusal_part(reasons, name, text) do
    names = reasons |> Enum.map(name) |> Enum.uniq()
    shown = names |> Enum.take(@refusal_names) |> Enum.join(", ")
    more = length(names) - @refusal_names

    text.(if more > 0, do: "#{shown} +#{more}", else: shown)
  end

  # ── Dependencies ───────────────────────────────────────────────────

  @doc "Dependencies declared on a single assignment."
  @spec list_dependencies(uuid()) :: [Dependency.t()]
  def list_dependencies(assignment_uuid) do
    Dependency
    |> where([d], d.assignment_uuid == ^assignment_uuid)
    |> preload(depends_on: [:task, :child_project])
    |> repo().all()
  end

  @doc """
  All dependencies across every assignment in a project — or in a LIST of
  projects, in one read (a project page with expanded sub-projects, the
  gantt's whole rendered tree; each used to ask per project).
  """
  @spec list_all_dependencies(uuid() | [uuid()]) :: [Dependency.t()]
  def list_all_dependencies(project_uuids) when is_list(project_uuids) do
    from(d in Dependency,
      join: a in Assignment,
      on: d.assignment_uuid == a.uuid,
      where: a.project_uuid in ^project_uuids,
      # `:child_project` alongside `:task` so a dependency whose target is a
      # sub-project (no task template, V127) can still render a label.
      preload: [depends_on: [:task, :child_project]]
    )
    |> repo().all()
  end

  def list_all_dependencies(project_uuid), do: list_all_dependencies([project_uuid])

  @doc """
  Adds an assignment-level dependency and broadcasts `:dependency_added`.

  Rejects any edge that would introduce a cycle — i.e., if `depends_on_uuid`
  already (transitively) depends on `assignment_uuid`, the insert is
  refused with a changeset error. The schema-level self-reference check
  handles the `A == B` case; this function handles multi-hop cycles
  (`A → B`, then `B → A`). Where the strict order acts, a cycle through the
  tasks above and under them is refused too (`Order.circle_by_wait?/3`) —
  except with `copied: true`, for the pairs of a list copied whole: a copy is
  as its source is, and is not lost to what is wrong in it.

  The cycle check and the insert run holding the project row lock
  (`FOR NO KEY UPDATE`, the one `Outline.with_project_lock/2` and a task
  conversion take), held to the end of the transaction. Without it
  two concurrent calls — `add_dependency(A, B)` and `add_dependency(B, A)`
  — could each read an acyclic graph, both pass the check and both insert
  a cycle (the unique pair index rejects only identical edges). An earlier
  version asked for `isolation: :serializable` instead, which Ecto's
  Postgres adapter does not apply: the transactions ran at read committed.
  Called inside another transaction (a template clone, a closure pull) the
  lock is held until that one commits, so the batch is covered too.
  """
  @spec add_dependency(uuid(), uuid(), keyword()) ::
          {:ok, Dependency.t()} | {:error, Ecto.Changeset.t()}
  def add_dependency(assignment_uuid, depends_on_uuid, opts \\ []) do
    changeset =
      Dependency.changeset(%Dependency{}, %{
        assignment_uuid: assignment_uuid,
        depends_on_uuid: depends_on_uuid
      })

    if changeset.valid? do
      do_add_dependency_in_serializable_tx(assignment_uuid, depends_on_uuid, changeset, opts)
    else
      {:error, %{changeset | action: :insert}}
    end
  end

  defp do_add_dependency_in_serializable_tx(assignment_uuid, depends_on_uuid, changeset, opts) do
    result =
      repo().transaction(fn ->
        project_uuid = lock_project_dependencies(assignment_uuid)

        cond do
          # The pair lives in one project (`Dependency`'s contract): a form
          # posting another project's task would otherwise wire it in and
          # show its title and status under "Waits on".
          not same_project?(assignment_uuid, depends_on_uuid) ->
            cs =
              Ecto.Changeset.add_error(
                changeset,
                :depends_on_uuid,
                gettext("must be a task of the same project")
              )

            repo().rollback(%{cs | action: :insert})

          closes_circle?(project_uuid, assignment_uuid, depends_on_uuid, opts) ->
            cs =
              Ecto.Changeset.add_error(
                changeset,
                :depends_on_uuid,
                gettext("would create a dependency cycle")
              )

            repo().rollback(%{cs | action: :insert})

          true ->
            case repo().insert(changeset) do
              {:ok, dep} -> dep
              {:error, cs} -> repo().rollback(cs)
            end
        end
      end)

    case result do
      {:ok, dep} ->
        # Callers inside a larger transaction (clone, closure-pull, template-dep
        # application) pass `broadcast: false` and emit their own event after the
        # outer transaction commits, so a rollback can't leak a `:dependency_added`.
        if Keyword.get(opts, :broadcast, true), do: broadcast_dep(dep, :dependency_added)
        {:ok, dep}

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, cs}
    end
  rescue
    e in Postgrex.Error ->
      if Map.get(e.postgres || %{}, :code) == :serialization_failure do
        cs =
          Ecto.Changeset.add_error(
            changeset,
            :depends_on_uuid,
            gettext("conflicting dependency change in flight, please retry")
          )

        {:error, %{cs | action: :insert}}
      else
        reraise e, __STACKTRACE__
      end
  end

  # One writer of a project's dependency graph at a time (see
  # `add_dependency/3`). Keyed on the project of the waiting task, which it
  # answers; a task that does not exist takes no lock and fails the
  # same-project check.
  defp lock_project_dependencies(assignment_uuid) do
    project_uuid =
      from(a in Assignment, where: a.uuid == ^assignment_uuid, select: a.project_uuid)
      |> repo().one()

    # The project ROW, the lock a task conversion and every list writer
    # holds (`Outline.with_project_lock/2`): an advisory lock of its own let
    # an add validate both rows in this project while a conversion was
    # moving one of them out, then insert after the conversion's cleanup —
    # an edge across two projects (codex). Waiting on the row, the add sees
    # the moved rows and `same_project?/2` refuses it.
    if project_uuid do
      repo().one(
        from(p in Project,
          where: p.uuid == ^project_uuid,
          select: p.uuid,
          lock: "FOR NO KEY UPDATE"
        )
      )
    end

    project_uuid
  end

  # Returns true when `depends_on_uuid` already reaches `assignment_uuid`
  # transitively — inserting the new edge would close a cycle.
  defp same_project?(assignment_uuid, depends_on_uuid) do
    projects =
      from(a in Assignment,
        where: a.uuid in ^[assignment_uuid, depends_on_uuid],
        select: a.project_uuid
      )
      |> repo().all()

    match?([p, p], projects)
  end

  defp closes_circle?(project_uuid, assignment_uuid, depends_on_uuid, opts) do
    would_create_cycle?(assignment_uuid, depends_on_uuid) or
      (not Keyword.get(opts, :copied, false) and
         PhoenixKitProjects.Order.circle_by_wait?(project_uuid, assignment_uuid, depends_on_uuid))
  end

  defp would_create_cycle?(assignment_uuid, depends_on_uuid) do
    walk_dependencies([depends_on_uuid], %{}, assignment_uuid)
  end

  @spec walk_dependencies([binary()], %{binary() => true}, binary()) :: boolean()
  defp walk_dependencies([], _seen, _target), do: false

  defp walk_dependencies([current | rest], seen, target) do
    cond do
      current == target ->
        true

      Map.has_key?(seen, current) ->
        walk_dependencies(rest, seen, target)

      true ->
        next =
          Dependency
          |> where([d], d.assignment_uuid == ^current)
          |> select([d], d.depends_on_uuid)
          |> repo().all()

        walk_dependencies(next ++ rest, Map.put(seen, current, true), target)
    end
  end

  @doc """
  Removes an assignment-level dependency and broadcasts `:dependency_removed`.
  Whose turn has come by it goes on (`Handoffs.let_go/2`): to replace one
  dependency by another, do both in one `Handoffs.batch/1`.
  """
  @spec remove_dependency(uuid(), uuid()) ::
          {:ok, Dependency.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def remove_dependency(assignment_uuid, depends_on_uuid) do
    case repo().get_by(Dependency,
           assignment_uuid: assignment_uuid,
           depends_on_uuid: depends_on_uuid
         ) do
      nil ->
        {:error, :not_found}

      dep ->
        project_uuid =
          from(a in Assignment, where: a.uuid == ^assignment_uuid, select: a.project_uuid)
          |> repo().one()

        held = PhoenixKitProjects.Handoffs.held_up(project_uuid)

        with {:ok, deleted} <- repo().delete(dep) do
          broadcast_dep(deleted, :dependency_removed)
          PhoenixKitProjects.Handoffs.let_go(project_uuid, held)
          {:ok, deleted}
        end
    end
  end

  defp broadcast_dep(dep, event) do
    case repo().get(Assignment, dep.assignment_uuid) do
      nil ->
        :ok

      a ->
        ProjectsPubSub.broadcast_dependency(event, %{
          assignment_uuid: dep.assignment_uuid,
          depends_on_uuid: dep.depends_on_uuid,
          project_uuid: a.project_uuid
        })
    end
  end

  @doc """
  Assignments in this project that the given assignment does NOT yet depend
  on — never the tasks it sits under or the ones under it: a task cannot
  wait for a part of itself, nor a part for the whole.
  """
  @spec available_dependencies(uuid(), uuid()) :: [Assignment.t()]
  def available_dependencies(project_uuid, assignment_uuid) do
    existing =
      from(d in Dependency,
        where: d.assignment_uuid == ^assignment_uuid,
        select: d.depends_on_uuid
      )

    shape = PhoenixKitProjects.Outline.shape(project_uuid)

    own_branch =
      Enum.map(
        PhoenixKitProjects.Outline.ancestors(shape, assignment_uuid) ++
          PhoenixKitProjects.Outline.descendants(shape, assignment_uuid),
        & &1.uuid
      )

    from(a in Assignment,
      where:
        a.project_uuid == ^project_uuid and
          a.uuid != ^assignment_uuid and
          a.uuid not in ^own_branch and
          a.uuid not in subquery(existing),
      preload: [:task, :child_project],
      order_by: [asc: a.position, asc: a.inserted_at]
    )
    |> accepted_only()
    |> repo().all()
  end

  @doc "Check if all dependencies of an assignment are done."
  @spec dependencies_met?(uuid()) :: boolean()
  def dependencies_met?(assignment_uuid) do
    from(d in Dependency,
      join: dep_on in Assignment,
      on: d.depends_on_uuid == dep_on.uuid,
      where: d.assignment_uuid == ^assignment_uuid and dep_on.status != "done"
    )
    |> repo().aggregate(:count, :uuid) == 0
  end

  # ---------------------------------------------------------------
  # Strategy-driven reorder (bulk "Sort by …" modal)
  # ---------------------------------------------------------------
  #
  # DnD writes positions one drop at a time; the Reorder modal lets
  # the user rewrite many positions at once by picking a strategy
  # (name asc/desc, created asc/desc, reverse). Scope is either
  # `:all` (rewrite every row contiguously) or a uuid list ("permute
  # in place" — the selected rows keep the slots they already occupy,
  # only the ordering within those slots changes). Non-selected rows
  # never move under permute-in-place — that's the whole reason for
  # the mode.

  @type reorder_strategy ::
          :name_asc | :name_desc | :created_asc | :created_desc | :reverse

  @valid_project_strategies ~w(name_asc name_desc created_asc created_desc reverse)a
  @valid_task_strategies ~w(name_asc name_desc created_asc created_desc reverse)a

  @doc """
  Bulk-reorder projects by a sort strategy.

    * `scope = :all` — load every non-template project, sort by
      strategy, write contiguous 1..N positions via the existing
      `Reorder.reorder` primitive.
    * `scope = [uuid, ...]` — load only those projects, validate they
      are all non-templates, permute them within the slots they
      already occupy (their existing `position` values). Untouched
      projects are not re-indexed.

  Returns `:ok`, `{:error, :wrong_scope}` if any uuid maps to a
  template or unknown row, `{:error, :too_many_uuids}` past the cap,
  or `{:error, term}` on DB failure. Audit row logged on success.
  """
  @spec reorder_projects_by(reorder_strategy(), :all | [uuid()], keyword()) ::
          :ok | {:error, :wrong_scope | :too_many_uuids | term()}
  def reorder_projects_by(strategy, scope, opts \\ [])

  def reorder_projects_by(strategy, _scope, _opts) when strategy not in @valid_project_strategies,
    do: {:error, :invalid_strategy}

  def reorder_projects_by(strategy, :all, opts),
    do: reorder_all_projects_in_scope(strategy, false, "project", opts)

  def reorder_projects_by(strategy, uuids, opts) when is_list(uuids),
    do: permute_projects_by(strategy, uuids, false, "project", opts)

  @doc """
  Bulk-reorder templates by strategy. Same shape as
  `reorder_projects_by/3` but scoped to `is_template = true`.
  """
  @spec reorder_templates_by(reorder_strategy(), :all | [uuid()], keyword()) ::
          :ok | {:error, :wrong_scope | :too_many_uuids | term()}
  def reorder_templates_by(strategy, scope, opts \\ [])

  def reorder_templates_by(strategy, _scope, _opts)
      when strategy not in @valid_project_strategies,
      do: {:error, :invalid_strategy}

  def reorder_templates_by(strategy, :all, opts),
    do: reorder_all_projects_in_scope(strategy, true, "template", opts)

  def reorder_templates_by(strategy, uuids, opts) when is_list(uuids),
    do: permute_projects_by(strategy, uuids, true, "template", opts)

  @doc """
  Bulk-reorder tasks by strategy. Strategy `:name_asc` / `:name_desc`
  sorts by `title` (tasks don't have a `name` field).
  """
  @spec reorder_tasks_by(reorder_strategy(), :all | [uuid()], keyword()) ::
          :ok | {:error, :too_many_uuids | term()}
  def reorder_tasks_by(strategy, scope, opts \\ [])

  def reorder_tasks_by(strategy, _scope, _opts) when strategy not in @valid_task_strategies,
    do: {:error, :invalid_strategy}

  def reorder_tasks_by(strategy, :all, opts),
    do: reorder_all_tasks(strategy, opts)

  def reorder_tasks_by(strategy, uuids, opts) when is_list(uuids),
    do: permute_tasks_by(strategy, uuids, opts)

  # ---- :all path ------------------------------------------------

  defp reorder_all_projects_in_scope(strategy, is_template?, kind, opts) do
    rows =
      Project
      |> where([p], p.is_template == ^is_template?)
      |> repo().all()

    ordered_uuids = project_strategy_order(rows, strategy)

    case write_project_positions(ordered_uuids) do
      {:ok, count} ->
        log_strategy_reorder(kind, strategy, :all, count, List.first(ordered_uuids), opts)
        :ok

      {:error, reason} ->
        log_reorder_db_error(kind, ordered_uuids, opts)
        {:error, reason}
    end
  end

  # `:ad_hoc` names which half of the table "all" is — the library page
  # reorders the list it shows (`:exclude`, the library; `:only`, the
  # one-off lens), never the other half with it.
  defp reorder_all_tasks(strategy, opts) do
    rows = Task |> filter_ad_hoc(Keyword.get(opts, :ad_hoc, :exclude)) |> repo().all()
    ordered_uuids = task_strategy_order(rows, strategy)

    case write_task_positions(ordered_uuids, Keyword.get(opts, :ad_hoc, :exclude)) do
      {:ok, count} ->
        log_strategy_reorder("task", strategy, :all, count, List.first(ordered_uuids), opts)
        :ok

      {:error, reason} ->
        log_reorder_db_error("task", ordered_uuids, opts)
        {:error, reason}
    end
  end

  # ---- permute-in-place path -----------------------------------

  defp permute_projects_by(_strategy, uuids, _is_template?, kind, opts)
       when is_list(uuids) and length(uuids) > @reorder_max_uuids do
    log_reorder_rejected(kind, :too_many_uuids, length(uuids), opts)
    {:error, :too_many_uuids}
  end

  defp permute_projects_by(strategy, uuids, is_template?, kind, opts) do
    unique_uuids = dedupe_uuids(uuids)

    case project_scope_check(is_template?, unique_uuids) do
      :empty ->
        :ok

      :ok ->
        rows =
          Project
          |> where([p], p.uuid in ^unique_uuids)
          |> repo().all()

        do_permute_in_place(
          Project,
          rows,
          project_strategy_order(rows, strategy),
          strategy,
          kind,
          opts
        )

      {:error, :wrong_scope} = err ->
        log_reorder_rejected(kind, :wrong_scope, length(unique_uuids), opts)
        err
    end
  end

  defp permute_tasks_by(_strategy, uuids, opts)
       when is_list(uuids) and length(uuids) > @reorder_max_uuids do
    log_reorder_rejected("task", :too_many_uuids, length(uuids), opts)
    {:error, :too_many_uuids}
  end

  defp permute_tasks_by(strategy, uuids, opts) do
    unique_uuids = dedupe_uuids(uuids)

    rows =
      Task
      |> where([t], t.uuid in ^unique_uuids)
      |> filter_ad_hoc(Keyword.get(opts, :ad_hoc, :exclude))
      |> repo().all()

    do_permute_in_place(
      Task,
      rows,
      task_strategy_order(rows, strategy),
      strategy,
      "task",
      opts
    )
  end

  defp do_permute_in_place(_schema, [], _ordered_uuids, _strategy, _kind, _opts), do: :ok
  defp do_permute_in_place(_schema, [_], _ordered_uuids, _strategy, _kind, _opts), do: :ok

  defp do_permute_in_place(schema, rows, ordered_uuids, strategy, kind, opts) do
    # `slots` are the positions the selected rows currently occupy,
    # in ascending order. `ordered_uuids` is the same set of uuids
    # in their target order (per strategy). Zipping the two assigns
    # each uuid to the i-th-smallest slot.
    slots = rows |> Enum.map(& &1.position) |> Enum.sort()

    # Untouched rows (DnD-default `position: 0`) collide here: two
    # selected rows with the same current position would receive the
    # same target position in phase 2 and one row's update would
    # silently overwrite the other's intent. Surface as
    # `:duplicate_positions` so the LV can direct the user to
    # "Reorder all" first (which normalises every row to 1..N).
    if slots != Enum.uniq(slots) do
      log_reorder_rejected(kind, :duplicate_positions, length(ordered_uuids), opts)
      {:error, :duplicate_positions}
    else
      pairs = Enum.zip(ordered_uuids, slots)

      case write_permutation(schema, pairs) do
        {:ok, count} ->
          log_strategy_reorder(
            kind,
            strategy,
            :selected,
            count,
            List.first(ordered_uuids),
            opts
          )

          :ok

        {:error, reason} ->
          log_reorder_db_error(kind, ordered_uuids, opts)
          {:error, reason}
      end
    end
  end

  # Two-phase write so the target positions never collide with the
  # rows still holding their pre-write values. Phase 1 stamps
  # negatives (no row currently holds a negative `position`, so the
  # space is empty); phase 2 writes the real target positions.
  #
  # Both phases write in `uuid`-sorted order so two concurrent
  # permute-in-place reorders take row locks in the same deterministic
  # order and can't deadlock against each other (each session would
  # otherwise lock its strategy's first row, then wait on the other's
  # — classic ABBA).
  defp write_permutation(schema, pairs) do
    write_order = Enum.sort_by(pairs, fn {uuid, _pos} -> uuid end)

    repo().transaction(fn ->
      Enum.with_index(write_order, 1)
      |> Enum.each(fn {{uuid, _pos}, idx} ->
        from(r in schema, where: r.uuid == ^uuid)
        |> repo().update_all(set: [position: -idx])
      end)

      Enum.reduce(write_order, 0, fn {uuid, pos}, total ->
        {n, _} =
          from(r in schema, where: r.uuid == ^uuid)
          |> repo().update_all(set: [position: pos])

        total + n
      end)
    end)
  end

  # ---- strategy implementations --------------------------------

  # `inserted_at` is `:utc_datetime` (second precision), so two rows
  # inserted in the same second tie on the primary sort. Each clause
  # below pre-sorts by `:uuid` first — `Enum.sort_by` is stable, so
  # rows with equal primary keys keep this secondary order. UUIDv7 is
  # itself chronological, so an ascending uuid pre-sort puts the newer
  # row last (used for `_asc` strategies) and a descending uuid pre-
  # sort puts it first (used for `_desc` strategies). Net effect on a
  # tie: newer row wins on `_desc`, older row wins on `_asc`.

  defp project_strategy_order(rows, :reverse),
    do: rows |> Enum.sort_by(& &1.position) |> Enum.reverse() |> Enum.map(& &1.uuid)

  defp project_strategy_order(rows, :name_asc) do
    rows
    |> Enum.sort_by(& &1.uuid)
    |> Enum.sort_by(&downcase_or_empty(&1.name))
    |> Enum.map(& &1.uuid)
  end

  defp project_strategy_order(rows, :name_desc) do
    rows
    |> Enum.sort_by(& &1.uuid, :desc)
    |> Enum.sort_by(&downcase_or_empty(&1.name), :desc)
    |> Enum.map(& &1.uuid)
  end

  defp project_strategy_order(rows, :created_asc) do
    rows
    |> Enum.sort_by(& &1.uuid)
    |> Enum.sort_by(& &1.inserted_at, DateTime)
    |> Enum.map(& &1.uuid)
  end

  defp project_strategy_order(rows, :created_desc) do
    rows
    |> Enum.sort_by(& &1.uuid, :desc)
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
    |> Enum.map(& &1.uuid)
  end

  defp task_strategy_order(rows, :reverse),
    do: rows |> Enum.sort_by(& &1.position) |> Enum.reverse() |> Enum.map(& &1.uuid)

  defp task_strategy_order(rows, :name_asc) do
    rows
    |> Enum.sort_by(& &1.uuid)
    |> Enum.sort_by(&downcase_or_empty(&1.title))
    |> Enum.map(& &1.uuid)
  end

  defp task_strategy_order(rows, :name_desc) do
    rows
    |> Enum.sort_by(& &1.uuid, :desc)
    |> Enum.sort_by(&downcase_or_empty(&1.title), :desc)
    |> Enum.map(& &1.uuid)
  end

  defp task_strategy_order(rows, :created_asc) do
    rows
    |> Enum.sort_by(& &1.uuid)
    |> Enum.sort_by(& &1.inserted_at, DateTime)
    |> Enum.map(& &1.uuid)
  end

  defp task_strategy_order(rows, :created_desc) do
    rows
    |> Enum.sort_by(& &1.uuid, :desc)
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
    |> Enum.map(& &1.uuid)
  end

  defp downcase_or_empty(nil), do: ""
  defp downcase_or_empty(s) when is_binary(s), do: String.downcase(s)

  # Bulk strategy reorders share the same action name as DnD reorders
  # (`<kind>.reordered`) so downstream readers (admin activity feed,
  # exports) can treat them as one event class. The `mechanism` /
  # `strategy` / `scope` metadata distinguishes them when needed.
  defp log_strategy_reorder(kind, strategy, scope, count, first_uuid, opts) do
    extra = Keyword.get(opts, :metadata, %{})

    log_activity(%{
      action: "#{kind}.reordered",
      mode: "manual",
      actor_uuid: opts[:actor_uuid],
      resource_type: kind,
      resource_uuid: first_uuid,
      metadata:
        Map.merge(
          %{
            "count" => count,
            "mechanism" => "strategy",
            "strategy" => Atom.to_string(strategy),
            "scope" => Atom.to_string(scope)
          },
          extra
        )
    })
  end

  @doc """
  Runs `fun` in a transaction holding the sub-project link lock that
  `link_subproject/2`, `move_project/2` and `create_subproject/3` take —
  for another writer that puts a project under another (a task turned into
  a sub-project) and must check the depth against the same tree. The lock
  is taken FIRST, before any row lock, as everywhere: one order, no
  deadlock. Answers `{:ok, value}` or `{:error, reason}` (a `rollback`).
  """
  @spec with_subproject_links_lock((-> term())) :: {:ok, term()} | {:error, term()}
  def with_subproject_links_lock(fun) when is_function(fun, 0) do
    repo().transaction(fn ->
      lock_subproject_links()
      fun.()
    end)
  end

  # The link lock `link_subproject/2` and `move_project/2` take (see
  # `@subproject_link_lock`), for `create_subproject/3`'s re-check.
  defp lock_subproject_links,
    do: repo().query!("SELECT pg_advisory_xact_lock($1)", [@subproject_link_lock])
end
