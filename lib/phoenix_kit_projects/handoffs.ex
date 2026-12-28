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

  What is read grows with the projects a write touched and the steps it lets
  go, never with the rows it moved (`statuses_changed/2`): the switches, the
  rows and the dependencies are read once per project and the rules run in
  memory; then one assignment read per person told. Nothing here raises into
  the writer: a change is never lost to a notice.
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
  # Set while releases are made that nobody is to hear of (`release_first/1`).
  @silent :projects_handoff_silent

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

  def statuses_changed(changes, cause) when is_list(changes),
    do: changes |> Enum.map(&{&1, cause}) |> collect()

  defp collect(tagged) do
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
      # A release inside the batch adds its note for the notices sent at the
      # end; it goes no further.
      overrides = Process.get(@overrides)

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
      restore_overrides(overrides)
      result
    end
  end

  defp restore_overrides(nil), do: Process.delete(@overrides)
  defp restore_overrides(overrides), do: Process.put(@overrides, overrides)

  # ── Into a block, and on to the next step ───────────────────────────
  #
  # Under `turn_passing` the people in a block cannot release its steps,
  # so the turn enters the block for them: the steps nothing stands before
  # are released, in the blocks inside it too, and their people told. Two
  # ways in. The block's row BECOMES READY, its last predecessor closed
  # (`ready_blocks/3`; a copy of a template is born "can be started",
  # so no status of its own moves). Or a waiting block row is released, by
  # the Done dialog or by hand (`open_blocks/1`).
  #
  # The turn passes to ordinary steps the same way, whoever closes and
  # wherever: a waiting row whose last open predecessor was just done, or
  # stands before it no more (`let_go/2`), is released (`pass_on/2`). A page
  # that may offer it in a dialog holds it instead, and the dialog's answer
  # decides. Before the project's start nothing goes on: the start opens the
  # steps whose turn it is by then (`release_first/1`).

  @held :projects_handoff_held_blocks
  # What a step's history says once it has been let go or put back: such a
  # step is not released by the block a second time.
  @moved ~w(projects.assignment_made_ready projects.assignment_made_idle
            projects.assignment_ready projects.assignment_started
            projects.assignment_completed projects.assignment_reopened
            projects.assignment_skipped)

  @typedoc """
  A block whose turn has come and is entered when the page's step is over:
  its row in the parent (`link_uuid`), the block, and the Done's comment.
  """
  @type held_block :: %{
          required(:link_uuid) => binary(),
          required(:child_uuid) => binary(),
          optional(:note) => String.t()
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
  `turn_passing` whose turn came while it ran, none of them entered or
  released yet. A page wraps the step in it, leaves to its dialog the rows
  that dialog asks about and enters the rest at once (`enter/1`). Outside a
  wrapper it happens straight away.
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
  The open steps of the block `project_uuid` that open first: those nothing
  stands before, a block among them with nobody on its own row read the same
  way. Their `assignee_keys` say who is next.
  """
  @spec first_steps(binary()) :: [map()]
  def first_steps(project_uuid), do: first_steps(project_uuid, 0)

  defp first_steps(_project_uuid, depth) when depth > @max_depth, do: []

  defp first_steps(project_uuid, depth) do
    shape = load(project_uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&(&1.status != "done" and clear?(&1.uuid, shape, 0)))
    |> Enum.sort_by(& &1.position)
    |> Enum.flat_map(fn
      %{child_project_uuid: child, assignee_keys: []} when is_binary(child) ->
        first_steps(child, depth + 1)

      row ->
        [row]
    end)
  end

  @doc """
  The system met conditions of the task `row` that it had answered "no" to
  (`met`, for the notice's line). Its people are told when the task is open,
  its turn has come and nothing holds its next move — a waiting step is not
  told: it hears "can be started" in its turn.
  """
  @spec condition_met(Assignment.t(), [map()]) :: :ok
  def condition_met(%{uuid: uuid, project_uuid: project_uuid}, met) do
    shape = load(project_uuid)

    with %{status: status} = row when status in ["todo", "in_progress"] <- shape.rows[uuid],
         true <- clear?(uuid, shape, 0),
         [_] <- in_turn(project_uuid, [row]),
         true <- under_way?(project_uuid),
         [_ | _] = met <- news(met, status),
         next = next_move(project_uuid, status),
         [] <- Gate.transition_refusals(project_uuid, Map.put(row, :uuid, uuid), next),
         %Assignment{} = a <- Projects.get_assignment(uuid) do
      Notices.notify("projects.assignment_ready", a,
        actor_uuid: Actor.get(),
        recipients: People.assignee_user_uuids(a),
        metadata: %{"met" => met}
      )
    end

    :ok
  rescue
    error ->
      Logger.warning("[Projects] condition notice failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  defp under_way?(project_uuid),
    do: [project_uuid] |> Projects.lines() |> under_way() |> MapSet.member?(project_uuid)

  @doc """
  Which projects of `lines` (`Projects.lines/1`) are neither archived nor
  waiting for their start. A block is never started itself: the start is the
  top project's, and an archived one stops everything under it.
  """
  @spec under_way(%{binary() => [Project.t()]}) :: MapSet.t(binary())
  def under_way(lines) do
    tops = lines |> Map.values() |> Enum.map(&List.last/1) |> Enum.uniq_by(& &1.uuid)
    lifecycle = PhoenixKitProjects.Features.on_many(tops, "lifecycle")

    for {uuid, line} <- lines,
        top = List.last(line),
        Enum.all?(line, &is_nil(&1.archived_at)),
        Project.derived_status(top) not in [:setup, :scheduled, :overdue] or
          not lifecycle[top.uuid],
        into: MapSet.new(),
        do: uuid
  end

  # A condition of starting is no news to a step already in progress.
  defp news(met, "in_progress"), do: Enum.reject(met, &(&1["phase"] == "start"))
  defp news(met, _status), do: met

  defp next_move(project_uuid, "todo") do
    if PhoenixKitProjects.Features.on?(project_uuid, "in_progress"),
      do: "in_progress",
      else: "done"
  end

  defp next_move(_project_uuid, _status), do: "done"

  @doc """
  The steps and blocks of `project_uuid` something open stands before. Read
  BEFORE a write that may take it away without a Done — a dependency removed,
  a task moved, deleted or held out of the list — and given to `let_go/2`
  after it. Empty where `turn_passing` acts neither on the project nor on a
  block of it, and on a failed read.
  """
  @spec held_up(binary() | nil) :: [binary()]
  def held_up(project_uuid) when is_binary(project_uuid) do
    if turn_acts_in?(project_uuid) do
      shape = load(project_uuid)

      for {uuid, row} <- shape.rows,
          row.status == "waiting" or open_block?(row),
          not clear?(uuid, shape, 0),
          do: uuid
    else
      []
    end
  rescue
    error ->
      Logger.warning("[Projects] reading what waits failed: #{inspect(error.__struct__)}")
      []
  catch
    :exit, _ -> []
  end

  def held_up(_project_uuid), do: []

  # On the project (or above it), or on one of its open blocks alone.
  defp turn_acts_in?(project_uuid) do
    blocks =
      from(a in Assignment,
        where:
          a.project_uuid == ^project_uuid and not is_nil(a.child_project_uuid) and
            a.status != "done",
        select: a.child_project_uuid
      )
      |> RepoHelper.repo().all()

    lines = [project_uuid | blocks] |> Projects.lines() |> Map.values()

    on =
      lines
      |> Enum.concat()
      |> Enum.uniq_by(& &1.uuid)
      |> PhoenixKitProjects.Features.on_many("turn_passing")

    Enum.any?(lines, fn line ->
      line |> Enum.take_while(&(not &1.is_template)) |> Enum.any?(&on[&1.uuid])
    end)
  end

  @doc """
  Those of `uuids` (`held_up/1`, read before the write) that nothing stands
  before any more go on, as after a Done: a waiting step where `turn_passing`
  acts, and into a ready block. Judged when the batch around it is over, so a
  dependency replaced by another in one batch lets nothing go.
  """
  @spec let_go(binary(), [binary()]) :: :ok
  def let_go(_project_uuid, []), do: :ok

  def let_go(project_uuid, uuids),
    do: collect([{%{project_uuid: project_uuid, freed: uuids}, :freed}])

  @doc """
  Releases the first steps of a started project where `turn_passing` acts:
  the waiting rows nothing stands before, and those of the blocks whose turn
  it is, as entering a block does. Where it acts only on a block of the
  project, that block is entered and the rows around it stay. Nobody is told,
  a page holding the turn is not asked, and a second call releases nothing
  more. A row that fails is logged and passed over. For a sub-project whose own
  turn has not come, and for a template, nothing happens.
  """
  @spec release_first(Project.t()) :: :ok
  def release_first(%Project{is_template: false, uuid: uuid}) do
    # The switch first: where nobody set it, a start costs a fixed few reads.
    if turn_acts_in?(uuid) and turn_of?(uuid, 0), do: silently(fn -> open_first(uuid) end)
    :ok
  rescue
    error ->
      Logger.warning("[Projects] releasing the first steps failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  def release_first(_project), do: :ok

  defp open_first(project_uuid) do
    if passes?(project_uuid),
      do: release_steps(project_uuid, nil),
      else: enter_ready_blocks(project_uuid)
  end

  # The blocks whose turn it is, each asked for its own switch (`open_block/3`).
  defp enter_ready_blocks(project_uuid) do
    shape = load(project_uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&entered?(&1, shape))
    |> Enum.sort_by(& &1.position)
    |> Enum.each(&open_block(&1.uuid, &1.child_project_uuid, nil))
  end

  # Whether `project_uuid` is at the top, or the turn is in its block and in
  # every block above.
  defp turn_of?(_project_uuid, depth) when depth > @max_depth, do: false

  defp turn_of?(project_uuid, depth) do
    case Projects.subproject_link(project_uuid) do
      nil ->
        true

      %Assignment{uuid: link_uuid, project_uuid: parent} ->
        shape = load(parent)

        entered?(Map.get(shape.rows, link_uuid), shape) and
          in_turn(parent, [shape.rows[link_uuid]]) != [] and turn_of?(parent, depth + 1)
    end
  end

  # `fun` in a batch of its own, outside whatever batch or page's holding is
  # around it, with no notice written.
  defp silently(fun) do
    saved = for key <- [@batch, @held, @silent], do: {key, Process.delete(key)}
    Process.put(@silent, true)

    try do
      batch(fun)
    after
      Process.delete(@silent)
      for {key, value} <- saved, value != nil, do: Process.put(key, value)
    end
  end

  @doc """
  Whether the turn would release the waiting `row` now: the project has
  started, nothing open stands before the row, here or in the blocks above, and
  nobody let it go or put it back before. `closing:` counts those rows as done already (a Done about to be
  made, `closed_by/2`). False on a failed read.
  """
  @spec due?(map(), keyword()) :: boolean()
  def due?(%{uuid: uuid, project_uuid: project_uuid}, opts \\ []) do
    closing = MapSet.new(Keyword.get(opts, :closing, []))
    shape = close(load(project_uuid), MapSet.to_list(closing))
    ctx = %{project_uuid: project_uuid, order: Order.load(project_uuid), closing: closing}

    Map.has_key?(shape.rows, uuid) and clear?(uuid, shape, 0) and
      Order.clear?(%{uuid: uuid}, ctx) and not moved_before?(uuid) and under_way?(project_uuid)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp close(shape, uuids) do
    Enum.reduce(uuids, shape, fn uuid, acc ->
      case acc.rows do
        %{^uuid => row} -> %{acc | rows: Map.put(acc.rows, uuid, %{row | status: "done"})}
        _ -> acc
      end
    end)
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
    with %Assignment{project_uuid: project_uuid} <- Projects.get_assignment(link_uuid),
         shape = load(project_uuid),
         %{} = row <- shape.rows[link_uuid],
         true <- entered?(row, shape),
         [_] <- in_turn(project_uuid, [row]) do
      open_block(link_uuid, child, Map.get(block, :note))
    end

    :ok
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
        Enum.each(new, &open_released/1)
        for {project_uuid, mine} <- by_project(new), do: pass_on(project_uuid, mine)
        open_blocks(length(changes))
    end
  end

  # Each project once, in the order the changes came.
  defp by_project(tagged) do
    groups = Enum.group_by(tagged, fn {change, _cause} -> change.project_uuid end)

    for uuid <- tagged |> Enum.map(fn {change, _} -> change.project_uuid end) |> Enum.uniq(),
        do: {uuid, groups[uuid]}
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

  # The waiting rows these were the last to hold up: released at once, or
  # handed to the page that is there to ask about them. The blocks a Done
  # makes ready are entered with its notices (`run/1`).
  defp pass_on(project_uuid, tagged) do
    done = for {%{to: "done", uuid: uuid}, _cause} <- tagged, do: uuid
    freed = for {%{freed: uuids}, :freed} <- tagged, uuid <- uuids, do: uuid
    steps? = (done != [] or freed != []) and passes?(project_uuid)

    if steps? or freed != [] do
      shape = load(project_uuid)
      freed = Enum.flat_map(freed, &List.wrap(shape.rows[&1]))
      steps = if steps?, do: Enum.flat_map(done, &waiting_on(&1, shape)) ++ freed, else: []

      rows =
        Enum.filter(steps, &(&1.status == "waiting" and clear?(&1.uuid, shape, 0))) ++
          Enum.filter(freed, &entered?(&1, shape))

      project_uuid
      |> turn_of_rows(rows)
      |> release_or_hold(project_uuid, shape)
    end

    :ok
  end

  # Of `rows`, those whose turn it is, each once, in the list's order.
  defp turn_of_rows(_project_uuid, []), do: []

  defp turn_of_rows(project_uuid, rows) do
    rows = rows |> Enum.uniq_by(& &1.uuid) |> Enum.sort_by(& &1.position)
    if under_way?(project_uuid), do: in_turn(project_uuid, rows), else: []
  end

  defp release_or_hold(rows, project_uuid, shape) do
    case Process.get(@held) do
      held when is_list(held) ->
        turns =
          Enum.map(rows, fn
            %{status: "waiting", uuid: uuid} -> %{step_uuid: uuid, project_uuid: project_uuid}
            row -> held_block(row)
          end)

        Process.put(@held, held ++ turns)

      _ ->
        Enum.each(rows, &release_or_enter(project_uuid, &1, shape, nil))
    end
  end

  defp held_block(row), do: %{link_uuid: row.uuid, child_uuid: row.child_project_uuid}

  # The block rows the tasks just done were the last to hold. A "waiting"
  # one is left to the Done dialog; a ready one stays ready however
  # often its predecessor is reopened and closed, and a step is released
  # once in its life (`moved_before?/1`), so nothing is done or told twice.
  defp ready_blocks(project_uuid, changes, shape) do
    ready =
      for %{to: "done", uuid: uuid} <- changes,
          row <- waiting_on(uuid, shape),
          entered?(row, shape),
          do: row

    project_uuid |> turn_of_rows(ready) |> Enum.map(&held_block/1)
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
  defp entered?(row, shape), do: open_block?(row) and clear?(row.uuid, shape, 0)

  defp open_block?(%{child_project_uuid: child, status: status}),
    do: is_binary(child) and status in ["todo", "in_progress"]

  defp open_block?(_row), do: false

  # The block of row `link_uuid`; the row's note goes along, else the note
  # of the block around it. The flag is asked of the block itself: it may
  # sit on it or above. An archived block is not entered: its tasks are
  # read-only, and its people could not start what they are told to.
  defp open_block(link_uuid, child, outer_note) do
    if passes?(child) and not archived?(child) do
      note = get_in(Process.get(@overrides) || %{}, [link_uuid, :note])
      release_steps(child, if(note in [nil, ""], do: outer_note, else: note))
    end

    :ok
  rescue
    error ->
      Logger.warning("[Projects] opening a block failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  defp archived?(project_uuid) do
    from(p in Project, where: p.uuid == ^project_uuid and not is_nil(p.archived_at))
    |> RepoHelper.repo().exists?()
  end

  # The waiting steps of `project_uuid` nothing stands before, and the way
  # into the blocks inside it that nothing stands before either.
  defp release_steps(project_uuid, note) do
    shape = load(project_uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&clear?(&1.uuid, shape, 0))
    |> Enum.sort_by(& &1.position)
    |> Enum.each(&release_or_enter(project_uuid, &1, shape, note))
  end

  # One row's failure is its own: the rest still go.
  defp release_or_enter(project_uuid, %{status: "waiting"} = row, _shape, note) do
    release_step(project_uuid, row, note)
  rescue
    error ->
      Logger.warning("[Projects] releasing a step failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  defp release_or_enter(_project_uuid, row, shape, note) do
    if entered?(row, shape), do: open_block(row.uuid, row.child_project_uuid, note)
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

  @doc "Whether `turn_passing` acts on `project`: on there or above. A failed read answers no."
  @spec passes?(map() | binary() | nil) :: boolean()
  def passes?(project), do: AssigneeAccess.acting(project, "turn_passing") == :on

  @doc "Whether the row was let go or put back once: a Done does not release it again."
  @spec moved_before?(binary()) :: boolean()
  def moved_before?(uuid) do
    from(e in PhoenixKit.Activity.Entry,
      where: e.resource_type == "assignment" and e.resource_uuid == ^uuid and e.action in @moved,
      # A "condition is met" notice lets nothing go.
      where: fragment("NOT jsonb_exists(coalesce(?, '{}'::jsonb), 'met')", e.metadata)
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

  defp run(tagged) do
    # What went away without a Done changed no status: `pass_on/2` saw to it.
    case Enum.reject(tagged, &match?({_, :freed}, &1)) do
      [] -> :ok
      changed -> run_changed(changed)
    end
  end

  defp run_changed(tagged) do
    actor = Actor.get()

    # A repeating task finished comes back as its next occurrence
    # (`Repeats`), on every path that announces a finish — the page, the
    # form, the API, the tick rules.
    PhoenixKitProjects.Repeats.next(Enum.map(tagged, &elem(&1, 0)), actor)

    {notices, blocks} = react(tagged, actor)
    # Told together with what made the block ready: somebody on the block and
    # on its first step hears once.
    inside = enter_or_hold(blocks)
    {further, _} = react(inside, actor)
    notices = notices ++ further

    tell(for({:ready, told} <- notices, do: told), "projects.assignment_ready", actor)
    tell(for({:hold, told} <- notices, do: told), "projects.assignment_on_hold", actor)

    # The rows above exist now: the project's History reloads with them
    # (the status broadcast went out before they were written).
    for {project_uuid, _} <- by_project(tagged ++ inside) do
      PhoenixKitProjects.PubSub.broadcast_to_project(project_uuid, :history_changed, %{
        project_uuid: project_uuid
      })
    end

    :ok
  rescue
    error ->
      Logger.warning("[Projects] hand-off failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  # The rows nobody logged are written; what is left to do is the answer: the
  # notices, as `[{:ready | :hold, {row, meta}}]`, and the blocks made ready.
  defp react(tagged, actor) do
    {notices, blocks} =
      tagged
      |> by_project()
      |> Enum.map(fn {project_uuid, pairs} ->
        shape = load(project_uuid)
        for {change, :auto} <- pairs, do: log_auto(change, shape, actor)
        changes = Enum.map(pairs, &elem(&1, 0))

        {
          Enum.map(wake(changes, shape), &{:ready, &1}) ++
            Enum.map(on_hold(changes, shape), &{:hold, &1}),
          ready_blocks(project_uuid, changes, shape)
        }
      end)
      |> Enum.unzip()

    {Enum.concat(notices), Enum.concat(blocks)}
  end

  # A page running this step holds the blocks until it is over, so the Done's
  # comment reaches the people inside. Without one they are entered now;
  # returns the changes that made, for the notices.
  defp enter_or_hold(blocks) do
    if is_list(Process.get(@held)) do
      hold_back(blocks)
      []
    else
      Process.put(@batch, [])
      Enum.each(blocks, &open_block(&1.link_uuid, &1.child_uuid, nil))
      open_blocks_safely()
      Process.delete(@batch) || []
    end
  end

  @doc "Tells the assignees of the tasks ready when `project` starts."
  @spec project_started(Project.t()) :: :ok
  def project_started(%Project{is_template: true}), do: :ok

  def project_started(%Project{} = project) do
    shape = load(project.uuid)

    shape.rows
    |> Map.values()
    |> Enum.filter(&ready?(&1, shape))
    |> Enum.sort_by(& &1.position)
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
    closed = closed_with(project_uuid, uuid, shape)
    after_shape = close(shape, closed)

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

  @doc """
  What a Done of `uuid` would open, in its own project and on: where it
  closes the last open row, the project's row above closes with it and what
  that row holds up is next (`subproject_auto`). One entry per project, the
  task's own first: the row that closes there and `would_ready/2` of it.
  """
  @spec opens(binary(), binary()) :: [
          %{project_uuid: binary(), closes: binary(), rows: [map()]}
        ]
  def opens(project_uuid, uuid), do: opens(project_uuid, uuid, 0)

  defp opens(_project_uuid, _uuid, depth) when depth > @max_depth, do: []

  defp opens(project_uuid, uuid, depth) do
    here = %{project_uuid: project_uuid, closes: uuid, rows: would_ready(project_uuid, uuid)}

    with true <- finishes?(project_uuid, uuid),
         %Assignment{uuid: link_uuid, project_uuid: parent} <-
           Projects.subproject_link(project_uuid),
         true <- PhoenixKitProjects.Features.on?(parent, "subproject_auto") do
      [here | opens(parent, link_uuid, depth + 1)]
    else
      _ -> [here]
    end
  end

  # Whether a Done of `uuid` leaves nothing open in the project; one that is
  # ongoing never finishes.
  defp finishes?(project_uuid, uuid) do
    shape = load(project_uuid)
    closed = closed_with(project_uuid, uuid, shape)

    all? =
      Enum.all?(shape.rows, fn {row_uuid, row} -> row.status == "done" or row_uuid in closed end)

    all? and
      case Projects.get_project(project_uuid) do
        %Project{} = project -> not Project.ongoing?(project)
        _ -> false
      end
  end

  @doc """
  Whether a Done of `uuid` leaves something only a person can answer: a row
  it makes ready in a project where the turn does not pass by itself.
  """
  @spec asks_someone?(binary(), binary()) :: boolean()
  def asks_someone?(project_uuid, uuid) do
    project_uuid
    |> opens(uuid)
    |> Enum.any?(&(&1.rows != [] and not passes?(&1.project_uuid)))
  end

  @doc "The rows a Done of `uuid` closes: it, its subtasks, the parents that close with it."
  @spec closed_by(binary(), binary()) :: [binary()]
  def closed_by(project_uuid, uuid), do: closed_with(project_uuid, uuid, load(project_uuid))

  defp closed_with(project_uuid, uuid, shape) do
    below = [uuid | descendants(uuid, shape)]

    above =
      if Outline.parent_auto?(project_uuid),
        do: closed_above(uuid, shape, below, 0),
        else: []

    below ++ above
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

  # The "your turn" notices `changes` call for, as `[{row, meta}]`, in the
  # list's order; the people inside a block after those on its own row.
  defp wake(changes, shape) do
    woken =
      for %{to: "done", uuid: uuid} <- changes,
          done = after_meta(shape, uuid),
          row <- waiting_on(uuid, shape),
          clear?(row.uuid, shape, 0),
          do: {row, woken(row, done)}

    in_list_order(woken ++ for({row, meta} <- released(changes, shape), do: {row, [{row, meta}]}))
  end

  # Work already under way that was waiting on this — on hold since it was
  # reopened, or started early: it can go on now.
  defp woken(row, done) do
    resumed = Map.put(done, "resume", true)

    own =
      case row.status do
        "todo" -> [{row, done}]
        "in_progress" -> [{row, resumed}]
        _ -> []
      end

    inside = under_way_inside(row, &clear?(&1.uuid, &2, 0))
    own ++ Enum.map(inside, &{&1, from_above(resumed, row)})
  end

  # What a step inside the block `row` waits on lies in the project above. Its
  # name goes only to those who may open that one (`named_for/2`).
  defp from_above(meta, row), do: Map.put(meta, "above", row.project_uuid)

  # `told` as `[{row, notices}]`: the notices of the rows as the list has them.
  defp in_list_order(told) do
    told
    |> Enum.sort_by(fn {row, _} -> row.position end)
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.uniq_by(fn {row, _} -> row.uuid end)
  end

  # The steps being worked on in the block `row`, and in the blocks inside it,
  # that `keep` (a step, its project's shape) takes. Where the turn passes or
  # the order is strict: elsewhere what stands before a block stops nobody in
  # it.
  defp under_way_inside(row, keep, depth \\ 0)

  defp under_way_inside(%{child_project_uuid: child, status: status}, keep, depth)
       when is_binary(child) and status != "done" and depth <= @max_depth do
    if passes?(child) or Order.enabled?(child) do
      shape = load(child)

      shape.rows
      |> Map.values()
      |> Enum.filter(&keep.(&1, shape))
      |> Enum.sort_by(& &1.position)
      |> Enum.flat_map(fn step ->
        own = if step.status == "in_progress", do: [step], else: []
        own ++ under_way_inside(step, keep, depth + 1)
      end)
    else
      []
    end
  end

  defp under_way_inside(_row, _keep, _depth), do: []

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
        dep -> {row, after_meta(shape, dep)}
      end
    end
  end

  # What a notice says was done. Of a step skipped as not needed it says
  # nothing: the plain "can be started" form.
  defp after_meta(shape, uuid) do
    if get_in(shape.rows, [uuid, :skipped]),
      do: %{},
      else: %{"after" => label(shape, uuid), "after_uuid" => uuid}
  end

  # ── On hold ─────────────────────────────────────────────────────────

  defp on_hold(changes, shape) do
    for %{from: "done", to: to, uuid: uuid} <- changes,
        to != "done",
        row <- waiting_on(uuid, shape) do
      meta = %{"after" => label(shape, uuid), "after_uuid" => uuid}
      own = if row.status == "in_progress", do: [{row, meta}], else: []
      inside = under_way_inside(row, fn _step, _shape -> true end)

      {row, own ++ Enum.map(inside, &{&1, from_above(meta, row)})}
    end
    |> in_list_order()
  end

  # One notice per person and kind ("your turn" apart from "go on"): the
  # first of their `rows` (as given: the list's order) is named, the rest are
  # counted. The assignee lists are read per row — a person is a key, a team
  # or department one read each.
  defp tell(rows, action, actor) do
    if Process.get(@silent), do: :ok, else: tell_people(rows, action, actor)
  end

  defp tell_people(rows, action, actor) do
    overrides = Process.get(@overrides) || %{}

    rows
    |> Enum.flat_map(fn {row, meta} ->
      {people, meta} = overridden(People.assignee_user_uuids(row), meta, overrides[row.uuid])
      Enum.map(people, &{&1, row, meta})
    end)
    |> Enum.reject(fn {user_uuid, _, _} -> user_uuid == actor end)
    |> Enum.group_by(&{elem(&1, 0), elem(&1, 2)["resume"] == true}, &{elem(&1, 1), elem(&1, 2)})
    |> Enum.each(fn {{user_uuid, _resume?}, mine} ->
      with [{first, meta} | rest] <- within_reach(mine, user_uuid),
           %Assignment{} = a <- Projects.get_assignment(first.uuid) do
        meta = named_for(meta, user_uuid)
        meta = if rest == [], do: meta, else: Map.put(meta, "more", length(rest))
        Notices.notify(action, a, actor_uuid: actor, recipients: [user_uuid], metadata: meta)
      end
    end)
  end

  # Without the name of a task above the block for somebody who works in the
  # block alone: its title is not theirs to read (as in a refusal,
  # `Projects.mask_refusals/2`).
  defp named_for(meta, user_uuid) do
    case Map.pop(meta, "above") do
      {nil, meta} ->
        meta

      {above, meta} ->
        if Notices.reaches?(user_uuid, above),
          do: meta,
          else: Map.drop(meta, ["after", "after_uuid"])
    end
  end

  # The notice names one row for all of them. Where they lie in several
  # projects, a row in one the person may not open would take the rest with it.
  defp within_reach(rows, user_uuid) do
    case rows |> Enum.map(fn {row, _} -> row.project_uuid end) |> Enum.uniq() do
      [_one] ->
        rows

      uuids ->
        open = Enum.filter(uuids, &Notices.reaches?(user_uuid, &1))
        Enum.filter(rows, fn {row, _} -> row.project_uuid in open end)
    end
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
          project_uuid: a.project_uuid,
          label: coalesce(t.title, cp.name),
          parent_uuid: a.parent_uuid,
          status: a.status,
          skipped: a.skipped,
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

    deps = Order.waits(project_uuid, pairs)

    %{
      rows: rows,
      deps: deps,
      dependents:
        Enum.group_by(
          for({row, on} <- deps, uuid <- on, do: {uuid, row}),
          &elem(&1, 0),
          &elem(&1, 1)
        ),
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

  # `path`: the rows climbed through, which a dependency on does not hold up
  # (a parent that waits on its own part; `Order.blockers/2` reads it so too).
  defp clear?(uuid, shape, depth, path \\ [])
  defp clear?(nil, _shape, _depth, _path), do: true
  defp clear?(_uuid, _shape, depth, _path) when depth > @max_depth, do: false

  defp clear?(uuid, shape, depth, path) do
    path = [uuid | path]

    met? =
      shape.deps
      |> Map.get(uuid, [])
      |> Enum.reject(&(&1 in path))
      |> Enum.all?(fn dep ->
        case Map.get(shape.rows, dep) do
          %{status: "done"} -> true
          # A dependency held out of the list no longer holds anything up.
          nil -> true
          _ -> false
        end
      end)

    met? and clear?(get_in(shape.rows, [uuid, :parent_uuid]), shape, depth + 1, path)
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
