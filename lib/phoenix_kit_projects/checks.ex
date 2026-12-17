defmodule PhoenixKitProjects.Checks do
  @moduledoc """
  The conditions of a task (chain V31): lines a person ticks, "before it
  starts" (`"start"`) and "before it is closed" (`"finish"`), each ticked
  once with who and when. They belong to task rows only — never to a
  sub-project's row — and a task holds at most `limit/0`.

  This module owns the state rules and the writes; **who may** is the
  caller's (the LiveViews check roles, as for every write of this module).

  ## When a condition can change

    * a row of a template — a list can be edited, nothing can be ticked
      (`{:error, :template}`);
    * a row that is not `done`, with no task above it (`parent_uuid`) `done`
      — both can be done;
    * a row that is `done`, or sits under a `done` task — neither
      (`{:error, :closed}`). Unticking changes no status: the rule that holds
      a task back from moving forward is the transition's, not this
      module's.

  ## Ticks

  `tick/2` and `untick/2` take the locks in the order every writer of a
  project's list takes them — the project, then the row, then the condition
  — and read the condition again under them, so a tick never lands on a row
  that has moved or closed meanwhile. They write the history line
  themselves, after their own commit.

  ## Lists

  `replace/3` sets a task's whole list inside the caller's transaction and
  hands back what changed (`log_changes/2` writes it once that transaction
  has committed: core's activity log is written the moment it is called, so
  a line written before a rollback would be a lie). The row copies
  (`copy_rows/2`, `insert_defaults/2`) make rows with no ticks.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck, Project, Task}

  @limit 20
  @max_ancestor_hops 100

  @type reason :: :not_found | :stale | :template | :closed
  @type change :: %{required(String.t()) => String.t()}

  defp repo, do: RepoHelper.repo()

  @doc "The most conditions one task holds."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @typedoc "What `replace/3`, `tick/2` and `untick/2` refuse a person with."
  @type refusal :: :limit | :invalid | :closed | :template | :not_a_task | :stale | :not_found

  @doc """
  What a person is told when a write of conditions is refused: a list
  (`:limit`, `:invalid`), the task's state (`:closed`, `:template`,
  `:not_a_task`) or a screen that is old (`:stale`, `:not_found`).
  """
  @spec error_message(refusal()) :: String.t()
  def error_message(:limit),
    do: gettext("at most %{count} conditions are allowed", count: @limit)

  def error_message(:invalid),
    do:
      gettext("every condition needs a phase and a text of 1 to %{count} characters",
        count: AssignmentCheck.title_max()
      )

  def error_message(:closed),
    do: gettext("The task is done: its conditions can no longer be changed. Reopen it first.")

  def error_message(:template),
    do: gettext("The conditions of a template are not ticked: they are ticked in a project.")

  def error_message(:not_a_task),
    do: gettext("A sub-project has no conditions of its own.")

  def error_message(reason) when reason in [:stale, :not_found],
    do: gettext("The task has changed since this page was opened. Reload it and try again.")

  # ── Reads ───────────────────────────────────────────────────────────

  # `start` before `finish`, then the place in the phase. The two phase
  # names sort the other way round alphabetically, and the column holds
  # nothing else (a CHECK), so a descending sort is "start" first.
  @doc "A task's conditions: before it starts first, then before it is closed, each in its order."
  @spec list(binary()) :: [AssignmentCheck.t()]
  def list(assignment_uuid) when is_binary(assignment_uuid) do
    AssignmentCheck
    |> where([c], c.assignment_uuid == ^assignment_uuid)
    |> ordered()
    |> repo().all()
  end

  @doc """
  The conditions of several tasks in one read: `%{assignment_uuid => [condition]}`,
  each list in `list/1`'s order. A task with none is not a key.
  """
  @spec list_many([binary()]) :: %{binary() => [AssignmentCheck.t()]}
  def list_many([]), do: %{}

  def list_many(assignment_uuids) when is_list(assignment_uuids) do
    AssignmentCheck
    |> where([c], c.assignment_uuid in ^assignment_uuids)
    |> ordered()
    |> repo().all()
    |> Enum.group_by(& &1.assignment_uuid)
  end

  @doc "Whether the task has any condition."
  @spec any?(binary()) :: boolean()
  def any?(assignment_uuid) when is_binary(assignment_uuid) do
    repo().exists?(from(c in AssignmentCheck, where: c.assignment_uuid == ^assignment_uuid))
  end

  @doc "Whether any task of the project has a condition that is not ticked."
  @spec pending?(binary()) :: boolean()
  def pending?(project_uuid) when is_binary(project_uuid) do
    repo().exists?(
      from(c in AssignmentCheck,
        join: a in Assignment,
        on: a.uuid == c.assignment_uuid,
        where: a.project_uuid == ^project_uuid and is_nil(c.checked_at)
      )
    )
  end

  @doc """
  The conditions not ticked yet of every task of the project, in one read:
  `%{assignment_uuid => [condition]}`, each list in `list/1`'s order.
  """
  @spec pending(binary()) :: %{binary() => [AssignmentCheck.t()]}
  def pending(project_uuid) when is_binary(project_uuid) do
    from(c in AssignmentCheck,
      join: a in Assignment,
      on: a.uuid == c.assignment_uuid,
      where: a.project_uuid == ^project_uuid and is_nil(c.checked_at)
    )
    |> ordered()
    |> repo().all()
    |> Enum.group_by(& &1.assignment_uuid)
  end

  @doc """
  Who ticked, as a person's name: `%{user_uuid => name}` for the people
  behind the ticks of `checks`, in one read. A person who is gone, and an
  API key, are not keys: the caller says "someone".
  """
  @spec names([AssignmentCheck.t()]) :: %{binary() => String.t()}
  def names(checks) when is_list(checks) do
    case for(c <- checks, is_binary(c.checked_by_uuid), uniq: true, do: c.checked_by_uuid) do
      [] ->
        %{}

      uuids ->
        uuids
        |> Auth.get_users_by_uuids()
        |> Map.new(&{&1.uuid, User.display_name(&1)})
    end
  end

  defp ordered(query),
    do: order_by(query, [c], desc: c.phase, asc: c.position, asc: c.inserted_at, asc: c.uuid)

  # ── The list a person edits ─────────────────────────────────────────

  @doc """
  What a list of `%{uuid?, phase, title}` says, checked: `{:ok, [%{uuid, phase, title}]}`
  with the titles trimmed and an unknown or repeated `uuid` made `nil` (a new
  condition), or `{:error, :limit}` (over `limit/0`) / `{:error, :invalid}` (a
  phase that is neither `"start"` nor `"finish"`, a text outside 1–200
  characters, anything that is not a map).
  """
  @spec normalize(term()) ::
          {:ok, [%{uuid: binary() | nil, phase: String.t(), title: String.t()}]}
          | {:error, :limit | :invalid}
  def normalize(items) when is_list(items) and length(items) > @limit, do: {:error, :limit}

  def normalize(items) when is_list(items) do
    items
    |> Enum.reduce_while({[], MapSet.new()}, fn item, {acc, seen} ->
      case one(item, seen) do
        {:ok, entry, seen} -> {:cont, {[entry | acc], seen}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> {:error, :invalid}
      {acc, _seen} -> {:ok, Enum.reverse(acc)}
    end
  end

  def normalize(_items), do: {:error, :invalid}

  defp one(item, seen) when is_map(item) do
    phase = field(item, :phase)
    title = field(item, :title)

    if phase in AssignmentCheck.phases() and is_binary(title) and
         title_length(String.trim(title)) in 1..AssignmentCheck.title_max() do
      {uuid, seen} = take_uuid(field(item, :uuid), seen)
      {:ok, %{uuid: uuid, phase: phase, title: String.trim(title)}, seen}
    else
      :error
    end
  end

  defp one(_item, _seen), do: :error

  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> stringify(value)
      :error -> stringify(Map.get(map, Atom.to_string(key)))
    end
  end

  defp stringify(value) when is_atom(value) and not is_nil(value) and not is_boolean(value),
    do: Atom.to_string(value)

  defp stringify(value), do: value

  # The database counts characters, not grapheme clusters.
  defp title_length(title), do: title |> String.codepoints() |> length()

  defp take_uuid(value, seen) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        if MapSet.member?(seen, uuid), do: {nil, seen}, else: {uuid, MapSet.put(seen, uuid)}

      :error ->
        {nil, seen}
    end
  end

  defp take_uuid(_value, seen), do: {nil, seen}

  @doc """
  The defaults a library task keeps (`Task.checks`): `%{"phase", "title"}`
  maps, no uuids, checked like `normalize/1`.
  """
  @spec normalize_defaults(term()) ::
          {:ok, [%{String.t() => String.t()}]} | {:error, :limit | :invalid}
  def normalize_defaults(items) do
    with {:ok, entries} <- normalize(items) do
      {:ok, Enum.map(entries, &%{"phase" => &1.phase, "title" => &1.title})}
    end
  end

  @doc """
  Whether `items` is, as it stands, the task's list: the same conditions
  (uuid, phase, text) in the same order. A list that is not valid is never
  "the same". Read without a lock — it decides only whether a save needs the
  locks at all.
  """
  @spec unchanged?(binary(), term(), keyword()) :: boolean()
  def unchanged?(assignment_uuid, items, opts \\ []) do
    case normalize(items) do
      {:ok, wanted} ->
        current = list(assignment_uuid)
        same?(current, target(current, wanted, Keyword.get(opts, :known)))

      {:error, _} ->
        false
    end
  end

  # What the list is to become: the one sent, and — when the form says what
  # it saw (`known`) — the conditions it did not see, which stay where they
  # are: each keeps its place after the nearest condition above it in its
  # phase that the list still holds, so the order of the ones the form saw
  # and sent is all that is compared. Without `known` the list sent is the
  # whole list.
  defp target(_current, wanted, nil), do: wanted

  defp target(current, wanted, known) do
    seen = known |> List.wrap() |> Enum.flat_map(&uuid_list/1) |> MapSet.new()
    listed = for e <- wanted, e.uuid, into: MapSet.new(), do: e.uuid

    unseen =
      for c <- current,
          not MapSet.member?(seen, c.uuid),
          not MapSet.member?(listed, c.uuid),
          into: MapSet.new(),
          do: c.uuid

    if MapSet.size(unseen) == 0 do
      wanted
    else
      Enum.flat_map(AssignmentCheck.phases(), &weave_phase(&1, current, wanted, unseen))
    end
  end

  # One phase: the unseen conditions are tied to the nearest condition above
  # them that the list sent keeps in this phase (`nil`: the head), and
  # follow it wherever the list puts it.
  defp weave_phase(phase, current, wanted, unseen) do
    sent = Enum.filter(wanted, &(&1.phase == phase))
    kept = for e <- sent, e.uuid, into: MapSet.new(), do: e.uuid

    {_anchor, tied} =
      current
      |> Enum.filter(&(&1.phase == phase))
      |> Enum.reduce({nil, []}, fn c, {anchor, tied} ->
        cond do
          MapSet.member?(unseen, c.uuid) ->
            {anchor, [{anchor, %{uuid: c.uuid, phase: c.phase, title: c.title}} | tied]}

          MapSet.member?(kept, c.uuid) ->
            {c.uuid, tied}

          true ->
            {anchor, tied}
        end
      end)

    by_anchor = tied |> Enum.reverse() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    Map.get(by_anchor, nil, []) ++ Enum.flat_map(sent, &[&1 | Map.get(by_anchor, &1.uuid, [])])
  end

  defp uuid_list(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> [uuid]
      :error -> []
    end
  end

  defp same?(current, wanted) do
    Enum.map(current, &{&1.uuid, &1.phase, &1.title}) ==
      wanted |> positioned() |> Enum.map(fn {e, _} -> {e.uuid, e.phase, e.title} end)
  end

  # Each condition with its place in its phase, `start` first and then
  # `finish`; the order inside a phase is the list's.
  defp positioned(wanted) do
    for phase <- AssignmentCheck.phases(),
        entries = Enum.filter(wanted, &(&1.phase == phase)),
        {entry, index} <- Enum.with_index(entries),
        do: {entry, index}
  end

  @doc """
  Sets the task's whole list to `items` (`[%{uuid?, phase, title}]`, in the
  order shown), **inside the caller's transaction**, with the caller's locks
  held (`Projects.update_assignment_form/3` takes them: the project, then the
  row). A condition named by `uuid` keeps its tick through a rename and a
  move; one left out is deleted; one with no (or an unknown) `uuid` is new.
  Every write is scoped to this task, so a `uuid` of another task's
  condition is just a new one.

  Answers `{:ok, changes}` — what to write to the history after the outer
  commit (`log_changes/2`); `[]` when the list is the one the task has, which
  is `:ok` whatever the task's state — or the reason it was refused:
  `:limit`, `:invalid`, `:closed` (the task is done, or under one that is),
  `:not_a_task` (the row is a sub-project's and `items` is not empty),
  `:not_found` (the row is gone). The caller rolls back on an error.

  A condition moved to the other phase loses its tick: "before it starts"
  and "before it is closed" are different confirmations. A rename or a move
  inside the phase keeps it.

  `opts`: `:known` — the uuids of the conditions the form saw. With it only
  a condition in `known` and missing from `items` is deleted; one it did not
  see (added since) stays where it is — after the condition above it that
  the list keeps — and does not count when the order is compared. Without it
  `items` is the whole list.
  """
  @spec replace(Assignment.t(), term(), keyword()) ::
          {:ok, [change()]}
          | {:error, :limit | :invalid | :closed | :not_a_task | :not_found}
  def replace(%Assignment{} = assignment, items, opts \\ []) do
    with {:ok, wanted} <- normalize(items) do
      current = list(assignment.uuid)
      wanted = target(current, wanted, Keyword.get(opts, :known))

      cond do
        length(wanted) > @limit ->
          {:error, :limit}

        same?(current, wanted) ->
          {:ok, []}

        true ->
          with :ok <- writable(assignment, wanted), do: {:ok, write(assignment, current, wanted)}
      end
    end
  end

  # The row as it stands under the caller's lock, not the caller's struct.
  defp writable(%Assignment{uuid: uuid}, wanted) do
    case repo().one(from(a in Assignment, where: a.uuid == ^uuid)) do
      nil ->
        {:error, :not_found}

      %Assignment{child_project_uuid: child} when is_binary(child) and wanted != [] ->
        {:error, :not_a_task}

      %Assignment{} = row ->
        if closed?(row), do: {:error, :closed}, else: :ok
    end
  end

  defp write(%Assignment{uuid: assignment_uuid}, current, wanted) do
    now = now()
    by_uuid = Map.new(current, &{&1.uuid, &1})

    {kept, fresh} =
      wanted
      |> positioned()
      |> Enum.split_with(fn {e, _} -> e.uuid && Map.has_key?(by_uuid, e.uuid) end)

    kept_uuids = MapSet.new(kept, fn {e, _} -> e.uuid end)
    gone = Enum.reject(current, &MapSet.member?(kept_uuids, &1.uuid))

    delete_rows(assignment_uuid, gone)
    update_rows(assignment_uuid, kept, by_uuid, now)
    insert_rows(assignment_uuid, Enum.map(fresh, fn {e, i} -> {e.phase, e.title, i} end), now)

    changes(gone, kept, fresh, by_uuid, current)
  end

  defp delete_rows(_assignment_uuid, []), do: :ok

  defp delete_rows(assignment_uuid, gone) do
    uuids = Enum.map(gone, & &1.uuid)

    repo().delete_all(
      from(c in AssignmentCheck,
        where: c.assignment_uuid == ^assignment_uuid and c.uuid in ^uuids
      )
    )
  end

  defp update_rows(assignment_uuid, kept, by_uuid, now) do
    for {entry, index} <- kept,
        old = Map.fetch!(by_uuid, entry.uuid),
        {old.phase, old.title, old.position} != {entry.phase, entry.title, index} do
      repo().update_all(
        from(c in AssignmentCheck,
          where: c.assignment_uuid == ^assignment_uuid and c.uuid == ^entry.uuid
        ),
        set: update_set(old, entry, index, now)
      )
    end

    :ok
  end

  # A move to the other phase is another confirmation: the tick is dropped.
  defp update_set(old, entry, index, now) do
    base = [phase: entry.phase, title: entry.title, position: index, updated_at: now]

    if old.phase == entry.phase,
      do: base,
      else: base ++ [checked_at: nil, checked_by_uuid: nil, checked_by_key_uuid: nil]
  end

  defp changes(gone, kept, fresh, by_uuid, current) do
    removed = for c <- gone, do: %{"op" => "removed", "phase" => c.phase, "title" => c.title}
    added = for {e, _} <- fresh, do: %{"op" => "added", "phase" => e.phase, "title" => e.title}
    edited = Enum.flat_map(kept, fn {e, _} -> edits(Map.fetch!(by_uuid, e.uuid), e) end)

    removed ++ added ++ edited ++ reordered(current, kept, by_uuid)
  end

  defp edits(old, e) do
    renamed =
      if old.title != e.title,
        do: [%{"op" => "renamed", "phase" => e.phase, "from" => old.title, "title" => e.title}],
        else: []

    moved =
      if old.phase != e.phase,
        do: [%{"op" => "moved", "from" => old.phase, "phase" => e.phase, "title" => e.title}],
        else: []

    renamed ++ moved
  end

  # Only the conditions that stayed in their phase are compared: a removal
  # shifts the rest's numbers without changing who comes before whom.
  defp reordered(current, kept, by_uuid) do
    stayed =
      for {e, _} <- kept,
          Map.fetch!(by_uuid, e.uuid).phase == e.phase,
          into: MapSet.new(),
          do: e.uuid

    was = for c <- current, MapSet.member?(stayed, c.uuid), do: c.uuid
    now = for {e, _} <- kept, MapSet.member?(stayed, e.uuid), do: e.uuid

    if was == now, do: [], else: [%{"op" => "reordered"}]
  end

  # ── Ticks ───────────────────────────────────────────────────────────

  @doc """
  Ticks a condition: who (`:actor_uuid`, a person, or `:key_uuid`, an API
  key) and when are written with it. `opts` **must** carry `:assignment_uuid`,
  the task the caller sees the condition on. Already ticked: the tick as it
  was, nothing written, nothing logged.

  Errors: `:not_found` (no such condition, or a uuid that is none),
  `:stale` (the condition is gone, is not this task's, or its task now sits
  in another project — the screen the caller acted on is old), `:template`,
  `:closed`, or the changeset of a write the database refused. Once the tick
  has committed the pages of the project are told (`:assignment_updated`).
  """
  @spec tick(term(), keyword()) ::
          {:ok, AssignmentCheck.t()} | {:error, reason() | Ecto.Changeset.t()}
  def tick(check_uuid, opts), do: set_tick(check_uuid, opts, :tick)

  @doc "Unticks a condition. Same rules and errors as `tick/2`; not ticked: nothing written."
  @spec untick(term(), keyword()) ::
          {:ok, AssignmentCheck.t()} | {:error, reason() | Ecto.Changeset.t()}
  def untick(check_uuid, opts), do: set_tick(check_uuid, opts, :untick)

  defp set_tick(check_uuid, opts, mode) do
    assignment_uuid = Keyword.fetch!(opts, :assignment_uuid)

    with {:ok, check_uuid} <- cast_uuid(check_uuid),
         {:ok, assignment_uuid} <- cast_uuid(assignment_uuid),
         {:ok, project_uuid} <- seen_project(check_uuid) do
      tick_seen(check_uuid, assignment_uuid, project_uuid, mode, opts)
    end
  end

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  # Read with no lock: the condition, its row, the row's project — which
  # project to lock. Everything is read again under the locks.
  defp seen_project(check_uuid) do
    from(c in AssignmentCheck,
      join: a in Assignment,
      on: a.uuid == c.assignment_uuid,
      where: c.uuid == ^check_uuid,
      select: a.project_uuid
    )
    |> repo().one()
    |> case do
      nil -> {:error, :not_found}
      project_uuid -> {:ok, project_uuid}
    end
  end

  @doc false
  # The locked half of `tick/2` / `untick/2`, for the project the caller read
  # the condition's row in. Public so a test can say the row has moved since.
  @spec tick_seen(binary(), binary(), binary(), :tick | :untick, keyword()) ::
          {:ok, AssignmentCheck.t()} | {:error, reason() | Ecto.Changeset.t()}
  def tick_seen(check_uuid, assignment_uuid, seen_project_uuid, mode, opts) do
    repo().transaction(fn ->
      locked_tick(check_uuid, assignment_uuid, seen_project_uuid, mode, opts)
    end)
    |> case do
      {:ok, {check, changed?, meta}} ->
        if changed? do
          log_tick(mode, check, meta, opts)
          broadcast(check.assignment_uuid, meta.project_uuid)
        end

        {:ok, check}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Project, then the row, then the condition: the order of every writer of
  # the list, and of a status change.
  defp locked_tick(check_uuid, assignment_uuid, seen_project_uuid, mode, opts) do
    template? =
      repo().one(
        from(p in Project,
          where: p.uuid == ^seen_project_uuid,
          select: p.is_template,
          lock: "FOR NO KEY UPDATE"
        )
      )

    row =
      repo().one(
        from(a in Assignment, where: a.uuid == ^assignment_uuid, lock: "FOR NO KEY UPDATE")
      )

    check =
      row &&
        repo().one(
          from(c in AssignmentCheck,
            where: c.uuid == ^check_uuid and c.assignment_uuid == ^row.uuid,
            lock: "FOR NO KEY UPDATE"
          )
        )

    cond do
      is_nil(template?) or is_nil(row) or is_nil(check) -> repo().rollback(:stale)
      row.project_uuid != seen_project_uuid -> repo().rollback(:stale)
      template? -> repo().rollback(:template)
      closed?(row) -> repo().rollback(:closed)
      true -> apply_tick(mode, check, row, opts)
    end
  end

  defp apply_tick(:tick, %AssignmentCheck{checked_at: at} = check, row, _opts)
       when not is_nil(at),
       do: {check, false, meta(row)}

  defp apply_tick(:untick, %AssignmentCheck{checked_at: nil} = check, row, _opts),
    do: {check, false, meta(row)}

  defp apply_tick(mode, check, row, opts) do
    set =
      case mode do
        :tick ->
          [
            checked_at: now(),
            checked_by_uuid: Keyword.get(opts, :actor_uuid),
            checked_by_key_uuid: Keyword.get(opts, :key_uuid)
          ]

        :untick ->
          [checked_at: nil, checked_by_uuid: nil, checked_by_key_uuid: nil]
      end

    case check
         |> Ecto.Changeset.change(Keyword.put(set, :updated_at, now()))
         |> repo().update() do
      {:ok, updated} -> {updated, true, meta(row)}
      {:error, changeset} -> repo().rollback(changeset)
    end
  end

  defp meta(%Assignment{} = row) do
    %{project_uuid: row.project_uuid, task: row |> repo().preload(:task) |> Assignment.label()}
  end

  defp log_tick(mode, check, meta, opts) do
    action = if mode == :tick, do: "projects.check_ticked", else: "projects.check_unticked"

    Activity.log(action,
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "assignment",
      resource_uuid: check.assignment_uuid,
      tell: false,
      metadata:
        %{
          "task" => meta.task,
          "project_uuid" => meta.project_uuid,
          "check_uuid" => check.uuid,
          "phase" => check.phase,
          "title" => check.title
        }
        |> via(Keyword.get(opts, :key_uuid))
    )

    :ok
  end

  defp via(meta, nil), do: meta
  defp via(meta, key_uuid), do: Map.merge(meta, %{"via" => "api", "api_key" => key_uuid})

  @doc """
  Writes the history line of a `replace/3` — once, after the transaction it
  ran in has committed, and tells the pages of the project (`:assignment_updated`;
  `broadcast: false` when the caller does, as `update_assignment_form/3`
  does for its own save). `opts`: `:assignment` (the task), `:actor_uuid`.
  No changes, no line, no event.
  """
  @spec log_changes([change()], keyword()) :: :ok
  def log_changes([], _opts), do: :ok

  def log_changes(changes, opts) when is_list(changes) do
    %Assignment{} = assignment = Keyword.fetch!(opts, :assignment)

    Activity.log("projects.checks_changed",
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "assignment",
      resource_uuid: assignment.uuid,
      tell: false,
      metadata: %{
        "task" => assignment |> repo().preload(:task) |> Assignment.label(),
        "project_uuid" => assignment.project_uuid,
        "checks" => changes
      }
    )

    if Keyword.get(opts, :broadcast, true),
      do: broadcast(assignment.uuid, assignment.project_uuid)

    :ok
  end

  defp broadcast(assignment_uuid, project_uuid) do
    ProjectsPubSub.broadcast_assignment(:assignment_updated, %{
      uuid: assignment_uuid,
      project_uuid: project_uuid
    })
  end

  # ── States ──────────────────────────────────────────────────────────

  @doc """
  Whether the task is closed to its conditions: it is done, or a task above
  it is (`{:error, :closed}`). Read as it is stored now.
  """
  @spec closed?(Assignment.t()) :: boolean()
  def closed?(%Assignment{status: "done"}), do: true
  def closed?(%Assignment{parent_uuid: nil}), do: false
  def closed?(%Assignment{parent_uuid: parent}), do: ancestor_done?(parent, @max_ancestor_hops)

  @doc """
  The uuids of the rows that are closed to their conditions among `rows`
  (done, or under a done row of the same list), for a page that draws many
  rows without a read for each.
  """
  @spec closed_uuids([Assignment.t()]) :: MapSet.t(binary())
  def closed_uuids(rows) when is_list(rows) do
    by_uuid = Map.new(rows, &{&1.uuid, &1})

    for row <- rows,
        closed_in?(row, by_uuid, @max_ancestor_hops),
        into: MapSet.new(),
        do: row.uuid
  end

  defp closed_in?(_row, _by_uuid, 0), do: false
  defp closed_in?(%{status: "done"}, _by_uuid, _hops), do: true
  defp closed_in?(%{parent_uuid: nil}, _by_uuid, _hops), do: false

  defp closed_in?(%{parent_uuid: parent}, by_uuid, hops) do
    case Map.fetch(by_uuid, parent) do
      {:ok, above} -> closed_in?(above, by_uuid, hops - 1)
      :error -> false
    end
  end

  defp ancestor_done?(_uuid, 0), do: false

  defp ancestor_done?(uuid, hops) do
    case repo().one(
           from(a in Assignment, where: a.uuid == ^uuid, select: {a.status, a.parent_uuid})
         ) do
      nil -> false
      {"done", _parent} -> true
      {_status, nil} -> false
      {_status, parent} -> ancestor_done?(parent, hops - 1)
    end
  end

  # ── Copies: rows with no ticks, inside the caller's transaction ─────

  @doc """
  Copies the conditions of the task `from_uuid` onto the task `to_uuid`,
  with no ticks. Inside the caller's transaction; the target is a new row,
  so no state is judged.
  """
  @spec copy_rows(binary(), binary()) :: :ok
  def copy_rows(from_uuid, to_uuid) when is_binary(from_uuid) and is_binary(to_uuid) do
    repo().insert_all(
      AssignmentCheck,
      from(c in AssignmentCheck,
        where: c.assignment_uuid == ^from_uuid,
        select: %{
          assignment_uuid: type(^to_uuid, UUIDv7),
          phase: c.phase,
          title: c.title,
          position: c.position
        }
      )
    )

    :ok
  end

  @doc """
  Gives the task `to_uuid` the conditions of a library task (`%Task{}`, its
  `checks`) or of a list of `%{"phase", "title"}` (what a form sends), with
  no ticks. Inside the caller's transaction. `{:error, :limit | :invalid}`
  when the list is not valid; the caller rolls back.
  """
  @spec insert_defaults(Task.t() | term(), binary()) :: :ok | {:error, :limit | :invalid}
  def insert_defaults(%Task{checks: checks}, to_uuid), do: insert_defaults(checks, to_uuid)

  def insert_defaults(items, to_uuid) when is_binary(to_uuid) do
    with {:ok, wanted} <- normalize(items) do
      rows = for {e, index} <- positioned(wanted), do: {e.phase, e.title, index}
      insert_rows(to_uuid, rows, now())
    end
  end

  defp insert_rows(_assignment_uuid, [], _now), do: :ok

  defp insert_rows(assignment_uuid, rows, now) do
    repo().insert_all(
      AssignmentCheck,
      for(
        {phase, title, position} <- rows,
        do: %{
          uuid: UUIDv7.generate(),
          assignment_uuid: assignment_uuid,
          phase: phase,
          title: title,
          position: position,
          inserted_at: now,
          updated_at: now
        }
      )
    )

    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
