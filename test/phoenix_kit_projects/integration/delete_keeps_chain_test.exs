defmodule PhoenixKitProjects.Integration.DeleteKeepsChainTest do
  @moduledoc """
  Deleting a task where the strict order acts keeps the chain: what waited on
  it waits on what it waited on; so does a block taken out of the plan. Where
  the strict order is off nothing is re-wired. Whose turn has come goes on
  either way, where the turn passes.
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

    %{project: under_way!(project)}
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
  test "with the strict order off nothing is re-wired, and the turn passes", %{project: p} do
    a = step!(p, "a", "todo")
    b = p |> step!("b", "todo") |> after!(a)
    c = p |> step!("c") |> after!(b)

    delete!(b)

    assert waits_on(c) == []
    assert status(c) == "todo"
  end

  @tag strict: false
  @tag passing: false
  test "with both off a delete changes nothing around it", %{project: p} do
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

  # The order also counts what the tasks above wait on, and what is under a
  # task is closed before it: a delete keeps those waits too.
  describe "a chain that runs through a parent" do
    @describetag passing: false

    test "a deleted part passes on what its parent waits on", %{project: p} do
      q = step!(p, "q", "todo")
      parent = p |> step!("parent") |> after!(q)
      part = p |> step!("part") |> under!(parent)
      x = p |> step!("x", "todo") |> after!(part)
      assert blockers(x) == [part.uuid]

      delete!(part)

      assert waits_on(x) == [q.uuid]
      assert blockers(x) == [q.uuid]
    end

    test "a held part does, and rewrites nothing", %{project: p} do
      q = step!(p, "q", "todo")
      parent = p |> step!("parent") |> after!(q)
      part = p |> step!("part") |> under!(parent)
      x = p |> step!("x", "todo") |> after!(part)

      Repo.update_all(from(a in Assignment, where: a.uuid == ^part.uuid),
        set: [review_status: "removed"]
      )

      assert waits_on(x) == [part.uuid]
      assert blockers(x) == [q.uuid]
    end

    test "a parent deleted with its part passes on what the part waited on", %{project: p} do
      r = step!(p, "r", "todo")
      parent = step!(p, "parent")
      p |> step!("part") |> under!(parent) |> after!(r)
      x = p |> step!("x", "todo") |> after!(parent)

      delete!(parent)

      assert waits_on(x) == [r.uuid]
    end

    test "never onto the row itself, or in a circle", %{project: p} do
      parent = step!(p, "parent")
      part = step!(p, "part")
      x = p |> step!("x", "todo") |> after!(part)
      after!(parent, x)
      # Nested in the typed list after the edges were made, which is not refused.
      for row <- [part, x], do: under!(row, parent)

      delete!(part)

      assert waits_on(x) == []
      assert blockers(x) == []
    end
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
      # So nothing stands before it any more.
      assert status(c) == "todo"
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

  # How many times the person was told the row can be started.
  defp told(user) do
    Repo.aggregate(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == "projects.assignment_ready" and e.target_uuid == ^user.uuid
      ),
      :count
    )
  end

  # A block made a project of its own, moved to the top, moved under another.
  defp take_out!(:detach, _block, link),
    do: {:ok, _} = Projects.detach_subproject(Projects.get_assignment(link.uuid))

  defp take_out!(:top, block, _link), do: {:ok, _} = Projects.move_project(block.uuid, :top)

  defp take_out!(:elsewhere, block, _link) do
    other = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.move_project(block.uuid, other.uuid)
  end

  for way <- [:detach, :top, :elsewhere] do
    describe "a block taken out of the plan (#{way})" do
      setup %{project: p} do
        user!("first")
        worker = user!("worker")
        a = step!(p, "a", "todo")
        {block, link} = subproject!(p, "Block")
        after!(link, a)

        c =
          p
          |> task!("c", [{"person", person!(worker).uuid}], %{"status" => "waiting"})
          |> after!(link)

        %{a: a, block: block, link: link, c: c, worker: worker}
      end

      test "what waited on it waits on what it waited on: nobody is released or told", ctx do
        take_out!(unquote(way), ctx.block, ctx.link)

        assert waits_on(ctx.c) == [ctx.a.uuid]
        assert status(ctx.c) == "waiting"
        assert told(ctx.worker) == 0

        {:ok, _} = Projects.complete_assignment(Projects.get_assignment(ctx.a.uuid), nil)
        assert status(ctx.c) == "todo"
        assert told(ctx.worker) == 1
      end

      @tag strict: false
      test "with the strict order off nothing is re-wired, and the turn passes", ctx do
        take_out!(unquote(way), ctx.block, ctx.link)

        assert waits_on(ctx.c) == []
        assert status(ctx.c) == "todo"
      end
    end
  end

  describe "a row that waits through a held one" do
    test "goes on when the last open step before it is taken out", %{project: p} do
      user!("first")
      worker = user!("worker")
      person = person!(worker)
      a = step!(p, "a", "done")
      x = p |> step!("x", "todo") |> after!(a)
      y = p |> step!("y") |> after!(x)

      c =
        p
        |> task!("c", [{"person", person.uuid}], %{"status" => "waiting"})
        |> after!(y)

      hold!(p, y)
      assert status(c) == "waiting"
      hold!(p, x)

      assert status(c) == "todo"
      assert told(worker) == 1
    end

    test "goes on when the step before the held one is deleted", %{project: p} do
      a = step!(p, "a", "done")
      x = p |> step!("x", "todo") |> after!(a)
      h = p |> step!("h") |> after!(x)
      c = p |> step!("c") |> after!(h)
      hold!(p, h)
      assert status(c) == "waiting"

      delete!(x)

      assert status(c) == "todo"
    end
  end

  describe "a template with a step taken out" do
    defp strict_template do
      {:ok, template} = Features.set_flags(fixture_template(), %{"strict_order" => true})
      template
    end

    # a -> b -> c in `template`, b held.
    defp held_chain!(template) do
      {_a, b, _c} = chain!(template)
      hold!(template, b)
    end

    # What "c" of the copy waits on, by title.
    defp waits_of_c(project_uuid) do
      rows = Projects.list_assignments(project_uuid)
      titles = Map.new(rows, &{&1.uuid, Assignment.label(&1)})
      c = Enum.find(rows, &(Assignment.label(&1) == "c"))
      Enum.map(waits_on(c), &titles[&1])
    end

    defp block_of(project_uuid) do
      project_uuid
      |> Projects.list_assignments()
      |> Enum.find_value(& &1.child_project_uuid)
    end

    test "keeps the chain in a project made from it, in its blocks too" do
      template = strict_template()
      held_chain!(template)
      {block, _link} = subproject!(template, "Block")
      held_chain!(block)

      {:ok, project} =
        Projects.create_project_from_template(template.uuid, %{"name" => "From it"})

      assert waits_of_c(project.uuid) == ["a"]
      assert waits_of_c(block_of(project.uuid)) == ["a"]
    end

    test "keeps the chain when inserted as a block" do
      template = strict_template()
      held_chain!(template)
      {block, _link} = subproject!(template, "Block")
      held_chain!(block)
      target = fixture_project()

      {:ok, %{child_project: copy}} =
        Projects.insert_template_copy(target.uuid, template.uuid)

      assert waits_of_c(copy.uuid) == ["a"]
      assert waits_of_c(block_of(copy.uuid)) == ["a"]
    end

    # A template with no order of its own, and a block in it like it.
    defp plain_template_with_block do
      template = fixture_template()
      held_chain!(template)
      {block, _link} = subproject!(template, "Block")
      held_chain!(block)
      template
    end

    test "keeps the chain when the order is the target's", %{project: strict} do
      {:ok, %{child_project: copy}} =
        Projects.insert_template_copy(strict.uuid, plain_template_with_block().uuid)

      assert waits_of_c(copy.uuid) == ["a"]
      assert waits_of_c(block_of(copy.uuid)) == ["a"]
    end

    test "keeps the chain when the order is above the target", %{project: strict} do
      {inner, _link} = subproject!(strict, "Inner")

      {:ok, %{child_project: copy}} =
        Projects.insert_template_copy(inner.uuid, plain_template_with_block().uuid)

      assert waits_of_c(block_of(copy.uuid)) == ["a"]
    end

    test "keeps the chain when the order is chosen for the new project" do
      {:ok, project} =
        Projects.create_project_from_template(plain_template_with_block().uuid, %{
          "name" => "From it",
          "settings" => %{"features" => %{"strict_order" => true}}
        })

      assert waits_of_c(project.uuid) == ["a"]
      assert waits_of_c(block_of(project.uuid)) == ["a"]
    end

    test "is copied as before where the strict order is off" do
      template = fixture_template()
      held_chain!(template)

      {:ok, project} =
        Projects.create_project_from_template(template.uuid, %{"name" => "From it"})

      assert waits_of_c(project.uuid) == []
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
