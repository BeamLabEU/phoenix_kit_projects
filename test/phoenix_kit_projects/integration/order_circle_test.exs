defmodule PhoenixKitProjects.Integration.OrderCircleTest do
  @moduledoc """
  Where the strict order acts a task also waits on what the tasks above it wait
  on, so a dependency or a move can close a circle no written dependency
  shows: nothing in it could ever be started or closed. Such a one is refused,
  and nothing else is.
  """

  use PhoenixKitProjects.DataCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Outline, Projects}

  setup context do
    project = fixture_project(%{"start_mode" => "immediate"})
    if Map.get(context, :strict, true), do: strict!(project)
    %{project: Projects.get_project!(project.uuid)}
  end

  defp strict!(project) do
    {:ok, project} = Features.set_flags(project, %{"strict_order" => true})
    project
  end

  defp wait(row, on), do: Projects.add_dependency(row.uuid, on.uuid)
  defp wait!(row, on), do: {:ok, _} = wait(row, on)
  defp fresh(row), do: Projects.get_assignment(row.uuid)
  defp put(row, parent), do: Outline.move(fresh(row), parent && parent.uuid, :last)

  defp refused(result) do
    assert {:error, %Ecto.Changeset{} = cs} = result
    assert %{depends_on_uuid: [message]} = errors_on(cs)
    assert message =~ "cycle"
  end

  # T waits on S, a part of P.
  defp three!(project) do
    p = task!(project, "P")
    s = subtask!(p, "S")
    t = task!(project, "T")
    wait!(t, s)
    {p, s, t}
  end

  # The library says N waits on P, and S (a part of P here) on N. Adding N
  # draws both edges by itself; S on N would close a circle through P.
  describe "the library's default dependencies" do
    defp library_row!(project, title, parent \\ nil) do
      task = fixture_task(%{"title" => title})

      {:ok, a} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => task.uuid})

      if parent, do: {:ok, _} = put(a, parent)
      {task, fresh(a)}
    end

    defp added_second!(project) do
      {p_task, p} = library_row!(project, "P")
      {s_task, s} = library_row!(project, "S", p)
      n_task = fixture_task(%{"title" => "N"})
      {:ok, _} = Projects.add_task_dependency(n_task.uuid, p_task.uuid)
      {:ok, _} = Projects.add_task_dependency(s_task.uuid, n_task.uuid)

      {:ok, n} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => n_task.uuid})

      {p, s, n, Projects.apply_template_dependencies(n)}
    end

    test "leave out the one that closes a circle through a parent, and keep the other", ctx do
      {p, s, n, result} = added_second!(ctx.project)

      assert {:ok, [dep]} = result
      assert {dep.assignment_uuid, dep.depends_on_uuid} == {n.uuid, p.uuid}
      assert Projects.list_dependencies(s.uuid) == []
    end

    @tag strict: false
    test "come both where the strict order is off", ctx do
      {_p, s, n, result} = added_second!(ctx.project)

      assert {:ok, [_, _]} = result
      assert [%{depends_on_uuid: on}] = Projects.list_dependencies(s.uuid)
      assert on == n.uuid
    end
  end

  describe "a dependency" do
    test "of a task on what waits for a part of it is refused", ctx do
      {p, _s, t} = three!(ctx.project)

      refused(wait(p, t))
      assert Projects.list_dependencies(p.uuid) == []
    end

    test "is refused through any number of levels and steps", ctx do
      top = task!(ctx.project, "Top")
      middle = subtask!(top, "Middle")
      leaf = subtask!(middle, "Leaf")
      t1 = task!(ctx.project, "T1")
      t2 = task!(ctx.project, "T2")
      wait!(t1, leaf)
      wait!(t2, t1)

      refused(wait(top, t2))
    end

    test "of a part on what waits for the whole is refused", ctx do
      p = task!(ctx.project, "P")
      s = subtask!(p, "S")
      t = task!(ctx.project, "T")
      wait!(t, p)

      refused(wait(s, t))
    end

    test "of a part on the whole is refused", ctx do
      p = task!(ctx.project, "P")
      refused(p |> subtask!("S") |> wait(p))
    end

    test "is refused where the order is switched on above the project", ctx do
      {block, _link} = subproject!(ctx.project, "Block")
      {p, _s, t} = three!(block)

      refused(wait(p, t))
    end

    @tag strict: false
    test "is taken as before where the strict order is off", ctx do
      {p, _s, t} = three!(ctx.project)
      wait!(p, t)
    end

    test "that closes no circle is taken", ctx do
      p = task!(ctx.project, "P")
      [s1, s2, s3] = for title <- ~w(S1 S2 S3), do: subtask!(p, title)

      [before, between, later] =
        for title <- ~w(Before Between Later), do: task!(ctx.project, title)

      # One part after another, the whole after a step, a step after the whole.
      wait!(s2, s1)
      wait!(p, before)
      wait!(later, p)
      # Out of the parent and back into it.
      wait!(between, s2)
      wait!(s3, between)

      for row <- [before, s1, s2, between, s3, p, later] do
        {:ok, _} = Projects.complete_assignment(fresh(row), nil)
        assert fresh(row).status == "done"
      end
    end
  end

  describe "a move" do
    # P waits on T, T on S, S not yet a part of P.
    defp line!(project) do
      [p, t, s] = for title <- ~w(P T S), do: task!(project, title)
      wait!(p, t)
      wait!(t, s)
      {p, t, s}
    end

    test "under a task that waits for the moved one is refused", ctx do
      {p, _t, s} = line!(ctx.project)

      assert {:error, :dependency_cycle} = put(s, p)
      assert fresh(s).parent_uuid == nil
    end

    test "of the branch it sits in is refused too", ctx do
      {p, _t, s} = line!(ctx.project)
      branch = task!(ctx.project, "Branch")
      {:ok, _} = put(s, branch)

      assert {:error, :dependency_cycle} = put(branch, p)
    end

    @tag strict: false
    test "is made as before where the strict order is off", ctx do
      {p, _t, s} = line!(ctx.project)
      assert {:ok, _} = put(s, p)
    end

    test "of a task that waits for its new parent is refused", ctx do
      {p, _t, s} = line!(ctx.project)
      assert {:error, :dependency_cycle} = put(p, s)
    end

    test "that closes no circle is made", ctx do
      {p, t, s} = line!(ctx.project)
      other = task!(ctx.project, "Other")

      assert {:ok, _} = put(other, p)
      assert {:ok, _} = put(other, s)
      assert {:ok, _} = put(other, nil)
      # Its own part first: the whole waits, the part can go.
      assert {:ok, _} = put(s, t)
      assert {:ok, _} = Projects.update_assignment_status(fresh(s), %{status: "in_progress"})
    end

    test "that leaves a task under one its own whole waits on is refused", ctx do
      {_p, t, s} = line!(ctx.project)
      part = subtask!(s, "Part")

      # T would hold Part until S is done, and S closes with Part.
      assert {:error, :dependency_cycle} = put(s, t)
      assert fresh(part).parent_uuid == s.uuid
    end
  end

  describe "a circle made while the strict order was off" do
    @describetag strict: false

    setup ctx do
      {p, s, t} = three!(ctx.project)
      wait!(p, t)
      strict!(ctx.project)
      %{p: p, s: s, t: t}
    end

    test "holds all three, and moving the part out frees them", ctx do
      for row <- [ctx.p, ctx.s, ctx.t],
          do: assert({:error, {:refused, _}} = Projects.complete_assignment(fresh(row), nil))

      assert {:ok, _} = put(ctx.s, nil)
      assert {:ok, _} = Projects.complete_assignment(fresh(ctx.s), nil)
      assert {:ok, _} = Projects.complete_assignment(fresh(ctx.t), nil)
      assert {:ok, _} = Projects.complete_assignment(fresh(ctx.p), nil)
    end

    test "does not stop the work around it", ctx do
      other = task!(ctx.project, "Other")

      # A new part of the held task, a step after it, an order of its own.
      assert {:ok, _} = put(other, ctx.p)
      assert {:ok, _} = ctx.project |> task!("Later") |> wait(ctx.p)
      assert {:ok, _} = Outline.move(fresh(ctx.t), nil, nil)

      # A second circle is a circle.
      refused(other |> subtask!("Part") |> wait(other))
    end
  end

  test "a template with such a circle is still copied, the circle with it" do
    template = fixture_template()
    {p, _s, t} = three!(template)
    wait!(p, t)
    strict!(template)

    assert {:ok, copy} = Projects.create_project_from_template(template.uuid, %{"name" => "Copy"})
    assert length(Projects.list_all_dependencies(copy.uuid)) == 2
  end
end
