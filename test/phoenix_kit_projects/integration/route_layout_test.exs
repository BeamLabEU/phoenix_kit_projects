defmodule PhoenixKitProjects.Integration.RouteLayoutTest do
  @moduledoc """
  The timeline and the calendars of a started project where the strict order
  acts follow the facts: a done step lies where it was done, an open one from
  now on. Everything else keeps the plan walked from the project's start.

  The project starts on Monday 2 March 2026, 00:00, and its weekends do not
  count: a day of work is a weekday from midnight to midnight.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{
    CalendarDisplay,
    Extensions,
    Features,
    Projects,
    QueryCounter,
    Schedule,
    ScheduleLayout
  }

  alias PhoenixKitProjects.Schemas.Project
  alias PhoenixKitProjects.Test.Repo

  @monday ~U[2026-03-02 00:00:00Z]
  # The Wednesday of the week after.
  @now ~U[2026-03-11 00:00:00Z]

  setup do
    Extensions.Registry.refresh()
    :ok
  end

  defp root!(opts \\ []) do
    root = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => "false"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => Keyword.get(opts, :strict, true)})

    if Keyword.get(opts, :start, true) do
      {:ok, root} = Projects.start_project(root, @monday)
      root
    else
      root
    end
  end

  defp days!(project, title, n) do
    task!(project, title, [], %{"estimated_duration" => n, "estimated_duration_unit" => "days"})
  end

  defp write!(%struct{uuid: uuid}, fields),
    do: from(r in struct, where: r.uuid == ^uuid) |> Repo.update_all(set: fields)

  defp done!(row, at, fields \\ []),
    do: write!(row, [status: "done", completed_at: at] ++ fields)

  defp layout(project, now \\ @now) do
    {_items, layout} = tree(project, now)
    layout
  end

  defp tree(project, now \\ @now),
    do: project.uuid |> Projects.get_project() |> ScheduleLayout.tree(now: now)

  defp span(layout, row) do
    %{start: from, end: to} = layout[row.uuid]
    {NaiveDateTime.truncate(from, :second), NaiveDateTime.truncate(to, :second)}
  end

  defp standing(project, now \\ @now) do
    rows = Projects.list_assignments(project.uuid)
    Schedule.of(Projects.get_project(project.uuid), rows, now: now)
  end

  # Block A done early, block B with a step in work, C not begun.
  defp plan!(opts \\ []) do
    root = root!(opts)
    {a, a_link} = subproject!(root, "A")
    a1 = days!(a, "a1", 1)
    a2 = days!(a, "a2", 2)
    {b, b_link} = subproject!(root, "B")
    b1 = days!(b, "b1", 5)
    b2 = days!(b, "b2", 1)
    {c, c_link} = subproject!(root, "C")
    c1 = days!(c, "c1", 3)

    done!(a1, ~U[2026-03-02 15:00:00Z], started_at: ~U[2026-03-02 09:00:00Z])
    done!(a2, ~U[2026-03-06 00:00:00Z])
    write!(b1, status: "in_progress", started_at: ~U[2026-03-09 00:00:00Z])

    %{
      root: root,
      a_link: a_link,
      b_link: b_link,
      c_link: c_link,
      a1: a1,
      a2: a2,
      b1: b1,
      b2: b2,
      c1: c1
    }
  end

  test "done steps lie where they were done, open ones follow from now" do
    p = plan!()
    layout = layout(p.root)

    assert span(layout, p.a1) == {~N[2026-03-02 09:00:00], ~N[2026-03-02 15:00:00]}
    # No real start is stored: its two days back from the end.
    assert span(layout, p.a2) == {~N[2026-03-04 00:00:00], ~N[2026-03-06 00:00:00]}
    # In work since Monday the 9th, five days: until the end of Friday.
    assert span(layout, p.b1) == {~N[2026-03-09 00:00:00], ~N[2026-03-14 00:00:00]}
    assert span(layout, p.b2) == {~N[2026-03-14 00:00:00], ~N[2026-03-17 00:00:00]}
    assert span(layout, p.c1) == {~N[2026-03-17 00:00:00], ~N[2026-03-20 00:00:00]}
  end

  test "a block's bar covers its steps" do
    p = plan!()
    layout = layout(p.root)

    assert span(layout, p.a_link) == {~N[2026-03-02 09:00:00], ~N[2026-03-06 00:00:00]}
    assert span(layout, p.b_link) == {~N[2026-03-09 00:00:00], ~N[2026-03-17 00:00:00]}
    assert span(layout, p.c_link) == {~N[2026-03-17 00:00:00], ~N[2026-03-20 00:00:00]}
  end

  test "the forecast is the end of the last bar, and the days left laid out from now end there" do
    p = plan!()
    last = p.root |> layout() |> Map.values() |> Enum.map(& &1.end) |> Enum.max(NaiveDateTime)
    standing = standing(p.root)

    assert DateTime.to_naive(standing.projected_end) == last
    # Three of b1, one of b2, three of c1.
    assert_in_delta standing.remaining.days, 7, 0.0001

    assert p.root |> Project.eta_from(@now, standing.remaining.days * 8) |> DateTime.to_naive() ==
             last
  end

  test "a step in work past its length ends now, and what follows starts now" do
    root = root!()
    late = days!(root, "late", 1)
    next = days!(root, "next", 1)
    write!(late, status: "in_progress", started_at: ~U[2026-03-05 00:00:00Z])

    layout = layout(root)
    assert span(layout, late) == {~N[2026-03-05 00:00:00], ~N[2026-03-11 00:00:00]}
    assert span(layout, next) == {~N[2026-03-11 00:00:00], ~N[2026-03-12 00:00:00]}
    assert_in_delta standing(root).remaining.days, 1, 0.0001
  end

  test "a step in work with its progress tracked has the rest of its length ahead" do
    root = root!()
    row = days!(root, "tracked", 4)

    write!(row,
      status: "in_progress",
      started_at: ~U[2026-03-05 00:00:00Z],
      track_progress: true,
      progress_pct: 50
    )

    assert span(layout(root), row) == {~N[2026-03-05 00:00:00], ~N[2026-03-13 00:00:00]}
  end

  test "a done step's length back from its end stops at the project's start" do
    root = root!()
    row = days!(root, "long", 10)
    done!(row, ~U[2026-03-04 00:00:00Z])

    assert span(layout(root), row) == {~N[2026-03-02 00:00:00], ~N[2026-03-04 00:00:00]}
  end

  test "a step left out as not needed is a moment, not a stretch of work" do
    root = root!()
    row = days!(root, "optional", 3)
    done!(row, ~U[2026-03-04 10:00:00Z], skipped: true)

    assert span(layout(root), row) == {~N[2026-03-04 10:00:00], ~N[2026-03-04 10:00:00]}
  end

  test "a step with its own dates stays on them, and the forecast reaches as far" do
    root = root!()
    days!(root, "first", 1)
    pinned = days!(root, "fitting", 1)
    write!(pinned, start_date: ~D[2026-04-01], end_date: ~D[2026-04-02])

    layout = layout(root)
    assert %{pinned: {~D[2026-04-01], ~D[2026-04-02]}} = layout[pinned.uuid]

    standing = standing(root)
    assert DateTime.to_naive(standing.projected_end) == layout[pinned.uuid].end

    assert_in_delta Project.work_hours_between(root, @now, standing.projected_end) / 8,
                    standing.remaining.days,
                    0.0001
  end

  test "a task with subtasks covers them, and every row has its place" do
    root = root!()
    parent = days!(root, "Fitting", 9)
    first = subtask!(parent, "Frame")
    second = subtask!(parent, "Doors")

    for row <- [first, second],
        do: write!(row, estimated_duration: 1, estimated_duration_unit: "days")

    done!(first, ~U[2026-03-05 00:00:00Z])

    {items, layout} = tree(root)
    assert MapSet.new(items, & &1.uuid) == MapSet.new(Map.keys(layout))
    assert span(layout, parent) == {~N[2026-03-04 00:00:00], ~N[2026-03-12 00:00:00]}
  end

  test "late on a calendar is what it is on the page: the planned end has passed" do
    p = plan!()
    layout = layout(p.root)
    late? = &CalendarDisplay.task_late?(Projects.get_assignment(&1.uuid), layout[&1.uuid], &2)
    now = DateTime.to_naive(@now)

    # Planned: b1 until 12 March, b2 until the 13th, c1 until the 18th.
    refute late?.(p.b1, now)
    assert late?.(p.b1, ~N[2026-03-12 12:00:00])
    assert late?.(p.b_link, ~N[2026-03-12 12:00:00])
    refute late?.(p.b2, ~N[2026-03-12 12:00:00])
    refute late?.(p.a1, ~N[2026-04-12 12:00:00])
  end

  test "a planned end on a Friday is not missed until Monday" do
    root = root!()
    row = days!(root, "week", 5)
    span = layout(root)[row.uuid]
    late? = &CalendarDisplay.task_late?(Projects.get_assignment(row.uuid), span, &1)

    refute late?.(~N[2026-03-08 12:00:00])
    assert late?.(~N[2026-03-09 12:00:00])
  end

  test "a done step's length goes back by its own weekend rule" do
    root = root!()
    row = days!(root, "drying", 5)
    write!(row, counts_weekends: true)
    done!(row, ~U[2026-03-09 00:00:00Z])

    assert span(layout(root), row) == {~N[2026-03-04 00:00:00], ~N[2026-03-09 00:00:00]}
  end

  test "a step in work with no stored start begins now" do
    root = root!()
    row = days!(root, "in work", 2)
    write!(row, status: "in_progress", started_at: nil)

    assert span(layout(root), row) == {~N[2026-03-11 00:00:00], ~N[2026-03-13 00:00:00]}
  end

  test "a block whose row is not accepted yet goes by its own plan" do
    root = root!()
    days!(root, "before", 10)
    {block, link} = subproject!(root, "Offered")
    row = days!(block, "step", 3)
    write!(block, started_at: ~U[2026-03-09 00:00:00Z])
    write!(link, review_status: "pending")

    layout = layout(block)
    assert span(layout, row) == {~N[2026-03-11 00:00:00], ~N[2026-03-14 00:00:00]}
    assert NaiveDateTime.compare(layout[row.uuid].due, ~N[2026-03-12 00:00:00]) == :eq
  end

  test "a date on a block's own row is no promise, in a block without steps either" do
    root = root!()
    {_empty, link} = subproject!(root, "Empty")
    write!(link, deadline: ~U[2026-03-04 00:00:00Z])
    assert layout(root)[link.uuid].due == nil
  end

  test "a block opened by itself has the days, and the planned ends, of the project's timeline" do
    p = plan!()
    {inner, _} = subproject!(Projects.get_project(p.c1.project_uuid), "Inner")
    deep = days!(inner, "deep", 2)
    whole = layout(p.root)

    for {row, rows} <- [
          {p.a1, [p.a1, p.a2]},
          {p.b1, [p.b1, p.b2]},
          {p.c1, [p.c1, deep]},
          {deep, [deep]}
        ],
        started <- [nil, @monday] do
      block = Projects.get_project(row.project_uuid)
      write!(block, started_at: started)
      {items, layout} = tree(block)

      assert Map.take(layout, Enum.map(rows, & &1.uuid)) ==
               Map.take(whole, Enum.map(rows, & &1.uuid))

      assert Enum.sort(Map.keys(layout)) == items |> Enum.map(& &1.uuid) |> Enum.sort()
      assert Enum.find(items, &(&1.uuid == row.uuid)).parent_uuid == nil
    end
  end

  test "without the strict order, or before the start, the plan is laid out as before" do
    p = plan!(strict: false)
    layout = layout(p.root)

    assert span(layout, p.a1) == {~N[2026-03-02 00:00:00], ~N[2026-03-03 00:00:00]}
    assert span(layout, p.b1) == {~N[2026-03-05 00:00:00], ~N[2026-03-12 00:00:00]}
    refute Map.has_key?(layout[p.b1.uuid], :due)

    waiting = root!(start: false)
    row = days!(waiting, "step", 1)
    done!(row, ~U[2026-03-04 00:00:00Z])
    {start, _} = span(layout(waiting), row)
    assert NaiveDateTime.diff(NaiveDateTime.utc_now(), start, :second) < 60
  end

  test "each project of a list is laid out by its own rule, in one set of reads" do
    [route, plain] = plans = [plan!(), plan!(strict: false)]
    projects = Enum.map(plans, &Projects.get_project(&1.root.uuid))
    [{_, one}, {_, two}] = ScheduleLayout.trees(projects, now: @now)

    assert span(one, route.a1) |> elem(1) == ~N[2026-03-02 15:00:00]
    assert span(two, plain.a1) |> elem(1) == ~N[2026-03-03 00:00:00]

    more = projects ++ for _ <- 1..4, do: Projects.get_project(plan!().root.uuid)
    {_, few_reads} = QueryCounter.count(fn -> ScheduleLayout.trees(projects) end)
    {_, more_reads} = QueryCounter.count(fn -> ScheduleLayout.trees(more) end)
    assert few_reads == more_reads

    blocks =
      for %{root: root} <- plans ++ [plan!()],
          do: hd(Projects.list_assignments(root.uuid)).child_project

    {_, one_read} = QueryCounter.count(fn -> ScheduleLayout.trees(Enum.take(blocks, 1)) end)
    {_, all_reads} = QueryCounter.count(fn -> ScheduleLayout.trees(blocks) end)
    assert one_read == all_reads
  end
end
