defmodule PhoenixKitProjects.SystemChecks do
  @moduledoc """
  The conditions the system answers (`mode` `system` / `system_or_manual`):
  asking the application that declared the check, and writing what it said
  as a tick — through `Checks.apply_system/2`, which takes the locks, judges
  what is still the question's and writes.

  The application (`PhoenixKitProjects.CheckCatalog`: `answer/1`) is asked
  **only outside a transaction**: `refresh/2` and `data_changed/1` do nothing
  inside one (the `Gate` runs inside them, and never asks).

  ## `refresh/2`

  One call is: select the conditions to ask, **capture** them (one `UPDATE`
  of `system_asked_at` to the database's `clock_timestamp()`, taking no lock),
  ask the application once per `(check, params, root project)` — the groups
  in parallel, each under a 3 s timeout, in tasks that are not linked to the
  caller — and write the answers. A host that raises, exits, is late, or
  answers in a wrong shape is "no answer": the tick stays and the hint is the
  module's code `host_unavailable`. The caller never fails.

  `opts`: `:max_age` (ms; a condition captured less than that long ago is not
  asked again — the page's 20 s; `0`, the default, is no throttle: doors and
  signals always ask), `:only` (task row uuids), `:phases`, `:announce` (tell
  the pages of a changed hint too), `:ask_timeout` (ms, default 3000).
  Returns `{:ok, %{ticks: [assignment_uuid], hints: [assignment_uuid],
  failed: [project_uuid | :hints]}}` (see `Checks.apply_system/2`).

  Which conditions: not manual, their check switched on, in a project that is
  not a template, on a task row (never a sub-project's), a task not closed;
  and for `system_or_manual` one not ticked or ticked by the system — a
  person's own tick is left — while a `system` one is asked even when it holds
  a person's tick.

  ## Doors — fresh where a person (or the API) moves a task forward

  `before_move/2` asks synchronously (`max_age: 0`) before a move to
  `in_progress` or `done` is judged: the row, the tasks closed with it
  (`Outline.would_tick_below/1`) and the tasks above it, the phases of the
  move. **Freshness: on a door the ticks are not older than the door's own
  question.** The calls are `Projects.update_assignment_status/3` and
  `update_assignment_form/3` (so Start, Done, the status menu, the board, the
  progress slider, the forms and the API's `transition`), the page's
  pre-checks (`complete_or_ask/3`, the task window's `start_refusal/2`) and
  both handlers of the "next up" dialog that closes the task. On a dead host
  one click waits up to about 6 s: the pre-check and the door, 3 s each; and
  one "Done" may ask the host twice, which is accepted — no door judges by an
  older or another call's answer.

  ## Pages

  A page that opens (`ProjectShowLive`, the task window) starts a `refresh/2`
  in the background (`max_age: 20_000`); what it changes reaches the page
  through `:assignment_updated`. Not for a template, nor with the tasks
  feature off, nor when no check is switched on.

  ## What is left alone

  The cascades that close a parent by the saved ticks — `Outline.move/4`
  (and `Repeats` through it), `Outline.sync`, `Outline.restore/1`,
  `TaskConversion`, the outline API — are **not doors**: there the ticks are
  as they were after the last page, door or signal.

  ## The host's signal — `data_changed/1`

  The application tells the module that what a check reads has changed,
  **after the commit** (inside a transaction: `{:error, :in_transaction}`).
  The module re-asks the conditions of those projects and their sub-projects
  in a task of `PhoenixKitProjects.SignalSupervisor` (at most 50 at a time;
  one refused for that is logged and lost). A signal is short-lived: a restart
  between the commit and the task loses it; the next page or door heals it.
  """

  require Logger
  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{CheckCatalog, Checks, Gate, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck, Project}

  @ask_timeout 3_000
  @empty %{ticks: [], hints: [], failed: []}

  defp repo, do: RepoHelper.repo()

  @typedoc "What `refresh/2` answers."
  @type result :: {:ok, %{ticks: [binary()], hints: [binary()], failed: [binary() | :hints]}}

  # ── refresh ─────────────────────────────────────────────────────────

  @doc "Asks the application for the system's conditions of `project_uuids` and writes the answers."
  @spec refresh([binary()], keyword()) :: result()
  def refresh(project_uuids, opts \\ []) when is_list(project_uuids) do
    cond do
      repo().in_transaction?() ->
        Logger.warning(
          "[Projects.SystemChecks] refresh/2 called inside a transaction — the application is not asked"
        )

        {:ok, @empty}

      project_uuids == [] ->
        {:ok, @empty}

      true ->
        case CheckCatalog.enabled_keys() do
          [] -> {:ok, @empty}
          keys -> do_refresh(project_uuids, keys, opts)
        end
    end
  end

  defp do_refresh(project_uuids, keys, opts) do
    case selected(project_uuids, keys, opts) do
      [] ->
        {:ok, @empty}

      pairs ->
        projects = Map.new(pairs, fn {_uuid, row} -> {row.uuid, row.project_uuid} end)

        case capture(Enum.map(pairs, &elem(&1, 0)), keys, Keyword.get(opts, :max_age, 0)) do
          [] ->
            {:ok, @empty}

          captured ->
            answers = captured |> ask(projects, opts) |> to_answers(captured, projects)
            Checks.apply_system(answers, announce: Keyword.get(opts, :announce, false))
        end
    end
  end

  # The conditions that are asked: see the moduledoc.
  defp selected(project_uuids, keys, opts) do
    only = Keyword.get(opts, :only)
    phases = Keyword.get(opts, :phases)

    from(c in AssignmentCheck,
      join: a in Assignment,
      on: a.uuid == c.assignment_uuid,
      join: p in Project,
      on: p.uuid == a.project_uuid,
      where:
        a.project_uuid in ^project_uuids and not p.is_template and is_nil(a.child_project_uuid) and
          c.mode != "manual" and c.check_key in ^keys and
          (c.mode == "system" or is_nil(c.checked_at) or c.checked_by_system),
      select: {c.uuid, a}
    )
    |> maybe(only, fn q, only -> where(q, [_c, a], a.uuid in ^only) end)
    |> maybe(phases, fn q, phases -> where(q, [c], c.phase in ^phases) end)
    |> repo().all()
    |> open_only()
  end

  defp maybe(query, nil, _fun), do: query
  defp maybe(query, value, fun), do: fun.(query, value)

  defp open_only([]), do: []

  defp open_only(pairs) do
    closed = pairs |> Enum.map(&elem(&1, 1)) |> Checks.closed_among()
    Enum.reject(pairs, fn {_uuid, row} -> MapSet.member?(closed, row.uuid) end)
  end

  # One `UPDATE`, no lock: the condition is taken for this question. With a
  # `max_age`, only a condition not taken lately. What it returns is what is
  # asked, and what the answer is judged against.
  defp capture(uuids, keys, max_age) do
    query =
      from(c in AssignmentCheck,
        where: c.uuid in ^uuids and c.mode != "manual" and c.check_key in ^keys,
        update: [set: [system_asked_at: fragment("clock_timestamp()")]],
        select: c
      )

    query =
      if max_age > 0 do
        where(
          query,
          [c],
          is_nil(c.system_asked_at) or
            c.system_asked_at <
              fragment(
                "clock_timestamp() - (? * interval '1 millisecond')",
                type(^max_age, :integer)
              )
        )
      else
        query
      end

    {_n, captured} = repo().update_all(query, [])
    captured
  end

  # ── Asking ──────────────────────────────────────────────────────────

  # `%{check_uuid => answer}`: one question per `(key, params, root)`, the
  # question's answer given to every condition in it.
  defp ask(captured, projects, opts) do
    roots = projects |> Map.values() |> Enum.uniq() |> root_map()
    project_of = &Map.fetch!(projects, &1.assignment_uuid)

    questions =
      captured
      |> Enum.group_by(&{&1.check_key, &1.params, Map.fetch!(roots, project_of.(&1))})
      |> Enum.with_index(1)
      |> Enum.map(fn {{{key, params, root}, members}, ref} ->
        %{
          ref: ref,
          key: key,
          params: params,
          root_project_uuid: root,
          project_uuid: members |> hd() |> project_of.(),
          members: Enum.map(members, & &1.uuid)
        }
      end)

    answers =
      questions
      |> Enum.group_by(&answer_fun(&1.key))
      |> Enum.reject(fn {fun, _} -> is_nil(fun) end)
      |> Enum.to_list()
      |> ask_groups(Keyword.get(opts, :ask_timeout, @ask_timeout))

    for q <- questions,
        check_uuid <- q.members,
        into: %{},
        do: {check_uuid, Map.get(answers, q.ref, :no_answer)}
  end

  defp answer_fun(key) do
    case CheckCatalog.get(key) do
      %{answer: fun} -> fun
      nil -> nil
    end
  end

  # `%{ref => answer}` — every group in parallel, each bounded by the timeout,
  # in tasks nobody is linked to.
  defp ask_groups([], _timeout), do: %{}

  defp ask_groups(groups, timeout) do
    isolated(fn ->
      PhoenixKitProjects.AskSupervisor
      |> Task.Supervisor.async_stream_nolink(
        groups,
        fn {{m, f}, questions} -> {questions, apply(m, f, [Enum.map(questions, &wire/1)])} end,
        timeout: timeout,
        on_timeout: :kill_task,
        ordered: false,
        max_concurrency: length(groups),
        zip_input_on_exit: true
      )
      |> Enum.reduce(%{}, &collect/2)
    end)
  end

  # The stream is linked to the process that runs it: a supervisor that is not
  # running would take that process down with an exit signal nothing catches.
  # So it runs in a process of its own, and the caller only hears how it ended.
  defp isolated(fun) do
    callers = [self() | Process.get(:"$callers", [])]

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        exit({:answers, fun.()})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:answers, answers}} ->
        answers

      {:DOWN, ^ref, :process, ^pid, reason} ->
        Logger.warning(
          "[Projects.SystemChecks] the application was not asked (#{inspect(reason)}): no answer"
        )

        %{}
    end
  end

  # What the application sees of a question.
  defp wire(q), do: Map.take(q, [:ref, :key, :params, :root_project_uuid, :project_uuid])

  defp collect({:ok, {questions, answers}}, acc) when is_map(answers) do
    Enum.reduce(questions, acc, fn q, acc ->
      case Map.fetch(answers, q.ref) do
        {:ok, answer} -> Map.put(acc, q.ref, answer)
        :error -> acc
      end
    end)
  end

  defp collect({:ok, {questions, other}}, acc) do
    Logger.warning(
      "[Projects.SystemChecks] the application answered #{inspect(other)} (not a map): no answer to " <>
        inspect(Enum.map(questions, & &1.key))
    )

    acc
  end

  defp collect({:exit, {{_fun, questions}, reason}}, acc) do
    Logger.warning(
      "[Projects.SystemChecks] the check #{inspect(Enum.map(questions, & &1.key))} did not answer: " <>
        inspect(reason)
    )

    acc
  end

  defp collect({:exit, reason}, acc) do
    Logger.warning("[Projects.SystemChecks] a question did not answer: #{inspect(reason)}")
    acc
  end

  # `%{project_uuid => root_project_uuid}`.
  defp root_map(project_uuids) do
    Map.new(project_uuids, fn uuid ->
      {uuid, (uuid |> Projects.parent_chain() |> List.first() || %{uuid: uuid}).uuid}
    end)
  end

  defp to_answers(by_check, captured, projects) do
    for c <- captured do
      %{
        check_uuid: c.uuid,
        assignment_uuid: c.assignment_uuid,
        project_uuid: Map.fetch!(projects, c.assignment_uuid),
        asked_at: c.system_asked_at,
        snapshot: %{mode: c.mode, check_key: c.check_key, params: c.params, phase: c.phase},
        outcome: Map.get(by_check, c.uuid, :no_answer)
      }
    end
  end

  # ── Doors ───────────────────────────────────────────────────────────

  @doc """
  The door: before a move of `row` (a task row: `uuid`, `project_uuid`,
  `status`) to `to` is judged, ask for the conditions that move judges — the
  row, the tasks closed with it, the tasks above it — and write the answers.
  Does nothing for a move that is not forward to `in_progress` / `done`, for a
  sub-project's row, inside a transaction, or when the project holds no open
  task with a system condition of a switched-on check (one `EXISTS`). `:ok`
  once it has asked: what is refused is the judge's to say, from the ticks
  written here. A database error is not rescued: it raises out of the door,
  as it would out of the write that follows.
  """
  @spec before_move(map(), term()) :: :ok
  def before_move(%{uuid: uuid, project_uuid: project_uuid} = row, to)
      when is_binary(uuid) and is_binary(project_uuid) and to in ["in_progress", "done"] do
    # Inside a transaction (the next-up dialog's write is one) it is skipped
    # silently: the caller asked before it opened. `refresh/2` called there
    # directly is a misuse, and says so.
    if Gate.forward?(row, to) and is_nil(Map.get(row, :child_project_uuid)) and
         not repo().in_transaction?() and system_conditions?(project_uuid) do
      below = if to == "done", do: Enum.map(below_rows(row), & &1.uuid), else: []
      only = [uuid | below] ++ ancestors(uuid)
      refresh([project_uuid], only: only, phases: Gate.phases(to), max_age: 0)
    end

    :ok
  end

  def before_move(_row, _to), do: :ok

  # The cheap question before the set is built (spec §4.2): does this project
  # hold ANY open task with a condition the system answers, of a check that is
  # switched on? One `EXISTS` over the project — a superset of the row, what
  # closes with it and the tasks above it, so a "no" is a certain "nothing to
  # ask", and a plain move costs one statement instead of the outline's reads
  # and one read per level of the climb.
  defp system_conditions?(project_uuid) do
    case CheckCatalog.enabled_keys() do
      [] ->
        false

      keys ->
        repo().exists?(
          from(c in AssignmentCheck,
            join: a in Assignment,
            on: a.uuid == c.assignment_uuid,
            where:
              a.project_uuid == ^project_uuid and is_nil(a.child_project_uuid) and
                a.status != "done" and c.mode != "manual" and c.check_key in ^keys
          )
        )
    end
  end

  defp below_rows(row), do: PhoenixKitProjects.Outline.would_tick_below(row)

  # The row's parents in the project, nearest first, bounded.
  defp ancestors(uuid), do: climb(uuid, [], 20)

  defp climb(_uuid, acc, 0), do: Enum.reverse(acc)

  defp climb(uuid, acc, hops) do
    case repo().one(from(a in Assignment, where: a.uuid == ^uuid, select: a.parent_uuid)) do
      nil -> Enum.reverse(acc)
      parent -> climb(parent, [parent | acc], hops - 1)
    end
  end

  # ── The pages ───────────────────────────────────────────────────────

  @doc """
  Whether a page should ask at all: a check is switched on (a cheap read).
  """
  @spec worth_asking?() :: boolean()
  def worth_asking?, do: CheckCatalog.any_enabled?()

  # ── The host's signal ───────────────────────────────────────────────

  @doc """
  The application's signal that what a check reads changed in these projects
  (`project_uuid | [uuid]`). Call it after the commit. Returns `:ok` once the
  re-asking is handed to `PhoenixKitProjects.SignalSupervisor`, or
  `{:error, :in_transaction}`.
  """
  @spec data_changed(binary() | [binary()]) :: :ok | {:error, :in_transaction}
  def data_changed(project_uuids) do
    uuids = project_uuids |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.uniq()

    cond do
      repo().in_transaction?() ->
        Logger.warning(
          "[Projects.SystemChecks] data_changed/1 called inside a transaction — signal after the commit"
        )

        {:error, :in_transaction}

      uuids == [] ->
        :ok

      true ->
        start_signal(uuids)
    end
  end

  defp start_signal(uuids) do
    case Task.Supervisor.start_child(PhoenixKitProjects.SignalSupervisor, fn ->
           refresh(Projects.subtree_uuids(uuids), max_age: 0, announce: true)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Projects.SystemChecks] signal for #{inspect(uuids)} lost: #{inspect(reason)}"
        )

        :ok
    end
  catch
    :exit, reason ->
      Logger.warning(
        "[Projects.SystemChecks] signal for #{inspect(uuids)} lost: #{inspect(reason)}"
      )

      :ok
  end
end
