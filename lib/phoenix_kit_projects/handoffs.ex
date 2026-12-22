defmodule PhoenixKitProjects.Handoffs do
  @moduledoc """
  What a task's status change means for the people around it.

  Every path that changes a task's status already announces it in one of two
  places — `Projects` (a status written directly: the page, the form, the API,
  a sub-project's rollup) and `Outline` (the rows the tick rules move) — and
  both call `status_changed/2` after the write. Here:

    * **A row nobody logged gets its history line.** The tick rules and the
      rollups move rows no caller logged (`cause: :auto`): they are written
      as `auto` activity, attributed to whoever's change set them off.
    * **"Your turn"** (`projects.assignment_ready`). A task is *ready* when it
      is still to do, every task it depends on is done, and so is everything
      every task above it depends on. When a task is done, the tasks that
      wait on it — and the subtasks under those — that became ready tell
      their assignee. Never inferred from the list's order: a dependency is
      the only "after" there is (the panel, 2026-10-25). Work already in
      progress that was waiting on it (put on hold by a reopen, or started
      early) is told it can go on (`"resume"`).
    * **"On hold"** (`projects.assignment_on_hold`). A done task reopened
      while something that waits on it is in progress tells that assignee.

  `project_started/1` tells the assignees of the tasks that are ready when a
  project starts — one notice per person, naming the first and counting the
  rest.

  The project is read in two statements (its rows with their names, its
  dependencies) per write, however many rows the write moved
  (`statuses_changed/2`), and the rules run in memory; then one assignment
  read per person told. Nothing here raises into the writer: a change is
  never lost to a notice.
  """

  import Ecto.Query

  require Logger

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{Activity, Actor, AssigneeAccess, AssigneeSet, Gate, Notices}
  alias PhoenixKitProjects.{Order, Outline, People, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Dependency, Project}

  @type change :: %{uuid: binary(), project_uuid: binary(), from: term(), to: term()}

  @batch :projects_handoff_batch
  @overrides :projects_handoff_overrides

  # Deeper than any real outline; a guard against a cycle the database
  # trigger should already make impossible.
  @max_depth 100

  @doc """
  Reacts to one task's status change. `cause` is `:direct` (the caller logs
  the change itself) or `:auto` (tick rules, rollups: logged here).
  """
  @spec status_changed(change(), :direct | :auto) :: :ok
  def status_changed(change, cause), do: statuses_changed([change], cause)

  @doc """
  Reacts to the status changes one write made — a tick that moved a parent
  and ten subtasks is one call: the project is read once, and each person is
  told once, however many of the changes concern them.
  """
  @spec statuses_changed([change()], :direct | :auto) :: :ok
  def statuses_changed([], _cause), do: :ok

  def statuses_changed(changes, cause) when is_list(changes) do
    tagged = Enum.map(changes, &{&1, cause})

    case Process.get(@batch) do
      buffered when is_list(buffered) -> Process.put(@batch, buffered ++ tagged)
      # A write of its own is a batch of one: what it opens is told with it.
      _ -> batch(fn -> Process.put(@batch, tagged) end)
    end

    :ok
  end

  @doc """
  Runs `fun` as one write: the status changes announced inside it — the
  caller's own and the rows the tick rules moved with it, which announce
  first — are reacted to together when it returns, so a person told about
  the subtask and its parent is told once. Nested calls join the outer one;
  an exception drops what was collected.
  """
  @spec batch((-> result)) :: result when result: term()
  def batch(fun) when is_function(fun, 0) do
    if is_list(Process.get(@batch)) do
      fun.()
    else
      Process.put(@batch, [])

      result =
        try do
          fun.()
        rescue
          error ->
            Process.delete(@batch)
            reraise error, __STACKTRACE__
        catch
          kind, reason ->
            Process.delete(@batch)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      open_blocks_safely()
      run(Process.delete(@batch) || [])
      result
    end
  end

  # ── Into a block, and on to the next step ───────────────────────────
  #
  # Under `assignee_access` the people in a block cannot release its steps,
  # so the turn enters the block for them: the steps nothing stands before
  # are released, in the blocks inside it too, and their people told. Two
  # ways in. The block's row BECOMES READY, its last predecessor closed
  # (`ready_blocks/3`; a copy of a template is born "can be started",
  # so no status of its own moves). Or a waiting block row is released, by
  # the hand-over dialog or by hand (`open_blocks/1`).
  #
  # The turn passes to ordinary steps the same way, whoever closes and
  # wherever: a waiting row whose last open predecessor was just done is
  # released (`pass_on/1`). A page that may offer it in a dialog holds it
  # instead, and the dialog's answer decides.

  @held :projects_handoff_held_blocks
  # What a step's history says once it has been let go or put back: such a
  # step is not released by the block a second time.
  @moved ~w(projects.assignment_made_ready projects.assignment_made_idle
            projects.assignment_ready projects.assignment_started
            projects.assignment_completed projects.assignment_reopened)

  @typedoc """
  A block whose turn has come and waits for the page: its row in the parent
  (`link_uuid`), the block, and the row's own "your turn" notice, unsent.
  """
  @type held_block :: %{
          required(:link_uuid) => binary(),
          required(:child_uuid) => binary(),
          optional(:status) => String.t(),
          optional(:notice) => [{map(), map()}],
          optional(:actor) => binary() | nil
        }

  @typedoc """
  A waiting row whose turn has come and waits for the page: the row, its
  project, and the comment to send with its release.
  """
  @type held_step :: %{
          required(:step_uuid) => binary(),
          required(:project_uuid) => binary(),
          optional(:note) => String.t() | nil
        }

  @type held :: held_block() | held_step()

  @doc """
  Runs `fun` and returns `{result, held}`: the blocks and waiting rows under
  `assignee_access` whose turn came while it ran, none of them entered,
  released or told yet. A page that may ask about them wraps the step in
  it, leaves to its dialog what the dialog asks about and enters the rest
  at once (`enter/1`). Outside a wrapper it happens straight away.
  """
  @spec holding_blocks((-> result)) :: {result, [held()]} when result: term()
  def holding_blocks(fun) when is_function(fun, 0) do
    previous = Process.get(@held)
    Process.put(@held, [])

    try do
      result = fun.()
      {result, Process.get(@held) || []}
    after
      if is_nil(previous), do: Process.delete(@held), else: Process.put(@held, previous)
    end
  end

  @doc """
  Gives back what a nested `holding_blocks/1` collected to the one around
  it; with none, enters it.
  """
  @spec hold_back([held()]) :: :ok
  def hold_back(blocks) do
    case Process.get(@held) do
      held when is_list(held) ->
        Process.put(@held, held ++ blocks)
        :ok

      _ ->
        enter(blocks)
    end
  end

  @doc """
  Enters held blocks and releases held rows, unless what held them up has
  changed meanwhile: a block row put back to waiting, a predecessor
  reopened. One pass: a person on two of the steps is told once. A failure
  is logged, never raised.
  """
  @spec enter([held()]) :: :ok
  def enter([]), do: :ok

  def enter(blocks) when is_list(blocks) do
    batch(fn -> Enum.each(blocks, &enter_one/1) end)
    :ok
  end

  @doc """
  Whether nothing stands before `row` now, in its project or in the blocks
  above it (dependencies and parents, whatever the strict order says).
  False on a failed read.
  """
  @spec in_turn?(map()) :: boolean()
  def in_turn?(%{project_uuid: project_uuid} = row) do
    in_turn(project_uuid, [row]) != []
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp enter_one(%{step_uuid: uuid, project_uuid: project_uuid} = step) do
    shape = load(project_uuid)

    with %{status: "waiting"} = row <- Map.get(shape.rows, uuid),
         true <- clear?(uuid, shape, 0),
         [_] <- in_turn(project_uuid, [row]) do
      release_step(project_uuid, row, Map.get(step, :note))
    end

    :ok
  rescue
    error ->
      Logger.warning("[Projects] releasing a step failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  defp enter_one(%{link_uuid: link_uuid, child_uuid: child} = block) do
    case Projects.get_assignment(link_uuid) do
      %Assignment{status: status} when status in ["todo", "in_progress"] ->
        tell(Map.get(block, :notice, []), "projects.assignment_ready", Map.get(block, :actor))
        open_block(link_uuid, child, Map.get(block, :note))

      _ ->
        :ok
    end
  rescue
    error ->
      Logger.warning("[Projects] entering a block failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  # Nothing here raises into the writer, and a failure never leaves the
  # batch collecting.
  defp open_blocks_safely do
    open_blocks(0)
  rescue
    error ->
      Logger.warning("[Projects] opening blocks failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  # What the changes open. Released by someone (`:direct`): written while the batch still collects,
  # so each person is told once; nested releases come round this loop.
  defp open_blocks(seen) do
    changes = Process.get(@batch) || []

    case Enum.drop(changes, seen) do
      [] ->
        :ok

      new ->
        Enum.each(new, fn change ->
          open_released(change)
          pass_on(change)
        end)

        open_blocks(length(changes))
    end
  end

  defp open_released({%{from: "waiting", to: to, uuid: uuid}, :direct})
       when to in ["todo", "in_progress"] do
    case Projects.get_assignment(uuid) do
      %Assignment{child_project_uuid: child} when is_binary(child) ->
        open_block(uuid, child, nil)

      _ ->
        :ok
    end
  end

  defp open_released(_change), do: :ok

  # The waiting rows this one was the last to hold up: released at once, or
  # handed to the page that is there to ask about them.
  defp pass_on({%{to: "done", uuid: uuid, project_uuid: project_uuid}, _cause}) do
    if AssigneeAccess.flagged?(project_uuid) do
      shape = load(project_uuid)

      rows =
        uuid
        |> waiting_on(shape)
        |> Enum.filter(&(&1.status == "waiting" and clear?(&1.uuid, shape, 0)))
        |> Enum.uniq_by(& &1.uuid)
        |> Enum.sort_by(& &1.position)

      project_uuid
      |> in_turn(rows)
      |> release_or_hold(project_uuid)
    end

    :ok
  end

  defp pass_on(_change), do: :ok

  defp release_or_hold(rows, project_uuid) do
    case Process.get(@held) do
      held when is_list(held) ->
        steps = Enum.map(rows, &%{step_uuid: &1.uuid, project_uuid: project_uuid})
        Process.put(@held, held ++ steps)

      _ ->
        Enum.each(rows, &release_step(project_uuid, &1, nil))
    end
  end

  # The block rows the tasks just done were the last to hold. A "waiting"
  # one is left to the hand-over dialog; a ready one stays ready however
  # often its predecessor is reopened and closed, and a step is released
  # once in its life (`moved_before?/1`), so nothing is done or told twice.
  defp ready_blocks(project_uuid, changes, shape) do
    ready =
      for(
        %{to: "done", uuid: uuid} <- changes,
        row <- waiting_on(uuid, shape),
        entered?(row, shape),
        do: row
      )
      |> Enum.uniq_by(& &1.uuid)

    project_uuid
    |> in_turn(ready)
    |> Enum.map(&%{link_uuid: &1.uuid, child_uuid: &1.child_project_uuid, status: &1.status})
  end

  # Those of `blocks` a page holding them may ask about: not started, under
  # the flag, entering them would still release something (a block opened
  # earlier must not be shown as waiting again), and a page is there to ask.
  defp askable(blocks) do
    if is_list(Process.get(@held)),
      do:
        Enum.filter(blocks, fn block ->
          block.status == "todo" and AssigneeAccess.flagged?(block.child_uuid) and
            releases?(block.child_uuid)
        end),
      else: []
  end

  defp releasable?(project_uuid, uuid) do
    case Projects.get_assignment(uuid) do
      %Assignment{} = a -> not held_by_order?(project_uuid, a) and not moved_before?(uuid)
      nil -> false
    end
  end

  # Whether `release_first/2` would let at least one step go.
  defp releases?(project_uuid) do
    shape = load(project_uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&clear?(&1.uuid, shape, 0))
    |> Enum.any?(fn
      %{status: "waiting", uuid: uuid} ->
        releasable?(project_uuid, uuid)

      row ->
        entered?(row, shape) and releases?(row.child_project_uuid)
    end)
  end

  defp enter_or_hold(blocks, asking, notices, actor) do
    if asking != [] do
      held =
        Enum.map(asking, fn block ->
          mine = Enum.filter(notices, fn {row, _} -> row.uuid == block.link_uuid end)
          block |> Map.put(:notice, mine) |> Map.put(:actor, actor)
        end)

      Process.put(@held, (Process.get(@held) || []) ++ held)
    end

    enter(blocks -- asking)
  end

  # Of `rows`, those nothing stands before in the blocks above either: a step
  # closed early inside a block that is not ready opens nothing ahead of it.
  defp in_turn(_project_uuid, []), do: []

  defp in_turn(project_uuid, rows) do
    ctx = %{project_uuid: project_uuid, order: Order.load(project_uuid)}
    Enum.filter(rows, &Order.clear?(&1, ctx))
  end

  # A block row the turn is in or may enter: nothing in its project stands
  # before it.
  defp entered?(%{child_project_uuid: child, status: status} = row, shape)
       when is_binary(child) and status in ["todo", "in_progress"],
       do: clear?(row.uuid, shape, 0)

  defp entered?(_row, _shape), do: false

  # The block of row `link_uuid`; the row's note goes along, else the note
  # of the block around it. The flag is asked of the block itself: it may
  # sit on it or above.
  defp open_block(link_uuid, child, outer_note) do
    if AssigneeAccess.flagged?(child) do
      note = get_in(Process.get(@overrides) || %{}, [link_uuid, :note])
      release_first(child, if(note in [nil, ""], do: outer_note, else: note))
    end

    :ok
  rescue
    error ->
      Logger.warning("[Projects] opening a block failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  # The waiting steps of `project_uuid` nothing stands before, and the way
  # into the blocks inside it that nothing stands before either.
  defp release_first(project_uuid, note) do
    shape = load(project_uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&clear?(&1.uuid, shape, 0))
    |> Enum.sort_by(& &1.position)
    |> Enum.each(fn
      %{status: "waiting"} = row ->
        release_step(project_uuid, row, note)

      row ->
        if entered?(row, shape), do: open_block(row.uuid, row.child_project_uuid, note)
    end)
  end

  @doc """
  The waiting steps that opening the block `project_uuid` would release,
  those of the blocks opened with it included — whose people are told
  (`release_first/2`'s rows, read without writing). Empty without the flag.
  Never raises: empty on a failure.
  """
  @spec first_steps(binary()) :: [map()]
  def first_steps(project_uuid) do
    if AssigneeAccess.flagged?(project_uuid), do: steps_in(project_uuid), else: []
  rescue
    error ->
      Logger.warning("[Projects] first-steps read failed: #{inspect(error.__struct__)}")
      []
  catch
    :exit, _ -> []
  end

  defp steps_in(project_uuid) do
    shape = load(project_uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&clear?(&1.uuid, shape, 0))
    |> Enum.sort_by(& &1.position)
    |> Enum.map(&Map.put(&1, :project_uuid, project_uuid))
    |> Enum.flat_map(fn
      %{status: "waiting"} = row ->
        cond do
          moved_before?(row.uuid) -> []
          is_binary(row.child_project_uuid) -> [row | first_steps(row.child_project_uuid)]
          true -> [row]
        end

      row ->
        if entered?(row, shape), do: first_steps(row.child_project_uuid), else: []
    end)
  end

  # The history line is this release's own: nobody else logs it.
  defp release_step(project_uuid, %{uuid: uuid, label: label}, note) do
    if note do
      overrides = Process.get(@overrides) || %{}
      Process.put(@overrides, Map.put_new(overrides, uuid, %{note: note}))
    end

    with %Assignment{status: "waiting"} = a <- Projects.get_assignment(uuid),
         false <- held_by_order?(project_uuid, a),
         false <- moved_before?(uuid),
         {:ok, _} <-
           Projects.update_assignment_status(a, %{status: "todo"}, expect: "waiting") do
      Activity.log("projects.assignment_made_ready",
        actor_uuid: Actor.get(),
        resource_type: "assignment",
        resource_uuid: uuid,
        tell: false,
        metadata: %{"task" => label, "project_uuid" => project_uuid, "auto" => true}
      )
    end
  end

  @doc "Whether the row was let go or put back once: a Done does not release it again."
  @spec moved_before?(binary()) :: boolean()
  def moved_before?(uuid) do
    from(e in PhoenixKit.Activity.Entry,
      where: e.resource_type == "assignment" and e.resource_uuid == ^uuid and e.action in @moved
    )
    |> RepoHelper.repo().exists?()
  end

  # The strict order also holds a step on what the block's row waits on (a
  # block released by hand before its turn): nobody is told to start what
  # Start would refuse.
  defp held_by_order?(project_uuid, a) do
    project_uuid
    |> Gate.transition_refusals(a, "in_progress")
    |> Enum.any?(&(&1.kind == :order))
  end

  @doc """
  Runs `fun` with per-task choices for the notices it causes, keyed by the
  task's uuid: `:only` — the people (user uuids) who may be told about that
  task, the rest left out (nil: everyone it would tell); `:note` — words
  that ride along in the notice ("the client is home after 17:00"). What
  the project page's "next up" dialog sets: who to tell, and what.
  """
  @spec with_overrides(%{binary() => map()}, (-> result)) :: result when result: term()
  def with_overrides(overrides, fun) when is_map(overrides) and is_function(fun, 0) do
    previous = Process.get(@overrides)
    Process.put(@overrides, overrides)

    try do
      fun.()
    after
      if previous, do: Process.put(@overrides, previous), else: Process.delete(@overrides)
    end
  end

  @doc """
  Drops what the current `batch/1` collected — for a caller whose writes
  rolled back inside the batch (nobody is told of a change that did not
  happen). Outside a batch it does nothing.
  """
  @spec discard() :: :ok
  def discard do
    if is_list(Process.get(@batch)), do: Process.put(@batch, [])
    :ok
  end

  defp run([]), do: :ok

  defp run(tagged) do
    actor = Actor.get()

    # A repeating task finished comes back as its next occurrence
    # (`Repeats`), on every path that announces a finish — the page, the
    # form, the API, the tick rules.
    PhoenixKitProjects.Repeats.next(Enum.map(tagged, &elem(&1, 0)), actor)

    tagged
    |> Enum.group_by(fn {change, _cause} -> change.project_uuid end)
    |> Enum.each(fn {project_uuid, pairs} ->
      shape = load(project_uuid)

      pairs
      |> Enum.filter(&match?({_, :auto}, &1))
      |> Enum.each(fn {change, _} -> log_auto(change, shape, actor) end)

      mine = Enum.map(pairs, &elem(&1, 0))
      blocks = ready_blocks(project_uuid, mine, shape)
      asking = askable(blocks)
      asking_uuids = MapSet.new(asking, & &1.link_uuid)

      # A block row the page may ask about says nothing yet: whether it is
      # its people's turn is the dialog's answer.
      {later, now} =
        Enum.split_with(wake(mine, shape), fn {row, _} ->
          MapSet.member?(asking_uuids, row.uuid)
        end)

      tell(now, "projects.assignment_ready", actor)
      hold(mine, shape, actor)
      enter_or_hold(blocks, asking, later, actor)

      # The rows above exist now: the project's History reloads with them
      # (the status broadcast went out before they were written).
      PhoenixKitProjects.PubSub.broadcast_to_project(project_uuid, :history_changed, %{
        project_uuid: project_uuid
      })
    end)

    :ok
  rescue
    error ->
      Logger.warning("[Projects] hand-off failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Tells the assignees of the tasks ready when `project` starts."
  @spec project_started(Project.t()) :: :ok
  def project_started(%Project{is_template: true}), do: :ok

  def project_started(%Project{} = project) do
    shape = load(project.uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&ready?(&1, shape))
    |> Enum.map(&{&1, %{}})
    |> tell("projects.assignment_ready", Actor.get())

    :ok
  rescue
    error ->
      Logger.warning("[Projects] start hand-off failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  # ── Your turn ───────────────────────────────────────────────────────

  @doc """
  The not-started tasks of `project_uuid` (waiting, or already released)
  that nothing would hold up once `uuid` is done — read before the write,
  so the project page can ask first ("next up"): release each one or keep
  it idle, and nobody is told of a completion that was a slip. Completing
  a task ticks its open subtasks, and closing a parent's last open subtask
  closes the parent while the project lets it (`Outline.parent_auto?/1`),
  so both are counted done here. In the list's order. Never raises: an
  empty list on a failure.
  """
  @spec would_ready(binary(), binary()) :: [map()]
  def would_ready(project_uuid, uuid) do
    shape = load(project_uuid)
    below = [uuid | descendants(uuid, shape)]

    above =
      if Outline.parent_auto?(project_uuid),
        do: closed_above(uuid, shape, below, 0),
        else: []

    closed = below ++ above
    after_shape = Enum.reduce(closed, shape, &put_in(&2, [:rows, &1, :status], "done"))

    # A subtask done before unlocked its rows then; they are not offered
    # again. The task asked about always counts: the confirm asks after it.
    closed
    |> Enum.filter(&(&1 == uuid or get_in(shape.rows, [&1, :status]) != "done"))
    |> Enum.flat_map(&waiting_on(&1, after_shape))
    |> Enum.reject(&(&1.uuid in closed))
    |> Enum.filter(&(&1.status in ["waiting", "todo"] and clear?(&1.uuid, after_shape, 0)))
    |> Enum.uniq_by(& &1.uuid)
    |> Enum.sort_by(& &1.position)
  rescue
    error ->
      Logger.warning("[Projects] next-up read failed: #{inspect(error.__struct__)}")
      []
  catch
    :exit, _ -> []
  end

  # The parents that close with `uuid`: each whose every other subtask is
  # already done (or closing), climbing while that holds.
  defp closed_above(_uuid, _shape, _closing, depth) when depth > @max_depth, do: []

  defp closed_above(uuid, shape, closing, depth) do
    with parent when is_binary(parent) <- get_in(shape.rows, [uuid, :parent_uuid]),
         %{status: status} when status != "done" <- Map.get(shape.rows, parent),
         true <-
           shape.children
           |> Map.get(parent, [])
           |> Enum.all?(&(&1 in closing or get_in(shape.rows, [&1, :status]) == "done")) do
      [parent | closed_above(parent, shape, [parent | closing], depth + 1)]
    else
      _ -> []
    end
  end

  # The rows that wait on `uuid`, and the subtasks under them.
  defp waiting_on(uuid, shape) do
    shape.dependents
    |> Map.get(uuid, [])
    |> Enum.flat_map(&[&1 | descendants(&1, shape)])
    |> Enum.map(&Map.get(shape.rows, &1))
    |> Enum.reject(&is_nil/1)
  end

  # The "your turn" notices `changes` call for, as `[{row, meta}]`.
  defp wake(changes, shape) do
    changes
    |> Enum.filter(&(&1.to == "done"))
    |> Enum.flat_map(fn %{uuid: uuid} ->
      after_label = label(shape, uuid)

      uuid
      |> waiting_on(shape)
      |> Enum.flat_map(fn row ->
        cond do
          ready?(row, shape) ->
            [{row, %{"after" => after_label, "after_uuid" => uuid}}]

          # Work already under way that was waiting on this — on hold since
          # it was reopened, or started early: it can go on now.
          row.status == "in_progress" and clear?(row.uuid, shape, 0) ->
            [{row, %{"after" => after_label, "after_uuid" => uuid, "resume" => true}}]

          true ->
            []
        end
      end)
    end)
    |> Kernel.++(released(changes, shape))
    |> Enum.uniq_by(fn {row, _} -> row.uuid end)
  end

  # A waiting task released ("ready to start") tells its people it is their
  # turn — someone decided it can go, whatever is still open before it —
  # named after what it waited on: the task done in the same write first
  # (the "next up" confirm), else any done one. A task waiting stays
  # silent: idle means nobody is asked yet.
  defp released(changes, shape) do
    done_now = for %{to: "done", uuid: uuid} <- changes, do: uuid

    for %{from: "waiting", to: "todo", uuid: uuid} <- changes,
        %{} = row <- [Map.get(shape.rows, uuid)] do
      deps = Map.get(shape.deps, uuid, [])

      case Enum.find(deps, &(&1 in done_now)) ||
             Enum.find(deps, &(get_in(shape.rows, [&1, :status]) == "done")) do
        nil -> {row, %{}}
        dep -> {row, %{"after" => label(shape, dep), "after_uuid" => dep}}
      end
    end
  end

  # ── On hold ─────────────────────────────────────────────────────────

  defp hold(changes, shape, actor) do
    changes
    |> Enum.filter(&(&1.from == "done" and &1.to != "done"))
    |> Enum.flat_map(fn %{uuid: uuid} ->
      after_label = label(shape, uuid)

      shape.dependents
      |> Map.get(uuid, [])
      |> Enum.flat_map(&[&1 | descendants(&1, shape)])
      |> Enum.map(&Map.get(shape.rows, &1))
      |> Enum.filter(&(&1 && &1.status == "in_progress"))
      |> Enum.map(&{&1, %{"after" => after_label, "after_uuid" => uuid}})
    end)
    |> Enum.uniq_by(fn {row, _} -> row.uuid end)
    |> tell("projects.assignment_on_hold", actor)
  end

  # One notice per person and kind ("your turn" apart from "go on"): the
  # first of their rows (in the list's order) is named, the rest are
  # counted. The assignee lists are read per row — a person is a key, a team
  # or department one read each.
  defp tell(rows, action, actor) do
    overrides = Process.get(@overrides) || %{}

    rows
    |> Enum.flat_map(fn {row, meta} ->
      {people, meta} = overridden(People.assignee_user_uuids(row), meta, overrides[row.uuid])
      Enum.map(people, &{&1, row, meta})
    end)
    |> Enum.reject(fn {user_uuid, _, _} -> user_uuid == actor end)
    |> Enum.group_by(&{elem(&1, 0), elem(&1, 2)["resume"] == true}, &{elem(&1, 1), elem(&1, 2)})
    |> Enum.each(fn {{user_uuid, _resume?}, mine} ->
      [{first, meta} | rest] = Enum.sort_by(mine, fn {row, _} -> row.position end)
      meta = if rest == [], do: meta, else: Map.put(meta, "more", length(rest))

      case Projects.get_assignment(first.uuid) do
        %Assignment{} = a ->
          Notices.notify(action, a, actor_uuid: actor, recipients: [user_uuid], metadata: meta)

        _ ->
          :ok
      end
    end)
  end

  # The page's choices for one task (`with_overrides/2`): only the people
  # it ticked, and its note in the notice.
  defp overridden(people, meta, nil), do: {people, meta}

  defp overridden(people, meta, %{} = o) do
    people = if is_list(o[:only]), do: Enum.filter(people, &(&1 in o[:only])), else: people

    meta =
      case o[:note] do
        note when is_binary(note) and note != "" -> Map.put(meta, "note", note)
        _ -> meta
      end

    {people, meta}
  end

  # ── Rows nobody logged ──────────────────────────────────────────────

  defp log_auto(%{uuid: uuid, project_uuid: project_uuid, from: from, to: to}, shape, actor) do
    Activity.log(auto_action(from, to),
      actor_uuid: actor,
      resource_type: "assignment",
      resource_uuid: uuid,
      metadata: %{
        "task" => label(shape, uuid),
        "project_uuid" => project_uuid,
        "auto" => true,
        "from" => from,
        "to" => to
      }
    )
  end

  defp auto_action(_from, "done"), do: "projects.assignment_completed"
  defp auto_action("done", _to), do: "projects.assignment_reopened"
  defp auto_action(_from, "in_progress"), do: "projects.assignment_started"
  defp auto_action(_from, _to), do: "projects.assignment_reopened"

  # ── The project's shape ─────────────────────────────────────────────

  @typedoc "A project's rows and dependencies, as `load/1` reads them."
  @type shape :: %{
          rows: %{binary() => map()},
          deps: %{binary() => [binary()]},
          dependents: %{binary() => [binary()]},
          children: %{binary() => [binary()]}
        }

  @doc false
  # Every accepted row of the project and its dependencies, in two reads:
  # `rows` by uuid, `deps` (a row → what it waits on), `dependents` (a row →
  # what waits on it), `children` (a row → the rows directly under it).
  @spec load(binary()) :: shape()
  def load(project_uuid) do
    rows =
      from(a in Assignment,
        left_join: t in assoc(a, :task),
        left_join: cp in assoc(a, :child_project),
        where: a.project_uuid == ^project_uuid and a.review_status == "accepted",
        select: %{
          uuid: a.uuid,
          label: coalesce(t.title, cp.name),
          parent_uuid: a.parent_uuid,
          status: a.status,
          position: a.position,
          assigned_person_uuid: a.assigned_person_uuid,
          assigned_team_uuid: a.assigned_team_uuid,
          assigned_department_uuid: a.assigned_department_uuid,
          child_project_uuid: a.child_project_uuid,
          child_assignee: %{
            assigned_person_uuid: cp.assigned_person_uuid,
            assigned_team_uuid: cp.assigned_team_uuid,
            assigned_department_uuid: cp.assigned_department_uuid
          }
        }
      )
      |> RepoHelper.repo().all()
      |> with_assignee_sets()
      |> Map.new(&{&1.uuid, &1})

    pairs =
      from(d in Dependency,
        join: a in Assignment,
        on: a.uuid == d.assignment_uuid,
        where: a.project_uuid == ^project_uuid,
        select: {d.assignment_uuid, d.depends_on_uuid}
      )
      |> RepoHelper.repo().all()

    %{
      rows: rows,
      deps: Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1)),
      dependents: Enum.group_by(pairs, &elem(&1, 1), &elem(&1, 0)),
      children:
        rows
        |> Map.values()
        |> Enum.reject(&is_nil(&1.parent_uuid))
        |> Enum.group_by(& &1.parent_uuid, & &1.uuid)
    }
  end

  @doc false
  # Still to do, and nothing it — or any task above it — waits on is open.
  @spec ready?(map(), shape()) :: boolean()
  def ready?(%{status: "todo"} = row, shape), do: clear?(row.uuid, shape, 0)
  def ready?(_row, _shape), do: false

  defp clear?(nil, _shape, _depth), do: true
  defp clear?(_uuid, _shape, depth) when depth > @max_depth, do: false

  defp clear?(uuid, shape, depth) do
    met? =
      shape.deps
      |> Map.get(uuid, [])
      |> Enum.all?(fn dep ->
        case Map.get(shape.rows, dep) do
          %{status: "done"} -> true
          # A dependency held out of the list no longer holds anything up.
          nil -> true
          _ -> false
        end
      end)

    met? and clear?(get_in(shape.rows, [uuid, :parent_uuid]), shape, depth + 1)
  end

  defp descendants(uuid, shape) do
    shape.children
    |> Map.get(uuid, [])
    |> Enum.flat_map(&[&1 | descendants(&1, shape)])
  end

  defp label(shape, uuid), do: get_in(shape.rows, [uuid, :label]) || ""

  # Each row's assignees (V29: several), read for the whole project at once
  # so telling them costs no read per row (`AssigneeSet.keys/1` takes them).
  # A sub-project's row has no assignee rows of its own: whose it is is the
  # sub-project's (V30: its own set, one read for all of them), as the
  # page's "next up" dialog names it — so the hand-off tells the same
  # people the dialog listed.
  defp with_assignee_sets(rows) do
    keys = rows |> Enum.map(& &1.uuid) |> AssigneeSet.keys_by_task()

    children =
      rows
      |> Enum.map(& &1.child_project_uuid)
      |> Enum.filter(&is_binary/1)
      |> then(&AssigneeSet.keys_by(:project, &1))

    Enum.map(rows, fn row ->
      {child, row} = Map.pop(row, :child_assignee)

      own =
        case Map.get(keys, row.uuid, []) do
          [] -> child_keys(row, child, children)
          own -> own
        end

      Map.put(row, :assignee_keys, own)
    end)
  end

  # The sub-project's set; its one-assignee mirror when it has no rows.
  defp child_keys(%{child_project_uuid: uuid}, child, children) when is_binary(uuid) do
    case Map.get(children, uuid, []) do
      [] -> AssigneeSet.legacy_keys(child || %{})
      set -> set
    end
  end

  defp child_keys(_row, _child, _children), do: []
end
