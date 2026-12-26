defmodule PhoenixKitProjects.Integration.RouteScheduleTest do
  @moduledoc """
  How a project stands where the strict order acts: behind only when a step's
  planned end has passed. Elsewhere the straight line of expected percent stays.

      root (strict order), started Monday 2 March 2026, 00:00
        A:  a1 (1 day), a2 (2 days)     planned to end on 3 and 5 March, 00:00
        B:  b1 (3 days)                 planned to end on 10 March, 00:00
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{
    CalendarDisplay,
    Extensions,
    Features,
    Order,
    Projects,
    QueryCounter,
    Schedule,
    ScheduleLayout
  }

  alias PhoenixKitProjects.Schemas.Project
  alias PhoenixKitProjects.Test.Repo

  @monday ~U[2026-03-02 00:00:00Z]

  setup do
    Extensions.Registry.refresh()
    :ok
  end

  defp root!(opts \\ []) do
    root = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => "false"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => Keyword.get(opts, :strict, true)})
    {:ok, root} = Projects.start_project(root, @monday)
    root
  end

  defp days!(project, title, n) do
    task!(project, title, [], %{"estimated_duration" => n, "estimated_duration_unit" => "days"})
  end

  defp plan!(opts \\ []) do
    root = root!(opts)
    {a, _} = subproject!(root, "A")
    a1 = days!(a, "a1", 1)
    a2 = days!(a, "a2", 2)
    {b, _} = subproject!(root, "B")
    b1 = days!(b, "b1", 3)
    %{root: root, a: a, b: b, a1: a1, a2: a2, b1: b1}
  end

  defp write!(%struct{uuid: uuid}, fields),
    do: from(r in struct, where: r.uuid == ^uuid) |> Repo.update_all(set: fields)

  defp done!(row, at) do
    write!(row, status: "done", completed_at: at, progress_pct: 100)
    Projects.recompute_project_completion(row.project_uuid)
  end

  defp standing(project, now) do
    rows = Projects.list_assignments(project.uuid)

    blocks =
      for %{child_project: %Project{} = child} = a <- rows,
          into: %{},
          do: {a.uuid, Projects.project_summary(child)}

    Schedule.of(Projects.get_project(project.uuid), rows, blocks: blocks, now: now)
  end

  test "no mark in the first minute, nor while no planned end has passed" do
    %{root: root} = plan!()

    assert %{mark: nil, delta_label: nil} = standing(root, ~U[2026-03-02 00:01:00Z])
    assert %{mark: nil} = standing(root, ~U[2026-03-02 23:00:00Z])
  end

  test "behind from the planned end of an open step, by the working time since" do
    %{root: root, a1: a1} = plan!()

    assert %{mark: :behind, delta_label: "1 working day"} =
             standing(root, ~U[2026-03-04 00:00:00Z])

    done!(a1, ~U[2026-03-03 20:00:00Z])
    # The next one's end is not until the 5th.
    assert %{mark: nil} = standing(root, ~U[2026-03-04 12:00:00Z])
    assert %{mark: :behind} = standing(root, ~U[2026-03-05 12:00:00Z])
  end

  test "of several late steps the longest delay is said" do
    %{root: root} = plan!()
    # a1 is three working days late, a2 one.
    assert %{mark: :behind, delta_label: "3 working days"} =
             standing(root, ~U[2026-03-06 00:00:00Z])
  end

  # Whether something is late, asked in the three places that say it: they
  # answer the same.
  defp late?(project, now) do
    project = Projects.get_project(project.uuid)
    page = standing(project, now).mark in [:behind, :overdue]
    list = Schedule.in_routes([project], now: now)[project.uuid].late?
    {items, layout} = ScheduleLayout.tree(project, now: now)
    at = DateTime.to_naive(now)

    calendar =
      Enum.any?(items, &CalendarDisplay.task_late?(&1.assignment, layout[&1.uuid], at))

    assert {page, list, calendar} == {page, page, page}
    page
  end

  defp started!(at) do
    root = root!()
    write!(root, started_at: at)
    root
  end

  test "a step that was to end during a day is late when that working day is over" do
    # Two days from Wednesday 10:15: planned to end on Friday 10:15.
    root = started!(~U[2026-03-04 10:15:00Z])
    days!(root, "first", 2)
    days!(root, "rest", 9)

    refute late?(root, ~U[2026-03-06 10:16:00Z])
    refute late?(root, ~U[2026-03-07 12:00:00Z])
    refute late?(root, ~U[2026-03-09 00:00:00Z])
    assert late?(root, ~U[2026-03-09 12:00:00Z])

    # Counted from the end of that day.
    assert %{mark: :behind, delta_label: "1 working day"} =
             standing(root, ~U[2026-03-10 00:00:00Z])
  end

  test "nor is the project overdue before the day of its last planned end is over" do
    root = started!(~U[2026-03-04 10:15:00Z])
    days!(root, "only", 2)

    refute late?(root, ~U[2026-03-06 18:00:00Z])
    refute late?(root, ~U[2026-03-08 12:00:00Z])
    assert %{mark: :overdue, delta_label: "3 days"} = standing(root, ~U[2026-03-09 12:00:00Z])
  end

  test "where weekends count, a day is over at its midnight, Saturday too" do
    root = started!(~U[2026-03-04 10:15:00Z])
    write!(root, counts_weekends: true)
    days!(root, "first", 3)
    days!(root, "rest", 9)

    refute late?(root, ~U[2026-03-07 23:00:00Z])
    assert late?(root, ~U[2026-03-08 01:00:00Z])
  end

  # Two days, planned to end on 4 March by its length, then three days and one.
  defp promised!(fields) do
    root = root!()
    [first, second, _] = [days!(root, "first", 2), days!(root, "second", 3), days!(root, "z", 1)]
    if fields != [], do: write!(first, fields)
    %{root: root, first: first, second: second}
  end

  test "a start date of its own is a promise: the step from then for its length, the next after it" do
    %{root: root, first: first} = promised!(start_date: ~D[2026-04-01])

    # The whole project's lengths end on 10 March: that is no plan any more.
    for now <- [~U[2026-03-05 00:00:00Z], ~U[2026-03-12 00:00:00Z], ~U[2026-04-02 23:00:00Z]],
        do: refute(late?(root, now))

    assert late?(root, ~U[2026-04-03 12:00:00Z])

    # The next one has its three days from there: Friday, Monday, Tuesday.
    done!(first, ~U[2026-04-03 00:00:00Z])
    refute late?(root, ~U[2026-04-07 23:00:00Z])
    assert late?(root, ~U[2026-04-08 12:00:00Z])
  end

  test "an end date of its own is a promise until that day is over" do
    %{root: root} = promised!(end_date: ~D[2026-03-20])

    for now <- [~U[2026-03-05 00:00:00Z], ~U[2026-03-20 23:00:00Z], ~U[2026-03-22 12:00:00Z]],
        do: refute(late?(root, now))

    assert late?(root, ~U[2026-03-23 12:00:00Z])
  end

  test "a deadline is a promise until that moment, and comes before the dates" do
    %{root: root, first: first} =
      promised!(deadline: ~U[2026-03-19 15:00:00Z], end_date: ~D[2026-03-31])

    refute late?(root, ~U[2026-03-19 14:59:00Z])
    assert late?(root, ~U[2026-03-19 18:00:00Z])
    assert %{delta_label: "1 hour"} = standing(root, ~U[2026-03-19 18:00:00Z])

    # Three days from Thursday 15:00, so until the end of Tuesday.
    write!(first, status: "done", completed_at: ~U[2026-03-19 15:00:00Z])
    refute late?(root, ~U[2026-03-24 23:00:00Z])
    assert late?(root, ~U[2026-03-25 12:00:00Z])
  end

  test "a promise before the plan's end holds the step, not the ones after it" do
    %{root: root, first: first} = promised!(deadline: ~U[2026-03-03 00:00:00Z])

    assert late?(root, ~U[2026-03-03 12:00:00Z])
    done!(first, ~U[2026-03-03 12:00:00Z])
    refute late?(root, ~U[2026-03-06 23:00:00Z])
    assert late?(root, ~U[2026-03-09 12:00:00Z])
  end

  test "a promise is no estimate: the forecast and the days left are the walk's" do
    %{root: plain} = promised!([])
    %{root: agreed} = promised!(deadline: ~U[2026-03-19 15:00:00Z])
    now = ~U[2026-03-05 00:00:00Z]
    [one, two] = for root <- [plain, agreed], do: standing(root, now)

    assert one.projected_end == two.projected_end
    assert one.remaining == two.remaining
  end

  test "a promise is no head start: ahead is a forecast before the end by the lengths" do
    for fields <- [
          [deadline: ~U[2026-03-19 15:00:00Z]],
          [start_date: ~D[2026-04-01]],
          [end_date: ~D[2026-03-20]]
        ] do
      %{root: root} = promised!(fields)
      assert %{mark: nil, delta_label: nil} = standing(root, ~U[2026-03-02 00:01:00Z])
    end

    %{root: root, first: first} = promised!(deadline: ~U[2026-03-19 15:00:00Z])
    done!(first, ~U[2026-03-02 12:00:00Z])

    assert %{mark: :ahead, delta_label: "1.5 working days"} =
             standing(root, ~U[2026-03-02 12:00:00Z])
  end

  test "a step without an estimate can be late by its promise only" do
    root = root!()
    call = task!(root, "Call")
    days!(root, "rest", 9)
    refute late?(root, ~U[2026-03-05 00:00:00Z])

    write!(call, deadline: ~U[2026-03-04 00:00:00Z])
    assert late?(root, ~U[2026-03-05 00:00:00Z])
  end

  test "a task whose subtask has a promise is late when that is, on its own dates too" do
    root = root!()
    parent = days!(root, "Fitting", 9)
    sub = subtask!(parent, "Frame")
    days!(root, "rest", 30)

    write!(sub,
      estimated_duration: 1,
      estimated_duration_unit: "days",
      deadline: ~U[2026-03-05 00:00:00Z]
    )

    write!(parent, start_date: ~D[2026-03-02], end_date: ~D[2026-03-03])

    {_, layout} = ScheduleLayout.tree(Projects.get_project(root.uuid), now: @monday)
    assert layout[parent.uuid].due == layout[sub.uuid].due
    refute late?(root, ~U[2026-03-04 12:00:00Z])
    assert late?(root, ~U[2026-03-05 12:00:00Z])
  end

  test "a delay is measured by the rule of the step's own project, and worded by the page's" do
    root = root!()
    {block, _} = subproject!(root, "Weekend work")
    write!(block, counts_weekends: true, started_at: @monday)
    # Until Saturday 7 March, 00:00.
    days!(Projects.get_project(block.uuid), "seven days a week", 5)
    days!(root, "rest", 9)

    now = ~U[2026-03-08 12:00:00Z]
    for project <- [root, block], do: assert(late?(project, now))
    assert %{mark: :behind, delta_label: "1.5 working days"} = standing(root, now)
    assert %{mark: :behind, delta_label: "1.5 days"} = standing(block, now)
  end

  test "a block under a project that has ended has no mark" do
    %{root: root, b: b} = started_together!()
    now = ~U[2026-04-10 00:00:00Z]
    assert %{mark: :behind} = standing(b, now)

    write!(root, completed_at: ~U[2026-03-05 00:00:00Z])
    assert %{mark: nil, delta_label: nil} = standing(b, now)
    assert %{late?: false} = Schedule.in_routes([Projects.get_project(b.uuid)], now: now)[b.uuid]
  end

  test "a sub-project of a template is the top of its own line" do
    template = root!()
    {block, _} = subproject!(template, "Copy me")
    {:ok, block} = Features.set_flags(block, %{"strict_order" => true})
    write!(block, started_at: @monday)
    write!(template, is_template: true)
    uuid = block.uuid

    assert %{^uuid => [%{uuid: ^uuid}]} = Order.routes([uuid])
  end

  test "outside a route the work of a task with subtasks is theirs" do
    root = root!(strict: false)
    parent = days!(root, "Fitting", 9)
    sub = subtask!(parent, "Frame")
    write!(sub, estimated_duration: 1, estimated_duration_unit: "days")

    assert standing(root, ~U[2026-03-02 12:00:00Z]).total.days == 1
  end

  test "a weekend after the planned end is not a delay" do
    root = root!()
    days!(root, "week", 5)
    days!(root, "next", 5)

    assert %{mark: nil} = standing(root, ~U[2026-03-08 12:00:00Z])
    assert %{mark: :behind} = standing(root, ~U[2026-03-09 12:00:00Z])
  end

  test "a step with no estimate has no planned end to miss" do
    root = root!()
    task!(root, "Call")
    days!(root, "Drawings", 2)
    days!(root, "Assembly", 5)

    assert %{mark: nil} = standing(root, ~U[2026-03-03 00:00:00Z])
    assert %{mark: :behind} = standing(root, ~U[2026-03-04 12:00:00Z])
  end

  test "a task with subtasks is judged by them" do
    root = root!()
    parent = days!(root, "Fitting", 9)
    sub = subtask!(parent, "Frame")
    write!(sub, estimated_duration: 1, estimated_duration_unit: "days")
    days!(root, "Rest", 8)

    assert %{mark: :behind, delta_label: "1 working day"} =
             standing(root, ~U[2026-03-04 00:00:00Z])
  end

  test "ahead from a whole day on, less than that is no mark" do
    %{root: root, a1: a1, a2: a2} = plan!()
    done!(a1, ~U[2026-03-02 12:00:00Z])
    assert %{mark: nil} = standing(root, ~U[2026-03-02 12:00:00Z])

    done!(a2, ~U[2026-03-02 13:00:00Z])

    assert %{mark: :ahead, delta_label: "2.5 working days"} =
             standing(root, ~U[2026-03-02 12:00:00Z])
  end

  test "past the project's own planned end it is overdue, as before" do
    %{root: root} = plan!()
    assert %{mark: :overdue, delta_label: "2 days"} = standing(root, ~U[2026-03-12 00:00:00Z])
  end

  test "without the strict order the straight line stays" do
    %{root: root} = plan!(strict: false)

    assert %{mark: :behind, delta_label: "< 1 hour"} = standing(root, ~U[2026-03-02 00:01:00Z])

    assert %{mark: :behind, delta_label: "1 working day"} =
             standing(root, ~U[2026-03-03 00:00:00Z])
  end

  test "the flag of a project above acts, and an archived one above takes the mark away" do
    top = root!()
    inner = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => "false"})
    {:ok, inner} = Projects.start_project(inner, @monday)
    days!(inner, "step", 1)
    days!(inner, "next", 5)
    {:ok, _} = Projects.link_subproject(top.uuid, inner.uuid)

    assert %{mark: nil} = standing(inner, ~U[2026-03-02 10:00:00Z])
    assert %{mark: :behind} = standing(inner, ~U[2026-03-03 10:00:00Z])

    write!(top, archived_at: ~U[2026-03-03 00:00:00Z])
    assert %{mark: nil} = standing(inner, ~U[2026-03-03 10:00:00Z])
  end

  # Every block is started with the project, long before its turn:
  #   A: a1 (10 days), planned to end with Friday 13 March
  #   B: b1 (1 day), b2 (2 days), planned to end on 17 and 19 March, 00:00
  defp started_together! do
    root = root!()
    {a, _} = subproject!(root, "A")
    a1 = days!(a, "a1", 10)
    {b, _} = subproject!(root, "B")
    [b1, b2] = [days!(b, "b1", 1), days!(b, "b2", 2)]
    for block <- [a, b], do: {:ok, _} = Projects.start_project(block, @monday)
    %{root: root, a: a, b: b, a1: a1, b1: b1, b2: b2}
  end

  test "a block started with the project is not behind before its turn" do
    %{root: root, b: b, b2: b2} = started_together!()

    for now <- [~U[2026-03-02 00:01:00Z], ~U[2026-03-06 00:00:00Z], ~U[2026-03-13 00:00:00Z]] do
      assert %{mark: nil, delta_label: nil} = standing(b, now)
    end

    # Its own three days of work, ending where the project's timeline ends them.
    now = ~U[2026-03-06 00:00:00Z]
    {_, layout} = ScheduleLayout.tree(Projects.get_project(root.uuid), now: now)
    standing = standing(b, now)
    assert standing.remaining.days == 3

    assert NaiveDateTime.compare(DateTime.to_naive(standing.projected_end), layout[b2.uuid].end) ==
             :eq

    assert DateTime.compare(standing.projected_end, ~U[2026-03-24 00:00:00Z]) == :gt
  end

  test "past a planned end the project and the block say the same delay" do
    %{root: root, b: b, a1: a1} = started_together!()
    done!(a1, ~U[2026-03-14 00:00:00Z])

    for {project, now} <- [
          {root, ~U[2026-03-16 23:00:00Z]},
          {b, ~U[2026-03-16 23:00:00Z]}
        ],
        do: assert(%{mark: nil} = standing(project, now))

    now = ~U[2026-03-18 00:00:00Z]
    assert %{mark: :behind, delta_label: label} = standing(root, now)
    assert %{mark: :behind, delta_label: ^label} = standing(b, now)
    assert label == "1 working day"
  end

  test "a block past its last planned end is behind, never overdue by its own start" do
    %{b: b, a1: a1} = started_together!()
    done!(a1, ~U[2026-03-14 00:00:00Z])
    assert %{mark: :behind} = standing(b, ~U[2026-04-10 00:00:00Z])
  end

  test "ahead is the same on both pages" do
    %{root: root, b: b, a1: a1, b1: b1} = started_together!()
    done!(a1, ~U[2026-03-09 00:00:00Z])
    write!(b1, status: "in_progress", started_at: ~U[2026-03-09 00:00:00Z])

    for project <- [root, b] do
      assert %{mark: :ahead, delta_label: "5 working days"} =
               standing(project, ~U[2026-03-09 12:00:00Z])
    end
  end

  test "an archived or finished project has no mark, with or without the strict order" do
    for strict <- [true, false] do
      %{root: root} = plan!(strict: strict)
      write!(root, archived_at: ~U[2026-03-04 00:00:00Z])
      assert %{mark: nil, delta_label: nil} = standing(root, ~U[2026-03-20 00:00:00Z])

      write!(root, archived_at: nil, completed_at: ~U[2026-03-05 00:00:00Z])

      assert %{mark: nil, projected_end: ~U[2026-03-05 00:00:00Z]} =
               standing(root, ~U[2026-03-20 00:00:00Z])
    end
  end

  test "the reads do not grow with the steps or the blocks" do
    %{root: small} = plan!()
    big = root!()

    for name <- ~w(A B C D) do
      {block, _} = subproject!(big, name)
      for n <- 1..6, do: days!(block, "#{name}#{n}", 1)
    end

    reads = fn project ->
      project = Projects.get_project(project.uuid)
      rows = Projects.list_assignments(project.uuid)
      {_, n} = QueryCounter.count(fn -> Schedule.of(project, rows, now: @monday) end)
      n
    end

    assert reads.(small) == reads.(big)
    [small_block, big_block] = for root <- [small, big], do: block!(root)
    assert reads.(small_block) == reads.(big_block)
  end

  defp block!(root) do
    [%{child_project_uuid: uuid} | _] = Projects.list_assignments(root.uuid)
    {:ok, block} = uuid |> Projects.get_project() |> Projects.start_project(@monday)
    block
  end
end
