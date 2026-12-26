defmodule PhoenixKitProjects.Integration.ChecksCopyTest do
  @moduledoc """
  Where a task's conditions (V32) come from: the library's defaults, the
  list a form sends, a template cloned into a project (the nested blocks
  too), a repeating task coming back, and where they stop (a sub-project's
  row, a task made a library one). A copy is never ticked.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{Checks, Features, Outline, Projects, TaskConversion}
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck, Task}

  setup do
    project = fixture_project()
    {:ok, _} = Projects.start_project(project)
    # Every copy of a row is made with adding switched off; what a project
    # takes from the library asks for the switch (`adds_conditions/1`).
    refute Features.on?(project, "conditions")
    %{project: project}
  end

  defp adds_conditions(%{project: project}) do
    {:ok, _} = Features.set_flags(project, %{"conditions" => true})
    :ok
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp titles(uuid), do: uuid |> Checks.list() |> Enum.map(&{&1.phase, &1.title})

  defp library_task(checks) do
    {:ok, task} =
      Projects.create_task(%{
        "title" => "Library #{System.unique_integer([:positive])}",
        "checks" => checks
      })

    task
  end

  defp row!(project, checks, attrs \\ %{}) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "Task #{System.unique_integer([:positive])}", "ad_hoc" => true},
        Map.merge(%{"status" => "todo"}, attrs),
        checks: checks
      )

    a
  end

  defp as_items(uuid),
    do:
      for(x <- Checks.list(uuid), do: %{"uuid" => x.uuid, "phase" => x.phase, "title" => x.title})

  defp tick_all!(uuid) do
    for check <- Checks.list(uuid),
        do: {:ok, _} = Checks.tick(check.uuid, assignment_uuid: uuid)
  end

  describe "the library task's defaults" do
    test "Task.checks keeps them as phase and text, trimmed, and refuses the rest" do
      task =
        library_task([
          %{phase: :finish, title: " Paid "},
          %{"phase" => "start", "title" => "Keys"}
        ])

      assert task.checks == [
               %{"phase" => "finish", "title" => "Paid"},
               %{"phase" => "start", "title" => "Keys"}
             ]

      assert Projects.get_task(task.uuid).checks == task.checks

      assert {:error, cs} = Projects.create_task(%{"title" => "X", "checks" => [c("start", "")]})
      assert %{checks: [_]} = errors_on(cs)

      assert {:error, cs} =
               Projects.create_task(%{
                 "title" => "X",
                 "checks" => for(n <- 1..21, do: c("start", "C#{n}"))
               })

      assert %{checks: ["at most 20 conditions are allowed"]} = errors_on(cs)
      assert library_task([]).checks == []
    end

    test "putting a task in the library does not carry the row's conditions", %{project: p} do
      a = row!(p, [c("start", "Measured")])
      task = Repo.get!(Task, a.task_uuid)
      assert task.checks == []

      {:ok, promoted} = Projects.update_task(task, %{"ad_hoc" => false})
      assert promoted.checks == []
      assert titles(a.uuid) == [{"start", "Measured"}]
    end
  end

  describe "create_assignment/2" do
    test "the row and its conditions in one go, none ticked", %{project: p} do
      task = fixture_task()

      assert {:ok, a} =
               Projects.create_assignment(
                 %{"project_uuid" => p.uuid, "task_uuid" => task.uuid},
                 checks: [c("finish", "Paid"), c("start", "Measured")]
               )

      assert titles(a.uuid) == [{"start", "Measured"}, {"finish", "Paid"}]
      assert Enum.all?(Checks.list(a.uuid), &is_nil(&1.checked_at))
    end

    test "no list, no conditions — the library's defaults are not taken here", %{project: p} do
      task = library_task([c("start", "Default")])
      {:ok, a} = Projects.create_assignment(%{"project_uuid" => p.uuid, "task_uuid" => task.uuid})
      assert Checks.list(a.uuid) == []
    end

    test "a list that is not valid is a changeset error and no row", %{project: p} do
      task = fixture_task()
      before = length(Projects.list_assignments(p.uuid))
      checks_before = Repo.aggregate(AssignmentCheck, :count)

      assert {:error, %Ecto.Changeset{} = cs} =
               Projects.create_assignment(
                 %{"project_uuid" => p.uuid, "task_uuid" => task.uuid},
                 checks: [c("sometime", "x")]
               )

      assert %{checks: [_]} = errors_on(cs)

      assert {:error, %Ecto.Changeset{}} =
               Projects.create_assignment(
                 %{"project_uuid" => p.uuid, "task_uuid" => task.uuid},
                 checks: for(n <- 1..21, do: c("start", "C#{n}"))
               )

      assert length(Projects.list_assignments(p.uuid)) == before
      assert Repo.aggregate(AssignmentCheck, :count) == checks_before
    end

    test "inside a caller's transaction a refusal rolls it all back", %{project: p} do
      task = fixture_task()

      result =
        Repo.transaction(fn ->
          {:ok, _} =
            Projects.create_assignment(%{"project_uuid" => p.uuid, "task_uuid" => task.uuid})

          case Projects.create_assignment(
                 %{"project_uuid" => p.uuid, "task_uuid" => task.uuid},
                 checks: [c("nope", "x")]
               ) do
            {:error, cs} -> Repo.rollback(cs)
            ok -> ok
          end
        end)

      assert {:error, %Ecto.Changeset{}} = result
      assert Projects.list_assignments(p.uuid) == []
    end
  end

  describe "a library task in a project that adds no conditions" do
    test "leaves them in the library: one task, the root of several, the ones pulled in", %{
      project: p
    } do
      pre = library_task([c("start", "Pre")])
      root = library_task([c("start", "Root default")])
      {:ok, _} = Projects.add_task_dependency(root.uuid, pre.uuid)

      {:ok, one} =
        Projects.create_assignment_from_template(root.uuid, %{"project_uuid" => p.uuid})

      assert titles(one.uuid) == []

      assert {:ok, %{root: r, extras: [extra]}} =
               Projects.create_assignments_with_closure(root.uuid, p.uuid, %{"status" => "todo"})

      assert titles(r.uuid) == []
      assert titles(extra.uuid) == []

      # Nothing holds it, then.
      assert {:ok, %{status: "done"}} =
               Projects.update_assignment_status(one, %{status: "done"})
    end

    test "a switch on above it acts here too", %{project: p} do
      {:ok, _} = Features.set_flags(p, %{"conditions" => true})
      {:ok, %{child_project: child}} = Projects.create_subproject(p.uuid, %{"name" => "Child"})
      task = library_task([c("start", "Measured")])

      {:ok, a} =
        Projects.create_assignment_from_template(task.uuid, %{"project_uuid" => child.uuid})

      assert titles(a.uuid) == [{"start", "Measured"}]
    end
  end

  test "a row that links a sub-project is not made with conditions", %{project: p} do
    child = fixture_project()
    attrs = %{"project_uuid" => p.uuid, "child_project_uuid" => child.uuid}

    assert {:error, %Ecto.Changeset{} = cs} =
             Projects.create_assignment(attrs, checks: [c("start", "Measured")])

    assert %{checks: ["A sub-project has no conditions of its own."]} = errors_on(cs)
    assert Projects.list_assignments(p.uuid) == []

    assert {:ok, _} = Projects.create_assignment(attrs, checks: [])
  end

  describe "create_assignment_from_template/3" do
    setup :adds_conditions

    test "takes the library task's conditions", %{project: p} do
      task = library_task([c("start", "Measured"), c("finish", "Paid")])

      {:ok, a} =
        Projects.create_assignment_from_template(task.uuid, %{
          "project_uuid" => p.uuid,
          "status" => "waiting"
        })

      assert titles(a.uuid) == [{"start", "Measured"}, {"finish", "Paid"}]
      assert Enum.all?(Checks.list(a.uuid), &is_nil(&1.checked_at))
    end

    test "the caller's own list wins, and an empty one means none", %{project: p} do
      task = library_task([c("start", "Default")])

      {:ok, own} =
        Projects.create_assignment_from_template(task.uuid, %{"project_uuid" => p.uuid},
          checks: [c("finish", "Own")]
        )

      {:ok, none} =
        Projects.create_assignment_from_template(task.uuid, %{"project_uuid" => p.uuid},
          checks: []
        )

      assert titles(own.uuid) == [{"finish", "Own"}]
      assert titles(none.uuid) == []
    end
  end

  describe "create_assignments_with_closure/4" do
    setup :adds_conditions

    setup do
      pre = library_task([c("start", "Pre")])
      root = library_task([c("start", "Root default")])
      {:ok, _} = Projects.add_task_dependency(root.uuid, pre.uuid)
      %{pre: pre, root: root}
    end

    test "the root takes the library defaults, the pulled-in rows their own", %{
      project: p,
      pre: pre,
      root: root
    } do
      assert {:ok, %{root: r, extras: [extra]}} =
               Projects.create_assignments_with_closure(root.uuid, p.uuid, %{"status" => "todo"})

      assert extra.task_uuid == pre.uuid
      assert titles(r.uuid) == [{"start", "Root default"}]
      assert titles(extra.uuid) == [{"start", "Pre"}]
    end

    test "the caller's list is the root's, the extras keep theirs", %{
      project: p,
      root: root
    } do
      assert {:ok, %{root: r, extras: [extra]}} =
               Projects.create_assignments_with_closure(
                 root.uuid,
                 p.uuid,
                 %{"status" => "todo"},
                 checks: [c("finish", "From the form")]
               )

      assert titles(r.uuid) == [{"finish", "From the form"}]
      assert titles(extra.uuid) == [{"start", "Pre"}]
    end

    test "an empty list from the form means none for the root", %{project: p, root: root} do
      assert {:ok, %{root: r}} =
               Projects.create_assignments_with_closure(root.uuid, p.uuid, %{}, checks: [])

      assert Checks.list(r.uuid) == []
    end
  end

  describe "create_task_with_assignment/4" do
    test "a library task keeps the list as its defaults; the row has it unticked", %{project: p} do
      assert {:ok, %{task: task, assignment: a}} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "Library one"},
                 %{"status" => "waiting"},
                 checks: [c("start", "Measured")]
               )

      assert task.checks == [c("start", "Measured")]
      assert titles(a.uuid) == [{"start", "Measured"}]
    end

    test "a one-off task keeps no defaults", %{project: p} do
      assert {:ok, %{task: task, assignment: a}} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "One-off", "ad_hoc" => true},
                 %{},
                 checks: [c("finish", "Paid")]
               )

      assert task.checks == []
      assert titles(a.uuid) == [{"finish", "Paid"}]
    end

    test "a list that is not valid: an :assignment error, no task, no row", %{project: p} do
      tasks = Repo.aggregate(Task, :count)

      assert {:error, :assignment, %Ecto.Changeset{} = cs} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "Never", "ad_hoc" => true},
                 %{},
                 checks: [c("later", "x")]
               )

      assert %{checks: [_]} = errors_on(cs)
      assert Repo.aggregate(Task, :count) == tasks
      assert Projects.list_assignments(p.uuid) == []
    end

    test "without checks: nothing changes", %{project: p} do
      {:ok, %{assignment: a}} = Projects.quick_add_assignment(p.uuid, "Plain")
      assert Checks.list(a.uuid) == []
    end
  end

  describe "a template cloned into a project" do
    test "every row, the nested block's too, with the ticks of the source left behind" do
      template = fixture_template()
      row!(template, [c("start", "Measured"), c("finish", "Paid")], %{"status" => "waiting"})

      {:ok, %{child_project: block, assignment: _link}} =
        Projects.create_subproject(template.uuid, %{"name" => "Block"})

      inner = row!(block, [c("start", "Inner")], %{"status" => "waiting"})

      # A tick cannot be made in a template; put one there as old data to be sure a copy forgets it.
      Repo.update_all(AssignmentCheck, set: [checked_at: ~U[2026-12-01 10:00:00Z]])

      {:ok, project} =
        Projects.create_project_from_template(template.uuid, %{"name" => "Built from it"})

      rows = Projects.list_assignments(project.uuid)
      copy = Enum.find(rows, &is_nil(&1.child_project_uuid))
      assert titles(copy.uuid) == [{"start", "Measured"}, {"finish", "Paid"}]
      assert Enum.all?(Checks.list(copy.uuid), &is_nil(&1.checked_at))

      [link] = Enum.filter(rows, & &1.child_project_uuid)
      [block_row] = Projects.list_assignments(link.child_project_uuid)
      assert titles(block_row.uuid) == [{"start", "Inner"}]
      assert Enum.all?(Checks.list(block_row.uuid), &is_nil(&1.checked_at))
      assert block_row.uuid != inner.uuid
      assert titles(inner.uuid) == [{"start", "Inner"}]
    end
  end

  describe "a block inserted from a template" do
    test "keeps its conditions, the flag off", %{project: p} do
      template = fixture_template()
      row!(template, [c("start", "Measured")])

      {:ok, %{child_project: block}} = Projects.insert_template_copy(p.uuid, template.uuid)

      [copy] = Projects.list_assignments(block.uuid)
      assert titles(copy.uuid) == [{"start", "Measured"}]
    end
  end

  describe "a repeating task" do
    test "comes back with its conditions unticked, its subtasks' too", %{project: p} do
      check =
        row!(p, [c("start", "Call ready"), c("finish", "Logged")], %{
          "deadline" => ~U[2026-11-02 10:00:00Z],
          "repeat_rule" => %{"every" => 1, "unit" => "week"}
        })

      sub = row!(p, [c("finish", "Asked")])
      {:ok, _} = Outline.move(Projects.get_assignment(sub.uuid), check.uuid, :last)

      tick_all!(sub.uuid)
      tick_all!(check.uuid)

      for a <- [sub, check] do
        {:ok, _} =
          Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{
            status: "done",
            progress_pct: 100,
            completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
          })
      end

      [next] = Enum.filter(Projects.list_assignments(p.uuid), &(&1.repeat_rule != nil))
      assert next.uuid != check.uuid
      assert titles(next.uuid) == [{"start", "Call ready"}, {"finish", "Logged"}]
      assert Enum.all?(Checks.list(next.uuid), &is_nil(&1.checked_at))

      [again] = Enum.filter(Projects.list_assignments(p.uuid), &(&1.parent_uuid == next.uuid))
      assert titles(again.uuid) == [{"finish", "Asked"}]
      assert Enum.all?(Checks.list(again.uuid), &is_nil(&1.checked_at))

      # The done one keeps what was ticked.
      assert Enum.all?(Checks.list(check.uuid), &(&1.checked_at != nil))
    end
  end

  describe "a task made a sub-project" do
    test "is refused while it has conditions, and nothing changes", %{project: p} do
      a = row!(p, [c("start", "Measured")])

      assert {:error, :has_checks} = TaskConversion.to_subproject(Projects.get_assignment(a.uuid))
      assert %Assignment{child_project_uuid: nil} = Projects.get_assignment(a.uuid)
      assert titles(a.uuid) == [{"start", "Measured"}]
    end

    test "its subtasks keep theirs when it has none of its own", %{project: p} do
      parent = row!(p, [])
      sub = row!(p, [c("finish", "Paid")])
      {:ok, _} = Outline.move(Projects.get_assignment(sub.uuid), parent.uuid, :last)

      assert {:ok, %{project: child}} =
               TaskConversion.to_subproject(Projects.get_assignment(parent.uuid))

      assert [%{uuid: uuid, project_uuid: project_uuid}] = Projects.list_assignments(child.uuid)
      assert uuid == sub.uuid and project_uuid == child.uuid
      assert titles(sub.uuid) == [{"finish", "Paid"}]
    end
  end

  describe "update_assignment_form/3 with a list of conditions" do
    test "writes the row and the list together and logs the change once, after the commit", %{
      project: p
    } do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)

      assert {:ok, updated} =
               Projects.update_assignment_form(
                 Projects.get_assignment(a.uuid),
                 %{"description" => "Changed"},
                 checks: [
                   %{"uuid" => check.uuid, "phase" => "start", "title" => "Measured"},
                   c("finish", "Paid")
                 ]
               )

      assert updated.description == "Changed"
      assert titles(a.uuid) == [{"start", "Measured"}, {"finish", "Paid"}]
      assert_activity_logged("projects.checks_changed", resource_uuid: a.uuid)
    end

    test "a refused list writes nothing — not the row either, and no log line", %{project: p} do
      a = row!(p, [c("start", "Measured")])

      assert {:error, :limit} =
               Projects.update_assignment_form(
                 Projects.get_assignment(a.uuid),
                 %{"description" => "Changed"},
                 checks: for(n <- 1..21, do: c("start", "C#{n}"))
               )

      assert Projects.get_assignment(a.uuid).description == a.description
      assert titles(a.uuid) == [{"start", "Measured"}]
      refute_activity_logged("projects.checks_changed")
    end

    test "adding a condition and closing the task in one save is refused whole", %{project: p} do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)

      assert {:error, :closed} =
               Projects.update_assignment_form(
                 Projects.get_assignment(a.uuid),
                 %{"status" => "done"},
                 checks: [
                   %{"uuid" => check.uuid, "phase" => "start", "title" => "Measured"},
                   c("start", "A new one")
                 ]
               )

      assert Projects.get_assignment(a.uuid).status == "todo"
      assert titles(a.uuid) == [{"start", "Measured"}]
    end

    test "the list the task already has takes today's path: a done task's description changes", %{
      project: p
    } do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)

      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{
          status: "done",
          progress_pct: 100,
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      assert {:ok, updated} =
               Projects.update_assignment_form(
                 Projects.get_assignment(a.uuid),
                 %{"description" => "Edited after it was done"},
                 checks: [%{"uuid" => check.uuid, "phase" => "start", "title" => "Measured"}]
               )

      assert updated.description == "Edited after it was done"
      refute_activity_logged("projects.checks_changed")
    end

    test "without the option the conditions are left alone", %{project: p} do
      a = row!(p, [c("start", "Measured")])

      assert {:ok, _} =
               Projects.update_assignment_form(Projects.get_assignment(a.uuid), %{
                 "description" => "x"
               })

      assert titles(a.uuid) == [{"start", "Measured"}]
    end
  end

  describe "update_assignment_form/3: what was sent, what the form saw" do
    test "a stale struct with an unchanged status is no transition", %{project: p} do
      a = row!(p, [c("start", "Measured")])
      PhoenixKitProjects.PubSub.subscribe(PhoenixKitProjects.PubSub.topic_project(p.uuid))

      # The struct the page holds says done; the row in the database says todo.
      stale = %{Projects.get_assignment(a.uuid) | status: "done"}

      assert {:ok, _} =
               Projects.update_assignment_form(stale, %{"description" => "Edited"},
                 checks: [c("start", "Measured"), c("finish", "Paid")]
               )

      row = Projects.get_assignment(a.uuid)
      assert row.status == "todo"
      assert row.completed_at == nil
      assert row.progress_pct != 100
      assert row.description == "Edited"
      assert titles(a.uuid) == [{"start", "Measured"}, {"finish", "Paid"}]

      refute_received {:projects, :assignment_status_changed, _}
      assert_received {:projects, :assignment_updated, %{uuid: uuid}}
      assert uuid == a.uuid
      # One event for the save, not one more from the list.
      refute_received {:projects, :assignment_updated, _}
    end

    test "a status the save does change is still a transition", %{project: p} do
      a = row!(p, [c("start", "Measured")])
      PhoenixKitProjects.PubSub.subscribe(PhoenixKitProjects.PubSub.topic_project(p.uuid))
      [check] = Checks.list(a.uuid)
      # Starting a task asks its "before it starts" conditions ticked.
      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)

      assert {:ok, _} =
               Projects.update_assignment_form(
                 Projects.get_assignment(a.uuid),
                 %{"status" => "in_progress"},
                 checks: [
                   %{"uuid" => check.uuid, "phase" => "start", "title" => "Measured"},
                   c("finish", "Paid")
                 ]
               )

      assert Projects.get_assignment(a.uuid).status == "in_progress"
      assert_received {:projects, :assignment_status_changed, %{from: "todo", to: "in_progress"}}
    end

    test "nil leaves the conditions, [] empties them, a non-list is :invalid", %{project: p} do
      a = row!(p, [c("start", "Measured")])
      row = fn -> Projects.get_assignment(a.uuid) end

      assert {:ok, _} =
               Projects.update_assignment_form(row.(), %{"description" => "1"}, checks: nil)

      assert titles(a.uuid) == [{"start", "Measured"}]

      assert {:error, :invalid} =
               Projects.update_assignment_form(row.(), %{"description" => "2"}, checks: "nope")

      assert {:error, :invalid} =
               Projects.update_assignment_form(row.(), %{"description" => "2"}, checks: false)

      assert row.().description == "1"
      assert titles(a.uuid) == [{"start", "Measured"}]

      assert {:ok, _} = Projects.update_assignment_form(row.(), %{}, checks: [])
      assert titles(a.uuid) == []
    end

    test "checks_known: a condition somebody added since the form opened survives the save", %{
      project: p
    } do
      a = row!(p, [c("start", "A"), c("start", "B")])
      [a_check, b_check] = Checks.list(a.uuid)

      {:ok, _} =
        Projects.update_assignment_form(Projects.get_assignment(a.uuid), %{},
          checks: as_items(a.uuid) ++ [c("finish", "Added meanwhile")]
        )

      assert {:ok, _} =
               Projects.update_assignment_form(
                 Projects.get_assignment(a.uuid),
                 %{},
                 checks: [%{"uuid" => a_check.uuid, "phase" => "start", "title" => "A"}],
                 checks_known: [a_check.uuid, b_check.uuid]
               )

      assert titles(a.uuid) == [{"start", "A"}, {"finish", "Added meanwhile"}]
    end
  end

  describe "nil is \"not sent\"" do
    setup :adds_conditions

    test "create_assignment_from_template takes the library's conditions for checks: nil", %{
      project: p
    } do
      task = library_task([c("start", "Default")])

      {:ok, a} =
        Projects.create_assignment_from_template(task.uuid, %{"project_uuid" => p.uuid},
          checks: nil
        )

      assert titles(a.uuid) == [{"start", "Default"}]
    end

    test "the closure's root does too, and a non-list is a changeset error", %{project: p} do
      root = library_task([c("start", "Root default")])

      assert {:ok, %{root: r}} =
               Projects.create_assignments_with_closure(root.uuid, p.uuid, %{}, checks: nil)

      assert titles(r.uuid) == [{"start", "Root default"}]

      assert {:error, %Ecto.Changeset{} = cs} =
               Projects.create_assignment(
                 %{"project_uuid" => p.uuid, "task_uuid" => root.uuid},
                 checks: "nope"
               )

      assert %{checks: [_]} = errors_on(cs)
    end

    test "the closure's root with a non-list is a changeset error, and nothing is left behind",
         %{project: p} do
      root = library_task([c("start", "Root default")])
      before = length(Projects.list_assignments(p.uuid))

      assert {:error, %Ecto.Changeset{} = cs} =
               Projects.create_assignments_with_closure(root.uuid, p.uuid, %{}, checks: "nope")

      assert %{checks: [_]} = errors_on(cs)
      assert length(Projects.list_assignments(p.uuid)) == before
    end

    test "create_task_with_assignment: nil is none, a non-list is refused", %{project: p} do
      assert {:ok, %{assignment: a}} =
               Projects.create_task_with_assignment(p.uuid, %{"title" => "T"}, %{}, checks: nil)

      assert Checks.list(a.uuid) == []

      assert {:error, :assignment, %Ecto.Changeset{}} =
               Projects.create_task_with_assignment(p.uuid, %{"title" => "T2"}, %{}, checks: "x")
    end
  end

  describe "a refused list in create_task_with_assignment" do
    test "the changeset is the form's own: what was typed stays, the error is about conditions",
         %{
           project: p
         } do
      assert {:error, :assignment, cs} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "Never", "ad_hoc" => true},
                 %{"description" => "Typed by a person", "status" => "waiting"},
                 checks: [c("later", "x")]
               )

      assert Ecto.Changeset.get_field(cs, :description) == "Typed by a person"
      assert Ecto.Changeset.get_field(cs, :project_uuid) == p.uuid
      assert Map.keys(errors_on(cs)) == [:checks]
      assert [msg] = errors_on(cs).checks
      assert msg == Checks.error_message(:invalid)
    end
  end

  describe "the conditions of a task copied without ticks (a single statement)" do
    test "positions and phases are kept, ticks and who are not", %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "B"), c("finish", "C")])
      tick_all!(a.uuid)
      other = row!(p, [])

      :ok = Checks.copy_rows(a.uuid, other.uuid)

      assert titles(other.uuid) == [{"start", "A"}, {"start", "B"}, {"finish", "C"}]
      assert Enum.map(Checks.list(other.uuid), & &1.position) == [0, 1, 0]

      assert Enum.all?(
               Checks.list(other.uuid),
               &(is_nil(&1.checked_at) and is_nil(&1.checked_by_uuid))
             )

      assert MapSet.disjoint?(
               MapSet.new(Checks.list(a.uuid), & &1.uuid),
               MapSet.new(Checks.list(other.uuid), & &1.uuid)
             )

      assert Enum.all?(Checks.list(a.uuid), &(&1.checked_at != nil))
    end
  end
end
