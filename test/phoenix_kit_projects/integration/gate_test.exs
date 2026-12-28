defmodule PhoenixKitProjects.Integration.GateTest do
  @moduledoc """
  The rule that stops a task moving forward (`PhoenixKitProjects.Gate`,
  `PhoenixKitProjects.Order`): conditions not ticked, and — where the
  strict order acts — what the row, the tasks above it and its block wait on.

  Every "refused" has an "allowed" twin: a crash in the rule reads as
  "nobody was stopped" in the places that rescue, so a refusal is only worth
  something next to the move that goes through when the cause is gone.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{Checks, Features, Gate, Order, Outline, Projects, QueryCounter}
  alias PhoenixKitProjects.Schemas.Assignment

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp strict(attrs \\ %{}) do
    p = fixture_project(attrs)
    {:ok, p} = Features.set_flags(p, %{"strict_order" => true})
    {:ok, _} = Projects.start_project(p)
    p
  end

  defp plain(attrs \\ %{}) do
    p = fixture_project(attrs)
    {:ok, _} = Projects.start_project(p)
    p
  end

  defp row!(project, title, attrs \\ %{}, opts \\ []) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        Map.merge(%{"status" => "todo"}, attrs),
        opts
      )

    a
  end

  defp fresh(a), do: Projects.get_assignment(a.uuid)
  defp status(a), do: fresh(a).status

  defp start(a), do: Projects.update_assignment_status(fresh(a), %{status: "in_progress"})
  defp finish(a), do: Projects.update_assignment_status(fresh(a), %{status: "done"})

  defp wait_on!(a, b), do: {:ok, _} = Projects.add_dependency(a.uuid, b.uuid)

  defp tick_all!(a) do
    for check <- Checks.list(a.uuid),
        do: {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)
  end

  defp reason_titles(reasons), do: for(%{kind: :check, title: t} <- reasons, do: t)
  defp reason_uuids(reasons), do: for(%{kind: :order, uuid: u} <- reasons, do: u)

  describe "conditions" do
    test "starting needs the 'before it starts' ones; ticked, it goes through" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("start", "Keys"), c("finish", "Paid")])

      assert {:error, {:refused, reasons}} = start(a)
      assert reason_titles(reasons) == ["Keys"]
      assert status(a) == "todo"

      [keys, _paid] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid)
      assert {:ok, %Assignment{status: "in_progress"}} = start(a)
    end

    test "done needs both kinds, a jump from todo included, and says which are left" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("start", "Keys"), c("finish", "Paid")])

      assert {:error, {:refused, reasons}} = finish(a)
      assert Enum.sort(reason_titles(reasons)) == ["Keys", "Paid"]

      [keys, _paid] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid)
      assert {:error, {:refused, reasons}} = finish(a)
      assert reason_titles(reasons) == ["Paid"]
      assert status(a) == "todo"

      tick_all!(a)
      assert {:ok, %Assignment{status: "done"}} = finish(a)
    end

    test "going back, a reopen and a write that moves nothing are not judged" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("start", "Keys")])
      tick_all!(a)
      {:ok, _} = start(a)

      # An unticked condition appears while it runs (a new one, from another editor).
      {:ok, _} =
        Projects.update_assignment_form(fresh(a), %{},
          checks:
            Enum.map(
              Checks.list(a.uuid),
              &%{"uuid" => &1.uuid, "phase" => &1.phase, "title" => &1.title}
            ) ++ [c("start", "Later")]
        )

      # in_progress -> in_progress writes nothing new; back to todo is free.
      assert {:ok, _} = Projects.update_assignment_status(fresh(a), %{status: "in_progress"})

      assert {:ok, %Assignment{status: "todo"}} =
               Projects.update_assignment_status(fresh(a), %{status: "todo"})

      assert {:ok, %Assignment{status: "waiting"}} =
               Projects.update_assignment_status(fresh(a), %{status: "waiting"})
    end

    test "a row of a template is never judged" do
      t = fixture_template()
      {:ok, t} = Features.set_flags(t, %{"strict_order" => true})
      a = row!(t, "A", %{}, checks: [c("start", "Keys"), c("finish", "Paid")])
      b = row!(t, "B")
      wait_on!(b, a)

      assert {:ok, %Assignment{status: "in_progress"}} = start(a)
      assert {:ok, %Assignment{status: "in_progress"}} = start(b)
      assert {:ok, %Assignment{status: "done"}} = finish(b)
    end

    test "complete_assignment is refused the same way, and says nothing was written" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("finish", "Paid")])

      assert {:error, {:refused, [%{kind: :check, title: "Paid"}]}} =
               Projects.complete_assignment(fresh(a), nil)

      assert fresh(a).completed_at == nil
      tick_all!(a)
      assert {:ok, %Assignment{status: "done"}} = Projects.complete_assignment(fresh(a), nil)
    end

    test "closing a task judges the open tasks it takes with it" do
      p = plain()
      parent = row!(p, "Parent")
      child = row!(p, "Child", %{}, checks: [c("finish", "Child paid")])
      {:ok, _} = Outline.move(fresh(child), parent.uuid, :last)

      assert {:error, {:refused, reasons}} = Projects.complete_assignment(fresh(parent), nil)
      assert reason_titles(reasons) == ["Child paid"]
      assert status(parent) == "todo"
      assert status(child) == "todo"

      tick_all!(child)
      assert {:ok, _} = Projects.complete_assignment(fresh(parent), nil)
      assert status(parent) == "done"
      assert status(child) == "done"
    end

    test "update_assignment_form with a new status judges it; the same status does not" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("start", "Keys")])

      assert {:error, {:refused, [%{title: "Keys"}]}} =
               Projects.update_assignment_form(fresh(a), %{"status" => "in_progress"})

      assert status(a) == "todo"
      assert {:ok, _} = Projects.update_assignment_form(fresh(a), %{"status" => "todo"})

      tick_all!(a)

      assert {:ok, %Assignment{status: "in_progress"}} =
               Projects.update_assignment_form(fresh(a), %{"status" => "in_progress"})
    end

    test "a form that sends a changed list and a status is refused as one write: the list is not written" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("start", "Keys")])

      items =
        for x <- Checks.list(a.uuid),
            do: %{"uuid" => x.uuid, "phase" => x.phase, "title" => x.title}

      assert {:error, {:refused, [%{title: "Keys"}]}} =
               Projects.update_assignment_form(fresh(a), %{"status" => "in_progress"},
                 checks: items ++ [c("finish", "Paid")]
               )

      assert status(a) == "todo"
      assert Enum.map(Checks.list(a.uuid), & &1.title) == ["Keys"]

      tick_all!(a)

      assert {:ok, %Assignment{status: "in_progress"}} =
               Projects.update_assignment_form(fresh(a), %{"status" => "in_progress"},
                 checks: items ++ [c("finish", "Paid")]
               )

      assert Enum.map(Checks.list(a.uuid), & &1.title) == ["Keys", "Paid"]
    end

    test "a progress write that would close it is judged" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("finish", "Paid")])

      assert {:error, {:refused, _}} =
               Projects.update_assignment_status(fresh(a), %{status: "done", progress_pct: 100})

      assert fresh(a).progress_pct == 0
      tick_all!(a)

      assert {:ok, %Assignment{status: "done"}} =
               Projects.update_assignment_status(fresh(a), %{status: "done", progress_pct: 100})
    end
  end

  describe "the strict order" do
    test "a task waits for what it depends on; once that is done it goes" do
      p = strict()
      a = row!(p, "A")
      b = row!(p, "B")
      wait_on!(b, a)

      assert {:error, {:refused, reasons}} = start(b)
      assert reason_uuids(reasons) == [a.uuid]
      assert {:error, {:refused, _}} = finish(b)

      assert {:ok, _} = finish(a)
      assert {:ok, %Assignment{status: "in_progress"}} = start(b)
    end

    test "the same dependency without the flag is not a stop" do
      p = plain()
      a = row!(p, "A")
      b = row!(p, "B")
      wait_on!(b, a)

      assert {:ok, %Assignment{status: "in_progress"}} = start(b)
    end

    test "the flag turned on later acts on what is already there" do
      p = plain()
      a = row!(p, "A")
      b = row!(p, "B")
      wait_on!(b, a)

      {:ok, _} = Features.set_flags(p, %{"strict_order" => true})
      assert {:error, {:refused, _}} = start(b)
      {:ok, _} = Features.set_flags(p, %{"strict_order" => false})
      assert {:ok, _} = start(b)
    end

    test "a task under a block waits for what the block waits on" do
      p = strict()
      gate = row!(p, "Gate")
      block = row!(p, "Block")
      inner = row!(p, "Inner")
      {:ok, _} = Outline.move(fresh(inner), block.uuid, :last)
      wait_on!(block, gate)

      assert {:error, {:refused, reasons}} = start(inner)
      assert reason_uuids(reasons) == [gate.uuid]

      assert {:ok, _} = finish(gate)
      assert {:ok, %Assignment{status: "in_progress"}} = start(inner)
    end

    test "a removed or pending row does not hold anyone" do
      p = strict()
      a = row!(p, "A")
      b = row!(p, "B")
      wait_on!(b, a)
      assert {:error, {:refused, _}} = start(b)

      for review <- ["removed", "pending"] do
        {1, _} =
          Repo.update_all(from(x in Assignment, where: x.uuid == ^a.uuid),
            set: [review_status: review]
          )

        assert {:ok, _} = start(b)
        {:ok, _} = Projects.update_assignment_status(fresh(b), %{status: "todo"})
      end

      {1, _} =
        Repo.update_all(from(x in Assignment, where: x.uuid == ^a.uuid),
          set: [review_status: "accepted"]
        )

      assert {:error, {:refused, _}} = start(b)
    end

    test "a task of a sub-project waits for what its row in the parent waits on" do
      parent = strict()
      gate = row!(parent, "Gate")

      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(parent.uuid, %{"name" => "Kid"})

      {:ok, _} = Projects.start_project(child)
      inner = row!(child, "Inner")
      wait_on!(link, gate)

      assert {:error, {:refused, reasons}} = start(inner)
      assert reason_uuids(reasons) == [gate.uuid]

      assert {:ok, _} = finish(gate)
      assert {:ok, _} = start(inner)
    end

    test "the flag only on the child does not hold the parent's tasks" do
      parent = plain()
      a = row!(parent, "A")
      b = row!(parent, "B")
      wait_on!(b, a)

      {:ok, %{child_project: child}} = Projects.create_subproject(parent.uuid, %{"name" => "Kid"})
      {:ok, _} = Features.set_flags(child, %{"strict_order" => true})

      assert {:ok, _} = start(b)
    end

    test "a sub-project's row: its order is judged only when subproject_auto is off" do
      parent = strict()
      gate = row!(parent, "Gate")
      {:ok, %{assignment: link}} = Projects.create_subproject(parent.uuid, %{"name" => "Kid"})
      wait_on!(link, gate)

      ctx = Gate.context(parent.uuid)
      assert Gate.refusals(ctx, [fresh(link)], "in_progress") == %{}

      {:ok, _} = Features.set_flags(parent, %{"subproject_auto" => false})
      ctx = Gate.context(parent.uuid)
      assert %{} = refused = Gate.refusals(ctx, [fresh(link)], "in_progress")
      assert [%{kind: :order, uuid: uuid}] = refused[link.uuid]
      assert uuid == gate.uuid
    end

    test "a sub-project's row set by hand: refused only where the parent's subproject_auto is off" do
      parent = strict()
      gate = row!(parent, "Gate")
      {:ok, %{assignment: link}} = Projects.create_subproject(parent.uuid, %{"name" => "Kid"})
      wait_on!(link, gate)

      # Auto on: the row follows its own project, its order is not a person's to judge.
      assert {:ok, %Assignment{status: "in_progress"}} = start(link)
      {:ok, _} = Projects.update_assignment_status(fresh(link), %{status: "todo"})

      {:ok, _} = Features.set_flags(parent, %{"subproject_auto" => false})
      assert {:error, {:refused, [%{kind: :order, uuid: uuid}]}} = start(link)
      assert uuid == gate.uuid
      assert status(link) == "todo"

      assert {:ok, _} = finish(gate)
      assert {:ok, %Assignment{status: "in_progress"}} = start(link)
    end

    test "a sub-project's row has no conditions to judge" do
      parent = plain()
      {:ok, %{assignment: link}} = Projects.create_subproject(parent.uuid, %{"name" => "Kid"})
      ctx = Gate.context(parent.uuid)
      assert Gate.refusals(ctx, [fresh(link)], "done") == %{}
    end
  end

  describe "the context" do
    test "a project with nothing to tick and no order is inactive and answers nothing" do
      p = plain()
      row!(p, "A")

      ctx = Gate.context(p.uuid)
      refute ctx.active?
      assert Gate.refusals(ctx, Projects.list_assignments(p.uuid), "done") == %{}
    end

    test "an inactive context reads no rows, no dependencies and no conditions' list" do
      p = plain()
      for n <- 1..4, do: row!(p, "T#{n}")

      {_, few} = QueryCounter.count(fn -> Gate.context(p.uuid) end)
      for n <- 5..12, do: row!(p, "T#{n}")
      {_, many} = QueryCounter.count(fn -> Gate.context(p.uuid) end)

      # the same few reads (is any condition left? the flag? a template?),
      # whatever the length of the list, and none of the dependencies
      assert few == many
      queries = QueryCounter.statements(fn -> Gate.context(p.uuid) end)
      refute Enum.any?(queries, &(&1 =~ "phoenix_kit_project_dependencies"))

      # the twin: with the flag on, the same call reads the rows and the dependencies
      {:ok, _} = Features.set_flags(p, %{"strict_order" => true})

      {_, active} = QueryCounter.count(fn -> Gate.context(p.uuid) end)
      assert active > many

      queries = QueryCounter.statements(fn -> Gate.context(p.uuid) end)
      assert Enum.any?(queries, &(&1 =~ "phoenix_kit_project_dependencies"))
    end

    test "with a condition left to tick it is active, order or not" do
      p = plain()
      a = row!(p, "A", %{}, checks: [c("start", "Keys")])
      ctx = Gate.context(p.uuid)
      assert ctx.active?
      assert ctx.order == nil
      assert Map.has_key?(ctx.checks, a.uuid)

      tick_all!(a)
      refute Gate.context(p.uuid).active?
    end

    test "a template's context is inactive even with the flag on" do
      t = fixture_template()
      {:ok, t} = Features.set_flags(t, %{"strict_order" => true})
      row!(t, "A", %{}, checks: [c("start", "Keys")])
      refute Gate.context(t.uuid).active?
      refute Gate.hold_back?(t.uuid)
    end

    test "order: false leaves the order out" do
      p = strict()
      row!(p, "A")
      assert Gate.context(p.uuid).active?
      refute Gate.context(p.uuid, order: false).active?
    end

    test "closing_together counts the rows as done, and mark_closed does for the next call" do
      p = strict()
      a = row!(p, "A")
      b = row!(p, "B")
      wait_on!(b, a)
      ctx = Gate.context(p.uuid)
      rows = [fresh(a), fresh(b)]

      assert %{} = alone = Gate.refusals(ctx, [fresh(b)], "done")
      assert [%{kind: :order, uuid: uuid}] = alone[b.uuid]
      assert uuid == a.uuid

      assert Gate.refusals(ctx, rows, "done", closing_together: [a.uuid, b.uuid]) == %{}

      assert Gate.refusals(Gate.mark_closed(ctx, [a.uuid]), [fresh(b)], "done") == %{}
      # the twin: closing_together only names what it names
      assert Map.has_key?(Gate.refusals(ctx, rows, "done", closing_together: [b.uuid]), b.uuid)
    end

    test "one context judges a whole page without another read" do
      p = strict()
      first = row!(p, "T0")

      rows =
        for n <- 1..12 do
          t = row!(p, "T#{n}")
          wait_on!(t, first)
          t
        end

      ctx = Gate.context(p.uuid)
      page = Enum.map(rows, &fresh/1)

      {refused, reads} = QueryCounter.count(fn -> Gate.refusals(ctx, page, "in_progress") end)
      assert reads == 0
      assert map_size(refused) == 12
      assert refused |> Map.values() |> Enum.all?(&(reason_uuids(&1) == [first.uuid]))
    end

    test "building the context costs the same for a long list as for a short one" do
      small = strict()
      for n <- 1..2, do: row!(small, "S#{n}")
      big = strict()
      for n <- 1..14, do: row!(big, "B#{n}")

      {_, few} = QueryCounter.count(fn -> Gate.context(small.uuid) end)
      {_, many} = QueryCounter.count(fn -> Gate.context(big.uuid) end)
      assert few == many
    end
  end

  describe "Order.blockers/2" do
    test "own dependencies, and those of the tasks above, come back with what holds" do
      p = strict()
      a = row!(p, "A")
      block = row!(p, "Block")
      inner = row!(p, "Inner")
      {:ok, _} = Outline.move(fresh(inner), block.uuid, :last)
      wait_on!(block, a)

      ctx = Gate.context(p.uuid)
      blockers = Order.blockers([fresh(inner), fresh(block), fresh(a)], ctx)
      assert Map.keys(blockers) |> Enum.sort() == Enum.sort([inner.uuid, block.uuid])
      assert [%{uuid: uuid, label: "A", project_uuid: puuid}] = blockers[block.uuid]
      assert uuid == a.uuid and puuid == p.uuid
      assert Order.clear?(fresh(a), ctx)
      refute Order.clear?(fresh(inner), ctx)
    end

    test "nothing without a loaded order" do
      p = plain()
      a = row!(p, "A")
      assert Order.blockers([fresh(a)], Gate.context(p.uuid)) == %{}
    end
  end

  describe "a new row" do
    test "done with its start conditions unticked is refused and nothing is written" do
      p = plain()
      before = length(Projects.list_assignments(p.uuid))

      assert {:error, :assignment, {:refused, reasons}} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "New", "ad_hoc" => true},
                 %{"status" => "done"},
                 checks: [c("start", "Keys")]
               )

      assert reason_titles(reasons) == ["Keys"]
      assert length(Projects.list_assignments(p.uuid)) == before

      # the twin: todo goes through with the same list
      assert {:ok, %{assignment: a}} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "New", "ad_hoc" => true},
                 %{"status" => "todo"},
                 checks: [c("start", "Keys")]
               )

      assert a.status == "todo"
    end

    test "create_assignment started with conditions is refused; with none it is not" do
      p = plain()

      {:ok, task} =
        Projects.create_task(%{"title" => "Lib #{System.unique_integer([:positive])}"})

      assert {:error, {:refused, [%{title: "Keys"}]}} =
               Projects.create_assignment(
                 %{"project_uuid" => p.uuid, "task_uuid" => task.uuid, "status" => "in_progress"},
                 checks: [c("start", "Keys")]
               )

      assert {:ok, %Assignment{status: "in_progress"}} =
               Projects.create_assignment(%{
                 "project_uuid" => p.uuid,
                 "task_uuid" => task.uuid,
                 "status" => "in_progress"
               })
    end

    test "a new row with no conditions of its own is not judged: the conditions table is not read" do
      p = plain()
      # a condition elsewhere in the project makes the project's context active
      row!(p, "Other", %{}, checks: [c("start", "Keys")])

      statements =
        QueryCounter.statements(fn ->
          assert {:ok, %{assignment: %{status: "done"}}} =
                   Projects.create_task_with_assignment(
                     p.uuid,
                     %{"title" => "Plain", "ad_hoc" => true},
                     %{"status" => "done"}
                   )
        end)

      refute Enum.any?(statements, &(&1 =~ "phoenix_kit_project_assignment_checks"))

      # the twin: with a condition of its own the new row is judged
      assert {:error, :assignment, {:refused, [_]}} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "Held", "ad_hoc" => true},
                 %{"status" => "done"},
                 checks: [c("start", "Own")]
               )
    end

    test "under the strict order a new row is at most todo, progress 0" do
      p = strict()

      assert {:ok, %{assignment: a}} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "New", "ad_hoc" => true},
                 %{"status" => "done", "progress_pct" => 100}
               )

      assert a.status == "todo"
      assert a.progress_pct == 0
      assert a.completed_at == nil

      {:ok, task} =
        Projects.create_task(%{"title" => "Lib #{System.unique_integer([:positive])}"})

      assert {:ok, b} =
               Projects.create_assignment(%{
                 "project_uuid" => p.uuid,
                 "task_uuid" => task.uuid,
                 "status" => "in_progress"
               })

      assert b.status == "todo"
    end

    test "a waiting row stays waiting under the strict order" do
      p = strict()
      a = row!(p, "A", %{"status" => "waiting"})
      assert a.status == "waiting"
    end

    test "without the flag the same status is kept (the twin)" do
      p = plain()

      assert {:ok, %{assignment: a}} =
               Projects.create_task_with_assignment(
                 p.uuid,
                 %{"title" => "New", "ad_hoc" => true},
                 %{"status" => "done", "progress_pct" => 100}
               )

      assert a.status == "done"
    end

    test "a template takes the status as it is, flag or not" do
      t = fixture_template()
      {:ok, t} = Features.set_flags(t, %{"strict_order" => true})
      a = row!(t, "A", %{"status" => "in_progress"})
      assert a.status == "in_progress"
    end

    test "a task pulled in with its closure: the root under the strict order is held back" do
      p = strict()

      {:ok, root} =
        Projects.create_task(%{"title" => "Root #{System.unique_integer([:positive])}"})

      assert {:ok, %{root: r}} =
               Projects.create_assignments_with_closure(root.uuid, p.uuid, %{"status" => "done"})

      assert r.status == "todo"
    end

    test "the closure's root refused by its conditions leaves nothing behind" do
      p = plain()

      {:ok, root} =
        Projects.create_task(%{"title" => "Root #{System.unique_integer([:positive])}"})

      before = length(Projects.list_assignments(p.uuid))

      assert {:error, {:refused, [%{title: "Keys"}]}} =
               Projects.create_assignments_with_closure(root.uuid, p.uuid, %{"status" => "done"},
                 checks: [c("start", "Keys")]
               )

      assert length(Projects.list_assignments(p.uuid)) == before
    end
  end

  describe "refusal_text/1" do
    test "names conditions and tasks, the first few, then a count" do
      checks =
        for t <- ~w(a b c d e f g),
            do: %{kind: :check, uuid: t, title: t, phase: "start", assignment_uuid: "x"}

      text = Projects.refusal_text(checks, :unrestricted)
      assert text =~ "a, b, c, d, e"
      assert text =~ "+2"
      refute text =~ "f,"

      order = [
        %{kind: :order, uuid: Ecto.UUID.generate(), label: "Walls", project_uuid: "p"}
      ]

      assert Projects.refusal_text(order, :unrestricted) =~ "Walls"
      assert Projects.refusal_text(checks ++ order, :unrestricted) =~ "Walls"
      assert Projects.refusal_text([], :unrestricted) == ""
    end
  end

  describe "a blocker in a project the viewer cannot open" do
    import PhoenixKitProjects.LiveCase, only: [fake_scope: 1]

    alias PhoenixKit.Users.Auth
    alias PhoenixKitProjects.Members

    # `Inner`, in a sub-project, waits through its row in the parent for
    # `Gate`, a row of the parent. The page of the sub-project is the one
    # that says so.
    setup do
      parent = strict()
      gate = row!(parent, "Gate")

      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(parent.uuid, %{"name" => "Kid"})

      {:ok, _} = Projects.start_project(child)
      inner = row!(child, "Inner")
      wait_on!(link, gate)

      {:error, {:refused, reasons}} = start(inner)

      {:ok, user} =
        Auth.register_user(%{
          "email" => "blocker-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(child, user.uuid, role: "member")

      %{
        reasons: reasons,
        gate: gate,
        parent: parent,
        in_kid: fake_scope(user_uuid: user.uuid, permissions: ["projects"]),
        everywhere: fake_scope([])
      }
    end

    test "named when the viewer may open that project, kept as it was", ctx do
      assert [%{label: "Gate", uuid: uuid}] = Projects.mask_refusals(ctx.reasons, ctx.everywhere)
      assert uuid == ctx.gate.uuid

      assert Projects.refusal_text(ctx.reasons, ctx.everywhere) =~ "Gate"
    end

    test "not named when the viewer has no part in it: the words and the data say only where",
         ctx do
      assert [%{kind: :order, hidden: true, project_uuid: project} = masked] =
               Projects.mask_refusals(ctx.reasons, ctx.in_kid)

      assert project == ctx.parent.uuid
      refute Map.has_key?(masked, :label)
      refute Map.has_key?(masked, :uuid)

      text = Projects.refusal_text(ctx.reasons, ctx.in_kid)
      assert text =~ "outside this project"
      refute text =~ "Gate"
    end

    test "with no viewer nobody is named; :unrestricted names everyone", ctx do
      assert [%{hidden: true}] = Projects.mask_refusals(ctx.reasons, nil)
      refute Projects.refusal_text(ctx.reasons, nil) =~ "Gate"
      assert Projects.refusal_text(ctx.reasons, nil) =~ "outside this project"

      assert Projects.mask_refusals(ctx.reasons, :unrestricted) == ctx.reasons
      assert Projects.refusal_text(ctx.reasons, :unrestricted) =~ "Gate"
    end

    test "a function answers for what an API key reaches", ctx do
      parent = ctx.parent.uuid

      assert [%{hidden: true}] = Projects.mask_refusals(ctx.reasons, &(&1 != parent))
      assert [%{label: "Gate"}] = Projects.mask_refusals(ctx.reasons, &(&1 == parent))
    end

    test "a condition and a blocker of the viewer's own project stay named", ctx do
      check = %{kind: :check, uuid: "k", title: "Keys", phase: "start", assignment_uuid: "x"}
      reasons = [check | ctx.reasons]
      masked = Projects.mask_refusals(reasons, ctx.in_kid)

      assert hd(masked) == check
      text = Projects.refusal_text(reasons, ctx.in_kid)
      assert text =~ "Keys"
      assert text =~ "outside this project"
    end
  end
end
