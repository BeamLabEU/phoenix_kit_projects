defmodule PhoenixKitProjects.Integration.OutlineGateTest do
  @moduledoc """
  The tick rules (`Outline.settle/3`, `settle_tree/2`) with the rule of
  `PhoenixKitProjects.Gate` in them: a parent is not closed over a condition
  or an order that keeps it open, what is under a task closes with it or not
  at all, and the climb stops at a parent that is held.

  `Projects.settle_outline` rescues everything and answers "nobody was
  closed", so a crash in the rule looks exactly like a refusal. Every
  "stays open" here has a twin that closes, and the log is read for the
  rescue's own line.
  """

  use PhoenixKitProjects.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitProjects.{Checks, Features, Outline, Projects, QueryCounter}
  alias PhoenixKitProjects.Schemas.Assignment

  defp c(phase, title), do: %{"phase" => phase, "title" => title}
  defp line(text, depth \\ 0), do: %{"id" => nil, "tmp" => text, "text" => text, "depth" => depth}

  defp project(strict? \\ false) do
    p = fixture_project()
    {:ok, p} = if strict?, do: Features.set_flags(p, %{"strict_order" => true}), else: {:ok, p}
    {:ok, _} = Projects.start_project(p)
    p
  end

  # The tasks of a typed list by title.
  defp outline!(p, lines) do
    {:ok, _} = Outline.sync(p.uuid, lines, [])
    Map.new(Projects.list_assignments(p.uuid), &{&1.task.title, &1})
  end

  defp fresh(a), do: Projects.get_assignment(a.uuid)
  defp status(a), do: fresh(a).status

  defp conditions!(a, items), do: {:ok, _} = Checks.replace(fresh(a), items)

  defp tick_all!(a) do
    for check <- Checks.list(a.uuid),
        do: {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)
  end

  defp done!(rows) do
    uuids = Enum.map(List.wrap(rows), & &1.uuid)

    {_, _} =
      Repo.update_all(from(x in Assignment, where: x.uuid in ^uuids),
        set: [status: "done", progress_pct: 100]
      )
  end

  defp complete(a), do: Projects.complete_assignment(fresh(a), nil)

  # The parent was closed by a write that did not see the condition on its
  # second subtask (the gap `tick_below` refuses to settle).
  defp gap_tree(ticked?) do
    p = project()
    t = outline!(p, [line("Grand"), line("Parent", 1), line("One", 2), line("Two", 2)])
    conditions!(t["Two"], [c("finish", "Paid")])
    if ticked?, do: tick_all!(t["Two"])
    done!(t["Parent"])
    t
  end

  defp without_settle_failure(fun) do
    log = capture_log(fun)
    refute log =~ "outline settle failed", log
  end

  describe "the climb" do
    test "the last subtask ticked does not close a parent whose conditions are not ticked" do
      p = project()
      t = outline!(p, [line("Parent"), line("One", 1), line("Two", 1)])
      conditions!(t["Parent"], [c("finish", "Report")])

      without_settle_failure(fn ->
        {:ok, _} = complete(t["One"])
        {:ok, _} = complete(t["Two"])
      end)

      assert status(t["Two"]) == "done"
      assert status(t["Parent"]) != "done"
    end

    test "the twin: the same list with the condition ticked closes the parent" do
      p = project()
      t = outline!(p, [line("Parent"), line("One", 1), line("Two", 1)])
      conditions!(t["Parent"], [c("finish", "Report")])
      tick_all!(t["Parent"])

      without_settle_failure(fn ->
        {:ok, _} = complete(t["One"])
        {:ok, _} = complete(t["Two"])
      end)

      assert status(t["Parent"]) == "done"
    end

    test "it stops at a held parent: the grandparent is not closed over it" do
      p = project()

      t =
        outline!(p, [line("Grand"), line("Parent", 1), line("Child", 2)])

      conditions!(t["Parent"], [c("finish", "Report")])

      without_settle_failure(fn -> {:ok, _} = complete(t["Child"]) end)
      assert status(t["Child"]) == "done"
      assert status(t["Parent"]) != "done"
      assert status(t["Grand"]) != "done"

      # the twin, in the same shape
      q = project()
      u = outline!(q, [line("Grand"), line("Parent", 1), line("Child", 2)])
      without_settle_failure(fn -> {:ok, _} = complete(u["Child"]) end)
      assert status(u["Parent"]) == "done"
      assert status(u["Grand"]) == "done"
    end

    test "a held parent does not hold a sibling's branch: the rest of the tree still settles" do
      p = project()

      t =
        outline!(p, [
          line("Left"),
          line("L1", 1),
          line("Right"),
          line("R1", 1)
        ])

      conditions!(t["Left"], [c("finish", "Report")])

      without_settle_failure(fn ->
        {:ok, _} = complete(t["L1"])
        {:ok, _} = complete(t["R1"])
      end)

      assert status(t["Left"]) != "done"
      assert status(t["Right"]) == "done"
    end
  end

  describe "closing a task closes what is under it, all or nothing" do
    test "one open subtask kept by its conditions: the write is refused, nothing moves" do
      p = project()
      t = outline!(p, [line("Parent"), line("One", 1), line("Two", 1)])
      conditions!(t["Two"], [c("finish", "Paid")])

      assert {:error, {:refused, reasons}} = complete(t["Parent"])
      assert [%{kind: :check, title: "Paid", assignment_uuid: uuid}] = reasons
      assert uuid == t["Two"].uuid
      assert Enum.all?(["Parent", "One", "Two"], &(status(t[&1]) != "done"))

      tick_all!(t["Two"])
      assert {:ok, _} = complete(t["Parent"])
      assert Enum.all?(["Parent", "One", "Two"], &(status(t[&1]) == "done"))
    end

    test "settle/3 itself, after the parent is already done: nothing under it closes and nothing above climbs" do
      t = gap_tree(false)

      without_settle_failure(fn ->
        assert Outline.settle(fresh(t["Parent"]), "todo", nil) == []
      end)

      assert status(t["One"]) != "done"
      assert status(t["Two"]) != "done"
      assert status(t["Grand"]) != "done"
    end

    test "the twin: with the condition ticked the same call closes the subtree and climbs" do
      t = gap_tree(true)

      without_settle_failure(fn ->
        changed = Outline.settle(fresh(t["Parent"]), "todo", nil)
        assert t["One"].uuid in changed and t["Two"].uuid in changed
        assert t["Grand"].uuid in changed
      end)

      assert status(t["Grand"]) == "done"
    end

    test "under the strict order B, which waits for A, closes with it when both go with the parent" do
      p = project(true)
      t = outline!(p, [line("Parent"), line("A", 1), line("B", 1)])
      {:ok, _} = Projects.add_dependency(t["B"].uuid, t["A"].uuid)

      without_settle_failure(fn -> assert {:ok, _} = complete(t["Parent"]) end)
      assert Enum.all?(["Parent", "A", "B"], &(status(t[&1]) == "done"))
    end

    test "the twin: what waits on something outside the group keeps the group open" do
      p = project(true)
      t = outline!(p, [line("Parent"), line("A", 1), line("B", 1), line("Outside")])
      {:ok, _} = Projects.add_dependency(t["B"].uuid, t["Outside"].uuid)

      assert {:error, {:refused, [%{kind: :order, uuid: uuid}]}} = complete(t["Parent"])
      assert uuid == t["Outside"].uuid
      assert Enum.all?(["Parent", "A", "B"], &(status(t[&1]) != "done"))
    end
  end

  describe "the gaps" do
    test "an open task with a condition moved under a done parent reopens it, and closes nobody" do
      p = project()
      t = outline!(p, [line("Parent"), line("One", 1), line("Loose")])
      conditions!(t["Loose"], [c("finish", "Paid")])
      done!([t["Parent"], t["One"]])

      without_settle_failure(fn ->
        {:ok, _} = Outline.move(fresh(t["Loose"]), t["Parent"].uuid, :last)
      end)

      assert status(t["Parent"]) != "done"
      assert status(t["Loose"]) != "done"
      assert status(t["One"]) == "done"
    end

    test "a dependency added to a subtask after the parent closed: nobody is closed, the parent stays done until the next settle_tree" do
      p = project(true)
      t = outline!(p, [line("Parent"), line("One", 1), line("Gate")])
      done!([t["Parent"]])
      {:ok, _} = Projects.add_dependency(t["One"].uuid, t["Gate"].uuid)

      # the tick rules run for a parent that is done already: what is under it is held
      without_settle_failure(fn ->
        assert Outline.settle(fresh(t["Parent"]), "todo", nil) == []
      end)

      assert status(t["One"]) != "done"
      assert status(t["Parent"]) == "done"

      # the next settle_tree puts the parent right
      Outline.settle_tree(p.uuid)
      assert status(t["Parent"]) != "done"
    end

    test "a grandchild closed under a held parent closes neither the parent nor the grandparent, in settle_tree too" do
      p = project()
      t = outline!(p, [line("Grand"), line("Parent", 1), line("Child", 2)])
      conditions!(t["Parent"], [c("finish", "Report")])
      done!(t["Child"])

      without_settle_failure(fn -> Outline.settle_tree(p.uuid) end)
      assert status(t["Parent"]) != "done"
      assert status(t["Grand"]) != "done"

      tick_all!(t["Parent"])
      without_settle_failure(fn -> Outline.settle_tree(p.uuid) end)
      assert status(t["Parent"]) == "done"
      assert status(t["Grand"]) == "done"
    end

    test "a restored task goes through the same rule: a done parent is reopened" do
      p = project()
      t = outline!(p, [line("Parent"), line("One", 1), line("Two", 1)])
      done!([t["Parent"], t["One"]])

      {1, _} =
        Repo.update_all(from(x in Assignment, where: x.uuid == ^t["Two"].uuid),
          set: [review_status: "removed"]
        )

      {:ok, _} = Outline.restore(Repo.get!(Assignment, t["Two"].uuid))
      assert status(t["Two"]) != "done"
      assert status(t["Parent"]) != "done"
    end
  end

  describe "a sub-project turned back into a task" do
    defp converted(gate_done?) do
      p = project(true)
      t = outline!(p, [line("Gate"), line("Fit")])
      {:ok, _} = Projects.add_dependency(t["Fit"].uuid, t["Gate"].uuid)
      {:ok, %{project: child}} = PhoenixKitProjects.TaskConversion.to_subproject(fresh(t["Fit"]))

      {:ok, %{assignment: seal}} =
        Projects.create_task_with_assignment(
          child.uuid,
          %{"title" => "Seal", "ad_hoc" => true},
          %{"status" => "todo"}
        )

      done!(seal)
      if gate_done?, do: done!(t["Gate"])
      {:ok, _} = PhoenixKitProjects.TaskConversion.to_task(fresh(t["Fit"]))
      t
    end

    test "the rows that came in close the task only when the order lets it" do
      t = converted(false)
      without_settle_failure(fn -> assert status(t["Fit"]) != "done" end)
    end

    test "the twin: with what it waits on done, the same conversion closes it" do
      t = converted(true)
      assert status(t["Fit"]) == "done"
    end
  end

  describe "a repeating parent" do
    defp repeating(title_count) do
      p = project()
      t = outline!(p, [line("Parent") | for(n <- 1..title_count, do: line("Sub #{n}", 1))])

      {1, _} =
        Repo.update_all(from(x in Assignment, where: x.uuid == ^t["Parent"].uuid),
          set: [repeat_rule: %{"every" => 1, "unit" => "week"}]
        )

      {p, t}
    end

    defp occurrences(p),
      do: p.uuid |> Projects.list_assignments() |> Enum.count(&(&1.task.title == "Parent"))

    test "closed by the tick rules it makes one next occurrence" do
      {p, t} = repeating(1)
      without_settle_failure(fn -> {:ok, _} = complete(t["Sub 1"]) end)

      assert status(t["Parent"]) == "done"
      assert occurrences(p) == 2
    end

    test "held by a condition it is not closed, and makes none" do
      {p, t} = repeating(1)
      conditions!(t["Parent"], [c("finish", "Report")])

      without_settle_failure(fn -> {:ok, _} = complete(t["Sub 1"]) end)

      assert status(t["Parent"]) != "done"
      assert occurrences(p) == 1
    end
  end

  describe "the status events" do
    test "are announced for the rows that were closed, not for those that were held" do
      p = project()
      t = outline!(p, [line("Left"), line("L1", 1), line("Right"), line("R1", 1)])
      conditions!(t["Left"], [c("finish", "Report")])
      :ok = PhoenixKitProjects.PubSub.subscribe(PhoenixKitProjects.PubSub.topic_all())

      {:ok, _} = complete(t["L1"])
      {:ok, _} = complete(t["R1"])

      assert_receive {:projects, :assignment_status_changed, %{uuid: right, to: "done"}}, 500
      uuids = collect_done([right])
      assert t["Right"].uuid in uuids
      refute t["Left"].uuid in uuids
    end

    defp collect_done(acc) do
      receive do
        {:projects, :assignment_status_changed, %{uuid: uuid, to: "done"}} ->
          collect_done([uuid | acc])
      after
        200 -> acc
      end
    end
  end

  describe "settle_tree/2" do
    test "a parent whose subtasks are all done is closed; one held by a condition is passed over" do
      p = project()

      t =
        outline!(p, [line("Held"), line("H1", 1), line("Free"), line("F1", 1)])

      conditions!(t["Held"], [c("finish", "Report")])
      done!([t["H1"], t["F1"]])

      without_settle_failure(fn -> Outline.settle_tree(p.uuid) end)
      assert status(t["Free"]) == "done"
      assert status(t["Held"]) != "done"

      tick_all!(t["Held"])
      without_settle_failure(fn -> Outline.settle_tree(p.uuid) end)
      assert status(t["Held"]) == "done"
    end

    test "a parent freed by closing another one in the same call is closed by a second pass" do
      p = project(true)
      # Q comes first in the list and waits on R: the walk meets Q while R is still open.
      t = outline!(p, [line("Q"), line("Q1", 1), line("R"), line("R1", 1)])
      {:ok, _} = Projects.add_dependency(t["Q"].uuid, t["R"].uuid)
      done!([t["Q1"], t["R1"]])

      without_settle_failure(fn ->
        changed = Outline.settle_tree(p.uuid)
        assert t["R"].uuid in changed and t["Q"].uuid in changed
      end)

      assert status(t["R"]) == "done"
      assert status(t["Q"]) == "done"
    end

    test "a parent that waits on something that stays open is left, however often it runs" do
      p = project(true)
      t = outline!(p, [line("Q"), line("Q1", 1), line("Gate")])
      {:ok, _} = Projects.add_dependency(t["Q"].uuid, t["Gate"].uuid)
      done!(t["Q1"])

      without_settle_failure(fn -> assert Outline.settle_tree(p.uuid) == [] end)
      assert status(t["Q"]) != "done"

      done!(t["Gate"])
      assert t["Q"].uuid in Outline.settle_tree(p.uuid)
      assert status(t["Q"]) == "done"
    end

    test "the dependencies are read once for the context, however many passes it needs" do
      deps = &Enum.count(&1, fn q -> q =~ ~s|FROM "phoenix_kit_project_dependencies"| end)

      # One pass, nothing closed: the context's own read and no other.
      held = project(true)
      h = outline!(held, [line("Q"), line("Q1", 1), line("Gate")])
      {:ok, _} = Projects.add_dependency(h["Q"].uuid, h["Gate"].uuid)
      done!(h["Q1"])

      assert held.uuid
             |> then(&QueryCounter.statements(fn -> Outline.settle_tree(&1) end))
             |> deps.() == 1

      # Two passes, two parents closed: the same read, plus the hand-off's own read for each write.
      p = project(true)
      t = outline!(p, [line("Q"), line("Q1", 1), line("R"), line("R1", 1)])
      {:ok, _} = Projects.add_dependency(t["Q"].uuid, t["R"].uuid)
      done!([t["Q1"], t["R1"]])

      assert p.uuid
             |> then(&QueryCounter.statements(fn -> Outline.settle_tree(&1) end))
             |> deps.() == 3

      assert status(t["Q"]) == "done"
    end

    test "the settle of a move, a typed list and a restore goes through the same rule" do
      p = project()
      t = outline!(p, [line("Parent"), line("One", 1), line("Two", 1)])
      conditions!(t["Parent"], [c("finish", "Report")])
      done!([t["One"], t["Two"]])

      # a move that leaves the shape the same: the parent is not closed over its condition
      {:ok, _} = Outline.move(fresh(t["Two"]), t["Parent"].uuid, :last)
      assert status(t["Parent"]) != "done"

      {:ok, _} =
        Outline.sync(
          p.uuid,
          [
            %{"id" => t["Parent"].uuid, "tmp" => "Parent", "text" => "Parent", "depth" => 0},
            %{"id" => t["One"].uuid, "tmp" => "One", "text" => "One", "depth" => 1},
            %{"id" => t["Two"].uuid, "tmp" => "Two", "text" => "Two", "depth" => 1}
          ],
          [t["Parent"].uuid, t["One"].uuid, t["Two"].uuid]
        )

      assert status(t["Parent"]) != "done"
    end
  end

  # A write ticks only the parents whose subtasks it changed. Any other stays
  # open: it cannot be told from one a person reopened, and that one never
  # closes by itself.
  describe "a parent whose subtasks the write did not change" do
    defp skip!(a) do
      {:ok, _} =
        Projects.update_assignment_status(fresh(a), %{status: "done", skipped: true})
    end

    defp move_elsewhere!(t), do: {:ok, _} = Outline.move(fresh(t["X"]), t["B"].uuid, :last)

    test "reopened by hand it stays open, its conditions ticked again or not" do
      p = project()

      t =
        outline!(p, [line("Parent"), line("One", 1), line("B"), line("B1", 1), line("X")])

      conditions!(t["Parent"], [c("finish", "Report")])
      tick_all!(t["Parent"])
      {:ok, _} = complete(t["One"])
      assert status(t["Parent"]) == "done"

      {:ok, _} = Projects.reopen_assignment(fresh(t["Parent"]))
      without_settle_failure(fn -> move_elsewhere!(t) end)
      assert status(t["Parent"]) != "done"

      tick_all!(t["Parent"])
      without_settle_failure(fn -> {:ok, _} = Outline.move(fresh(t["X"]), nil, :last) end)
      assert status(t["Parent"]) != "done"
    end

    test "a parent closed as not needed and reopened stays open; so does one over a skipped step" do
      p = project(true)

      t =
        outline!(p, [
          line("Skipped"),
          line("S1", 1),
          line("Over"),
          line("O1", 1),
          line("B"),
          line("X")
        ])

      for title <- ["Skipped", "O1"] do
        {1, _} =
          Repo.update_all(from(x in Assignment, where: x.uuid == ^t[title].uuid),
            set: [optional: true]
          )
      end

      skip!(t["O1"])
      assert status(t["Over"]) == "done"
      done!(t["S1"])
      skip!(t["Skipped"])

      for title <- ["Skipped", "Over"],
          do: {:ok, _} = Projects.reopen_assignment(fresh(t[title]))

      without_settle_failure(fn -> move_elsewhere!(t) end)

      assert %{status: status, skipped: false} = fresh(t["Skipped"])
      assert status != "done"
      assert status(t["Over"]) != "done"
      assert %{status: "done", skipped: true} = fresh(t["O1"])
    end

    for {order, titles} <- [
          {"before", [{"Q", 0}, {"Q1", 1}, {"R", 0}, {"R1", 1}, {"R2", 1}]},
          {"after", [{"R", 0}, {"R1", 1}, {"R2", 1}, {"Q", 0}, {"Q1", 1}]}
        ] do
      # Q waits on R, and R2 is the last open part of R.
      defp unquote(:"waiting_parent_#{order}")() do
        p = project(true)
        t = outline!(p, for({title, depth} <- unquote(titles), do: line(title, depth)))
        {:ok, _} = Projects.add_dependency(t["Q"].uuid, t["R"].uuid)
        t
      end

      defp unquote(:"move_closes_#{order}")(t) do
        without_settle_failure(fn -> {:ok, _} = Outline.move(fresh(t["R2"]), nil, :last) end)
        assert status(t["R"]) == "done"
      end

      test "reopened by hand it stays open when the move closes what it waits on (#{order} it in the list)" do
        t = unquote(:"waiting_parent_#{order}")()
        done!([t["Q"], t["Q1"], t["R1"]])
        {:ok, _} = Projects.reopen_assignment(fresh(t["Q"]))

        unquote(:"move_closes_#{order}")(t)
        assert status(t["Q"]) != "done"
      end

      test "held by the order it waits for a person when the move frees it (#{order} it in the list)" do
        t = unquote(:"waiting_parent_#{order}")()
        done!([t["Q1"], t["R1"]])

        unquote(:"move_closes_#{order}")(t)
        assert status(t["Q"]) != "done"
        assert {:ok, _} = complete(t["Q"])
      end
    end
  end

  describe "a new line in the typed list" do
    test "comes ticked only where the strict order does not act" do
      free = project()

      {:ok, _} =
        Outline.sync(free.uuid, [Map.put(line("Ready"), "done", true)], [], allow_done: true)

      assert [%{status: "done"}] = Projects.list_assignments(free.uuid)

      strict = project(true)

      {:ok, _} =
        Outline.sync(strict.uuid, [Map.put(line("Ready"), "done", true)], [], allow_done: true)

      assert [%{status: status}] = Projects.list_assignments(strict.uuid)
      assert status != "done"
    end
  end
end
