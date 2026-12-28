defmodule PhoenixKitProjects.SystemChecks do
  @moduledoc """
  Asks the application that declared a check about the conditions the system
  answers (`mode` `system` / `system_or_manual`) and writes what it said
  through `Checks.apply_system/2`.

  The application (`CheckCatalog`: `answer/1`) is asked **only outside a
  transaction**, once per `(check, params, root project)`, each under a 3 s
  timeout, in tasks not linked to the caller. A host that raises, exits, is
  late or answers in a wrong shape is "no answer": the tick stays, the hint is
  `host_unavailable`, and the caller never fails.

  It is asked in three places:

    * a **door** (`before_move/2`, `max_age: 0`) — before a move forward to
      `in_progress` or `done` is judged, so a person or the API is judged by
      ticks no older than their own question. (One overtaken: when a newer
      question takes the condition before the answer is in, the answer is
      dropped and the move is judged by the tick as saved.) The cascades that close a parent
      by the saved ticks (`Outline`, `Repeats`, `TaskConversion`) are not doors;
    * a **page** that opens, in the background (`refresh/2`, `max_age: 20_000`);
    * the host's **signal** (`data_changed/1`), sent after its commit. It is
      not durable: the next page or door heals a lost one.

  Asked: conditions that are not manual, of a switched-on check, on an open
  task row outside templates and archived projects (read-only for the system
  too); for `system_or_manual` not where a person's tick stands.
  """

  require Logger
  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{CheckCatalog, Checks, Gate, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck, Project}

  @ask_timeout 3_000
  # A question ends by itself this much later: whoever asked, and would stop
  # it, may be gone (a page that was closed).
  @ask_grace 1_000
  @empty %{ticks: [], hints: [], failed: []}

  defp repo, do: RepoHelper.repo()

  @typedoc "What `refresh/2` answers."
  @type result :: {:ok, %{ticks: [binary()], hints: [binary()], failed: [binary()]}}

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
            answers = captured |> ask(projects) |> to_answers(captured, projects)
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
        a.project_uuid in ^project_uuids and not p.is_template and is_nil(p.archived_at) and
          is_nil(a.child_project_uuid) and c.mode != "manual" and c.check_key in ^keys and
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

  # The conditions are taken for this question. With a `max_age`, only those
  # not taken lately. What it returns is what is asked, and what the answer is
  # judged against. One statement, its rows locked by uuid as the write of the
  # answers locks them: in another order a page's question and a person's Done
  # could wait for each other.
  defp capture(uuids, keys, max_age) do
    taken =
      from(c in AssignmentCheck,
        where: c.uuid in ^uuids and c.mode != "manual" and c.check_key in ^keys,
        order_by: c.uuid,
        lock: "FOR NO KEY UPDATE",
        select: %{uuid: c.uuid}
      )

    taken =
      if max_age > 0 do
        where(
          taken,
          [c],
          is_nil(c.system_asked_at) or
            c.system_asked_at <
              fragment(
                "clock_timestamp() - (? * interval '1 millisecond')",
                type(^max_age, :integer)
              )
        )
      else
        taken
      end

    {_n, captured} =
      from(c in AssignmentCheck,
        join: t in subquery(taken),
        on: t.uuid == c.uuid,
        update: [set: [system_asked_at: fragment("clock_timestamp()")]],
        select: c
      )
      |> repo().update_all([])

    captured
  end

  # ── Asking ──────────────────────────────────────────────────────────

  # `%{check_uuid => answer}`: one question per `(key, params, root)`, the
  # question's answer given to every condition in it.
  defp ask(captured, projects) do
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
      |> ask_groups()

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
  # in tasks nobody is linked to. Not a stream: that one is linked to its
  # caller, and a supervisor that stops under it would take the caller along.
  defp ask_groups(groups) do
    started =
      for {_fun, questions} = group <- groups, task = start_question(group), into: %{} do
        {task.ref, {task, questions}}
      end

    started
    |> Enum.map(fn {_ref, {task, _questions}} -> task end)
    |> Task.yield_many(timeout: @ask_timeout, on_timeout: :kill_task)
    |> Enum.reduce(%{}, fn {task, result}, acc ->
      {_task, questions} = Map.fetch!(started, task.ref)
      collect(result, questions, acc)
    end)
  end

  defp start_question({{m, f}, questions}) do
    Task.Supervisor.async_nolink(PhoenixKitProjects.AskSupervisor, fn ->
      {:ok, limit} = :timer.kill_after(@ask_timeout + @ask_grace)
      answers = apply(m, f, [Enum.map(questions, &wire/1)])
      :timer.cancel(limit)
      answers
    end)
  catch
    :exit, reason ->
      Logger.warning(
        "[Projects.SystemChecks] the application was not asked, no answer: #{inspect(reason)}"
      )

      nil
  end

  # What the application sees of a question.
  defp wire(q), do: Map.take(q, [:ref, :key, :params, :root_project_uuid, :project_uuid])

  defp collect({:ok, answers}, questions, acc) when is_map(answers) do
    Enum.reduce(questions, acc, fn q, acc ->
      case Map.fetch(answers, q.ref) do
        {:ok, answer} -> Map.put(acc, q.ref, answer)
        :error -> acc
      end
    end)
  end

  defp collect({:ok, other}, questions, acc) do
    Logger.warning(
      "[Projects.SystemChecks] the application answered #{inspect(other)} (not a map): no answer to " <>
        inspect(Enum.map(questions, & &1.key))
    )

    acc
  end

  defp collect(failed, questions, acc) do
    reason = with {:exit, reason} <- failed, do: reason

    Logger.warning(
      "[Projects.SystemChecks] the check #{inspect(Enum.map(questions, & &1.key))} did not answer: " <>
        inspect(reason || :timeout)
    )

    acc
  end

  # `%{project_uuid => root_project_uuid}`; a project that is gone is its own.
  defp root_map(project_uuids) do
    lines = Projects.lines(project_uuids)

    Map.new(project_uuids, fn uuid ->
      {uuid, lines |> Map.get(uuid, [%{uuid: uuid}]) |> List.last() |> Map.fetch!(:uuid)}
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

  # The cheap question before the set is built: does this project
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
