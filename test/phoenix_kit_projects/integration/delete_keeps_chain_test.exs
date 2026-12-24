defmodule PhoenixKitProjects.Integration.DeleteKeepsChainTest do
  @moduledoc """
  Deleting a task where the strict order acts keeps the chain: what waited on
  it waits on what it waited on, and whose turn has come goes on. Where the
  strict order is off a delete changes nothing around it.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Dependency}
  alias PhoenixKitProjects.Test.Repo

  setup context do
    PhoenixKitProjects.Extensions.Registry.refresh()
    project = fixture_project(%{"start_mode" => "immediate"})

    {:ok, project} =
      Features.set_flags(project, %{
        "strict_order" => Map.get(context, :strict, true),
        "turn_passing" => Map.get(context, :passing, true)
      })

    %{project: project}
  end

  defp step!(project, title, status \\ "waiting")

  # Completion is not a field a create takes.
  defp step!(project, title, "done") do
    {:ok, row} = Projects.complete_assignment(step!(project, title, "todo"), nil)
    row
  end

  defp step!(project, title, status), do: task!(project, title, [], %{"status" => status})

  defp after!(row, befores) do
    for before <- List.wrap(befores),
        do: {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)

    row
  end

  defp waits_on(row) do
    Repo.all(
      from(d in Dependency, where: d.assignment_uuid == ^row.uuid, select: d.depends_on_uuid)
    )
    |> Enum.sort()
  end

  defp uuids(rows), do: rows |> Enum.map(& &1.uuid) |> Enum.sort()
  defp status(row), do: Projects.get_assignment(row.uuid).status
  defp delete!(row), do: {:ok, _} = Projects.delete_assignment(Projects.get_assignment(row.uuid))

  defp under!(row, parent) do
    from(a in Assignment, where: a.uuid == ^row.uuid)
    |> Repo.update_all(set: [parent_uuid: parent.uuid])

    row
  end

  test "what waited on the deleted task waits on what it waited on", %{project: p} do
    a = step!(p, "a", "todo")
    x = step!(p, "x", "todo")
    b = p |> step!("b") |> after!([a, x])
    # `c` waits on one of them already: no second edge.
    c = p |> step!("c") |> after!([b, a])

    delete!(b)

    assert waits_on(c) == uuids([a, x])
    assert status(c) == "waiting"
  end

  @tag strict: false
  test "with the strict order off nothing is re-wired or released", %{project: p} do
    a = step!(p, "a", "done")
    b = p |> step!("b", "todo") |> after!(a)
    c = p |> step!("c") |> after!(b)

    delete!(b)

    assert waits_on(c) == []
    assert status(c) == "waiting"
  end

  test "the chain is followed through every row the delete takes", %{project: p} do
    a = step!(p, "a", "todo")
    parent = step!(p, "parent")
    s1 = p |> step!("s1") |> under!(parent) |> after!(a)
    s2 = p |> step!("s2") |> under!(parent) |> after!(s1)
    c = p |> step!("c") |> after!(s2)

    delete!(parent)

    assert waits_on(c) == uuids([a])
  end

  test "a dependent whose turn has come goes on", %{project: p} do
    a = step!(p, "a", "done")
    b = p |> step!("b", "todo") |> after!(a)
    c = p |> step!("c") |> after!(b)
    sub = p |> step!("sub") |> under!(c)

    delete!(b)

    assert status(c) == "todo"
    assert status(sub) == "todo"
  end

  @tag passing: false
  test "without turn passing it waits to be released, as after a Done", %{project: p} do
    a = step!(p, "a", "done")
    b = p |> step!("b", "todo") |> after!(a)
    c = p |> step!("c") |> after!(b)

    delete!(b)

    assert waits_on(c) == uuids([a])
    assert status(c) == "waiting"
  end

  test "a sub-project's row keeps the chain too", %{project: p} do
    a = step!(p, "a", "todo")
    {_block, link} = subproject!(p, "Block")
    after!(link, a)
    tail = p |> step!("tail") |> after!(link)

    delete!(link)

    assert waits_on(tail) == uuids([a])
    assert status(tail) == "waiting"
  end

  test "a block whose turn has come is entered", %{project: p} do
    x = step!(p, "x", "todo")
    {block, link} = subproject!(p, "Block")
    inner = step!(block, "inner")

    from(r in Assignment, where: r.uuid == ^link.uuid)
    |> Repo.update_all(set: [status: "todo"])

    after!(link, x)

    delete!(x)

    assert status(inner) == "todo"
  end

  test "a sub-project under the deleted task goes with it, the chain stays", %{project: p} do
    a = step!(p, "a", "done")
    parent = p |> step!("parent", "todo") |> after!(a)
    {_block, link} = subproject!(p, "Block")
    under!(link, parent)
    c = p |> step!("c") |> after!(parent)

    delete!(parent)

    assert Projects.get_assignment(link.uuid) == nil
    assert waits_on(c) == uuids([a])
    assert status(c) == "todo"
  end

  test "a template is re-wired and nothing is released" do
    template = fixture_template()

    {:ok, template} =
      Features.set_flags(template, %{"strict_order" => true, "turn_passing" => true})

    a = step!(template, "a", "todo")
    b = template |> step!("b") |> after!(a)
    c = template |> step!("c") |> after!(b)

    delete!(b)

    assert waits_on(c) == uuids([a])
    assert status(c) == "waiting"
  end

  # What the strict order says `row` waits on.
  defp blockers(row) do
    row = Projects.get_assignment(row.uuid)

    row.project_uuid
    |> PhoenixKitProjects.Gate.transition_refusals(row, "done")
    |> Enum.filter(&(&1.kind == :order))
    |> uuids()
  end

  # The typed list's own removal of one line: a row with a dependency is held.
  defp hold!(project, gone) do
    lines =
      for a <- Projects.list_assignments(project.uuid), a.uuid != gone.uuid do
        %{"id" => a.uuid, "text" => Assignment.label(a), "done" => a.status == "done"}
      end

    {:ok, _} = PhoenixKitProjects.Outline.sync(project.uuid, lines, [gone.uuid])
    assert Repo.get(Assignment, gone.uuid).review_status == "removed"
  end

  defp chain!(project) do
    a = step!(project, "a", "todo")
    b = project |> step!("b") |> after!(a)
    c = project |> step!("c") |> after!(b)
    {a, b, c}
  end

  describe "a row held out of the list" do
    test "does not break the chain, and rewrites nothing", %{project: p} do
      {a, b, c} = chain!(p)

      hold!(p, b)

      assert waits_on(c) == [b.uuid]
      assert blockers(c) == [a.uuid]
      assert status(c) == "waiting"

      {:ok, _} = Projects.complete_assignment(Projects.get_assignment(a.uuid), nil)

      assert blockers(c) == []
      assert status(c) == "todo"
    end

    test "lets what waited on it go on when its turn has come", %{project: p} do
      a = step!(p, "a", "done")
      b = p |> step!("b", "todo") |> after!(a)
      c = p |> step!("c") |> after!(b)

      hold!(p, b)

      assert status(c) == "todo"
    end

    @tag strict: false
    test "is not read through where the strict order is off", %{project: p} do
      {_a, b, c} = chain!(p)

      hold!(p, b)

      assert PhoenixKitProjects.Order.load(p.uuid).projects[p.uuid].deps[c.uuid] == [b.uuid]
      assert PhoenixKitProjects.Handoffs.due?(Projects.get_assignment(c.uuid))
      assert status(c) == "waiting"
    end

    test "blocks the same before and after it is deleted for good", %{project: p} do
      {a, b, c} = chain!(p)
      hold!(p, b)
      before = blockers(c)

      delete!(b)

      assert before == [a.uuid]
      assert blockers(c) == before
    end

    test "held after it was done, it holds nothing up, before and after", %{project: p} do
      a = step!(p, "a", "done")
      b = p |> step!("b", "done") |> after!(a)
      c = p |> step!("c", "todo") |> after!(b)
      hold!(p, b)
      {:ok, _} = Projects.reopen_assignment(Projects.get_assignment(a.uuid))

      assert blockers(c) == []
      delete!(b)
      assert blockers(c) == []
    end
  end

  test "a deleted task that was done gives its dependents nothing", %{project: p} do
    a = step!(p, "a", "done")
    b = p |> step!("b", "done") |> after!(a)
    c = p |> step!("c", "todo") |> after!(b)

    {:ok, _} =
      Projects.update_assignment_status(Projects.get_assignment(c.uuid), %{status: "in_progress"})

    {:ok, _} = Projects.reopen_assignment(Projects.get_assignment(a.uuid))

    delete!(b)

    assert waits_on(c) == []
    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(c.uuid), nil)
    assert status(c) == "done"
  end
end
