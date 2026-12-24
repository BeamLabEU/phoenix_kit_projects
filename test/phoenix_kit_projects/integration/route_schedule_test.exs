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

  alias PhoenixKitProjects.{Extensions, Features, Projects, QueryCounter, Schedule}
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
  end
end
