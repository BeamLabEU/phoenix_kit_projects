defmodule PhoenixKitProjects.Integration.ChecksTest do
  @moduledoc """
  The conditions of a task (chain V33, `PhoenixKitProjects.Checks`): the
  list and its order, ticks with who and when, the states that stop a
  change (template, done, under a done task), the limit, the history lines
  and the locked half of a tick.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Activity, Checks, Outline, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck}

  setup do
    project = fixture_project()
    {:ok, _} = Projects.start_project(project)

    {:ok, user} =
      Auth.register_user(%{
        "email" => "checks-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    %{project: project, user: user}
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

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

  defp titles(uuid), do: uuid |> Checks.list() |> Enum.map(&{&1.phase, &1.title})

  defp as_items(uuid),
    do:
      for(x <- Checks.list(uuid), do: %{"uuid" => x.uuid, "phase" => x.phase, "title" => x.title})

  # A done task whose conditions were not ticked — a state the data can hold
  # (the conditions were added, or the order switched on, after it closed)
  # but no longer a move `update_assignment_status/3` allows: written as it
  # stands.
  defp done!(a) do
    {1, _} =
      Repo.update_all(
        from(x in Assignment, where: x.uuid == ^a.uuid),
        set: [
          status: "done",
          progress_pct: 100,
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        ]
      )

    Projects.get_assignment(a.uuid)
  end

  describe "list/1 and list_many/1" do
    test "before it starts first, then before it is closed, each in its order", %{project: p} do
      a =
        row!(p, [
          c("finish", "Paid"),
          c("start", "Measured"),
          c("finish", "Signed"),
          c("start", "Keys")
        ])

      assert titles(a.uuid) == [
               {"start", "Measured"},
               {"start", "Keys"},
               {"finish", "Paid"},
               {"finish", "Signed"}
             ]

      assert Enum.map(Checks.list(a.uuid), & &1.position) == [0, 1, 0, 1]
    end

    test "list_many/1 answers one map for many tasks, without the tasks that have none", %{
      project: p
    } do
      a = row!(p, [c("start", "One")])
      b = row!(p, [c("finish", "Two"), c("start", "Three")])
      none = row!(p, [])

      many = Checks.list_many([a.uuid, b.uuid, none.uuid])
      assert Map.keys(many) |> Enum.sort() == Enum.sort([a.uuid, b.uuid])
      assert Enum.map(many[b.uuid], & &1.title) == ["Three", "Two"]
      assert Checks.list_many([]) == %{}
    end

    test "any?/1", %{project: p} do
      assert Checks.any?(row!(p, [c("start", "x")]).uuid)
      refute Checks.any?(row!(p, []).uuid)
    end
  end

  describe "pending?/1 and pending/1" do
    test "the unticked conditions of a project's tasks, by task, in their order", %{project: p} do
      a = row!(p, [c("finish", "Paid"), c("start", "Measured")])
      b = row!(p, [c("start", "Keys")])
      none = row!(p, [])

      assert Checks.pending?(p.uuid)
      pending = Checks.pending(p.uuid)
      assert Map.keys(pending) |> Enum.sort() == Enum.sort([a.uuid, b.uuid])
      refute Map.has_key?(pending, none.uuid)
      assert Enum.map(pending[a.uuid], & &1.title) == ["Measured", "Paid"]
    end

    test "a ticked one drops out, and with none left there is nothing pending", %{project: p} do
      a = row!(p, [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid)

      refute Checks.pending?(p.uuid)
      assert Checks.pending(p.uuid) == %{}
    end

    test "another project's conditions are not this one's", %{project: p} do
      other = fixture_project()
      row!(other, [c("start", "Elsewhere")])

      refute Checks.pending?(p.uuid)
      assert Checks.pending(p.uuid) == %{}
    end
  end

  describe "normalize/1" do
    test "trims the text, takes atom keys, and forgets a uuid it has seen" do
      id = Ecto.UUID.generate()

      assert {:ok,
              [
                %{uuid: ^id, phase: "start", title: "A"},
                %{uuid: nil, phase: "finish", title: "B"}
              ]} =
               Checks.normalize([
                 %{uuid: id, phase: :start, title: "  A "},
                 %{"uuid" => id, "phase" => "finish", "title" => "B"}
               ])

      assert {:ok, [%{uuid: nil}]} =
               Checks.normalize([%{"uuid" => "not a uuid", "phase" => "start", "title" => "A"}])
    end

    test "refuses what is not a condition" do
      assert Checks.normalize([c("middle", "A")]) == {:error, :invalid}
      assert Checks.normalize([c("start", "")]) == {:error, :invalid}
      assert Checks.normalize([c("start", "   ")]) == {:error, :invalid}
      assert Checks.normalize([c("start", String.duplicate("x", 201))]) == {:error, :invalid}
      assert Checks.normalize([%{"phase" => "start", "title" => 5}]) == {:error, :invalid}
      assert Checks.normalize(["start"]) == {:error, :invalid}
      assert Checks.normalize(:nope) == {:error, :invalid}
      assert {:ok, [_]} = Checks.normalize([c("start", String.duplicate("x", 200))])
    end

    test "the limit is twenty" do
      twenty = for n <- 1..20, do: c("start", "C#{n}")
      assert {:ok, list} = Checks.normalize(twenty)
      assert length(list) == 20
      assert Checks.normalize(twenty ++ [c("finish", "one more")]) == {:error, :limit}
      assert Checks.limit() == 20
    end
  end

  describe "tick/2 and untick/2" do
    test "write who and when, and log it once, for nobody", %{project: p, user: user} do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)

      assert {:ok, ticked} =
               Checks.tick(check.uuid, assignment_uuid: a.uuid, actor_uuid: user.uuid)

      assert ticked.checked_by_uuid == user.uuid
      assert %DateTime{} = ticked.checked_at
      assert [%{checked_by_uuid: by}] = Checks.list(a.uuid)
      assert by == user.uuid

      row =
        assert_activity_logged("projects.check_ticked",
          resource_uuid: a.uuid,
          actor_uuid: user.uuid,
          metadata_has: %{"title" => "Measured", "phase" => "start", "project_uuid" => p.uuid}
        )

      assert row.resource_type == "assignment"
      assert row.target_uuid == nil
    end

    test "an API key is written as the key, not as a person", %{project: p} do
      a = row!(p, [c("finish", "Paid")])
      [check] = Checks.list(a.uuid)
      key = Ecto.UUID.generate()

      assert {:ok, t} = Checks.tick(check.uuid, assignment_uuid: a.uuid, key_uuid: key)
      assert t.checked_by_key_uuid == key
      assert t.checked_by_uuid == nil

      assert_activity_logged("projects.check_ticked",
        metadata_has: %{"via" => "api", "api_key" => key}
      )
    end

    test "ticking a ticked condition changes nothing and logs nothing", %{project: p, user: user} do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)
      {:ok, first} = Checks.tick(check.uuid, assignment_uuid: a.uuid, actor_uuid: user.uuid)

      assert {:ok, again} = Checks.tick(check.uuid, assignment_uuid: a.uuid)
      assert again.checked_at == first.checked_at
      assert again.checked_by_uuid == user.uuid

      assert_activity_logged("projects.check_ticked", resource_uuid: a.uuid)
    end

    test "untick clears who and when, logs it, and an unticked one is left alone", %{
      project: p,
      user: user
    } do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)

      assert {:ok, %{checked_at: nil}} = Checks.untick(check.uuid, assignment_uuid: a.uuid)
      refute_activity_logged("projects.check_unticked")

      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid, actor_uuid: user.uuid)

      assert {:ok, %{checked_at: nil, checked_by_uuid: nil, checked_by_key_uuid: nil}} =
               Checks.untick(check.uuid, assignment_uuid: a.uuid, actor_uuid: user.uuid)

      assert [%{checked_at: nil}] = Checks.list(a.uuid)
      assert_activity_logged("projects.check_unticked", resource_uuid: a.uuid)
    end

    test "the history line names the task, so a deleted task still reads", %{project: p} do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)

      row = assert_activity_logged("projects.check_ticked")
      assert is_binary(row.metadata["task"]) and row.metadata["task"] != ""
    end

    test "assignment_uuid is required", %{project: p} do
      a = row!(p, [c("start", "x")])
      [check] = Checks.list(a.uuid)
      assert_raise KeyError, fn -> Checks.tick(check.uuid, []) end
    end

    test "a forged uuid is not found, without a crash", %{project: p} do
      a = row!(p, [c("start", "x")])
      [check] = Checks.list(a.uuid)

      assert {:error, :not_found} = Checks.tick("nope", assignment_uuid: a.uuid)
      assert {:error, :not_found} = Checks.tick(check.uuid, assignment_uuid: "nope")
      assert {:error, :not_found} = Checks.tick(nil, assignment_uuid: a.uuid)
      assert {:error, :not_found} = Checks.untick(Ecto.UUID.generate(), assignment_uuid: a.uuid)
      assert [%{checked_at: nil}] = Checks.list(a.uuid)
    end

    test "another task's condition is stale on this one, and nothing is written", %{project: p} do
      mine = row!(p, [c("start", "Mine")])
      other = row!(p, [c("start", "Other")])
      [theirs] = Checks.list(other.uuid)

      assert {:error, :stale} = Checks.tick(theirs.uuid, assignment_uuid: mine.uuid)
      assert [%{checked_at: nil}] = Checks.list(other.uuid)
      refute_activity_logged("projects.check_ticked")
    end

    test "a task that sits in another project than the one the caller read is stale", %{
      project: p
    } do
      a = row!(p, [c("start", "x")])
      [check] = Checks.list(a.uuid)
      elsewhere = fixture_project()

      assert {:error, :stale} =
               Checks.tick_seen(check.uuid, a.uuid, elsewhere.uuid, :tick, [])

      assert [%{checked_at: nil}] = Checks.list(a.uuid)
    end

    test "a template's condition cannot be ticked, its list can be edited", %{} do
      template = fixture_template()
      a = row!(template, [c("start", "x")])
      [check] = Checks.list(a.uuid)

      assert {:error, :template} = Checks.tick(check.uuid, assignment_uuid: a.uuid)

      assert {:ok, [_ | _]} =
               Checks.replace(a, [%{"uuid" => check.uuid, "phase" => "start", "title" => "y"}])
    end

    test "a done task's conditions cannot be ticked or unticked", %{project: p} do
      a = row!(p, [c("start", "One"), c("finish", "Two")])
      [one, two] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(one.uuid, assignment_uuid: a.uuid)
      done!(a)

      assert {:error, :closed} = Checks.tick(two.uuid, assignment_uuid: a.uuid)
      assert {:error, :closed} = Checks.untick(one.uuid, assignment_uuid: a.uuid)
      assert [%{checked_at: %DateTime{}}, %{checked_at: nil}] = Checks.list(a.uuid)
    end

    test "a task under a done task is closed even when it is not done itself", %{project: p} do
      parent = row!(p, [])
      child = row!(p, [c("start", "Inner")])
      {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)
      [check] = Checks.list(child.uuid)

      # Set the parent's status without the settling that follows a done.
      Repo.update_all(
        from(x in Assignment, where: x.uuid == ^parent.uuid),
        set: [status: "done"]
      )

      Repo.update_all(
        from(x in Assignment, where: x.uuid == ^child.uuid),
        set: [status: "todo"]
      )

      assert {:error, :closed} = Checks.tick(check.uuid, assignment_uuid: child.uuid)
    end

    test "two ticks of different conditions of one task both land", %{project: p, user: user} do
      a = row!(p, [c("start", "One"), c("start", "Two")])
      [one, two] = Checks.list(a.uuid)

      results =
        [one, two]
        |> Enum.map(fn check ->
          Task.async(fn ->
            Checks.tick(check.uuid, assignment_uuid: a.uuid, actor_uuid: user.uuid)
          end)
        end)
        |> Task.await_many(10_000)

      assert [{:ok, _}, {:ok, _}] = results
      assert Enum.all?(Checks.list(a.uuid), &(&1.checked_by_uuid == user.uuid))
    end
  end

  describe "replace/3" do
    test "adds, renames (the tick stays), moves between phases and removes", %{project: p} do
      a = row!(p, [c("start", "Measured"), c("start", "Keys"), c("finish", "Paid")])
      [measured, keys, paid] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(measured.uuid, assignment_uuid: a.uuid)

      wanted = [
        %{"uuid" => measured.uuid, "phase" => "start", "title" => "Measured twice"},
        %{"uuid" => paid.uuid, "phase" => "start", "title" => "Paid"},
        %{"phase" => "finish", "title" => "Signed"}
      ]

      assert {:ok, changes} = Checks.replace(a, wanted)

      assert titles(a.uuid) == [
               {"start", "Measured twice"},
               {"start", "Paid"},
               {"finish", "Signed"}
             ]

      [still, moved, _new] = Checks.list(a.uuid)
      assert still.uuid == measured.uuid and still.checked_at != nil
      assert moved.uuid == paid.uuid
      assert Enum.sort(Enum.map(Checks.list(a.uuid), & &1.position)) == [0, 0, 1]
      refute Enum.any?(Checks.list(a.uuid), &(&1.uuid == keys.uuid))

      ops = changes |> Enum.map(& &1["op"]) |> Enum.sort()
      assert ops == ["added", "removed", "renamed"]
      assert %{"title" => "Keys"} = Enum.find(changes, &(&1["op"] == "removed"))

      assert %{"from" => "Measured", "title" => "Measured twice"} =
               Enum.find(changes, &(&1["op"] == "renamed"))
    end

    test "a new order is a change, said once", %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "B"), c("start", "C")])
      [x, y, z] = Checks.list(a.uuid)

      wanted = for k <- [z, x, y], do: %{"uuid" => k.uuid, "phase" => "start", "title" => k.title}
      assert {:ok, [%{"op" => "reordered"}]} = Checks.replace(a, wanted)
      assert titles(a.uuid) == [{"start", "C"}, {"start", "A"}, {"start", "B"}]
    end

    test "a form that did not see one condition leaves it in its slot: no false reorder", %{
      project: p
    } do
      a = row!(p, [c("start", "A"), c("start", "C"), c("start", "D")])
      [ka, kc, kd] = Checks.list(a.uuid)

      # The form was drawn as [A, D]; C came after, from someone else.
      sent = for k <- [ka, kd], do: %{"uuid" => k.uuid, "phase" => "start", "title" => k.title}
      known = [ka.uuid, kd.uuid]

      assert Checks.unchanged?(a.uuid, sent, known: known)
      assert {:ok, []} = Checks.replace(a, sent, known: known)
      assert titles(a.uuid) == [{"start", "A"}, {"start", "C"}, {"start", "D"}]
      assert Enum.map(Checks.list(a.uuid), & &1.uuid) == [ka.uuid, kc.uuid, kd.uuid]
    end

    test "a condition deleted since the form opened is not brought back", %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "B")])
      [ka, kb] = Checks.list(a.uuid)
      known = [ka.uuid, kb.uuid]
      as_item = &%{"uuid" => &1.uuid, "phase" => "start", "title" => &1.title}

      assert {:ok, _} = Checks.replace(a, [as_item.(kb)], known: known)

      # The other form still lists both, and touched neither.
      sent = Enum.map([ka, kb], as_item)
      assert Checks.unchanged?(a.uuid, sent, known: known)
      assert {:ok, []} = Checks.replace(a, sent, known: known)
      assert titles(a.uuid) == [{"start", "B"}]

      # A line of its own is still added.
      assert {:ok, _} = Checks.replace(a, sent ++ [c("start", "New")], known: known)
      assert titles(a.uuid) == [{"start", "B"}, {"start", "New"}]
    end

    test "the same on a done task is not :closed", %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "C"), c("start", "D")])
      [ka, _kc, kd] = Checks.list(a.uuid)
      done!(a)

      sent = for k <- [ka, kd], do: %{"uuid" => k.uuid, "phase" => "start", "title" => k.title}

      assert {:ok, []} =
               Checks.replace(Projects.get_assignment(a.uuid), sent, known: [ka.uuid, kd.uuid])

      # Without `known` the same list is a removal of C, and a done task keeps its list.
      assert {:error, :closed} = Checks.replace(Projects.get_assignment(a.uuid), sent)
    end

    test "a real reorder of what the form saw is still one, the unseen condition goes last",
         %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "C"), c("start", "D")])
      [ka, kc, kd] = Checks.list(a.uuid)

      sent = for k <- [kd, ka], do: %{"uuid" => k.uuid, "phase" => "start", "title" => k.title}
      assert {:ok, [%{"op" => "reordered"}]} = Checks.replace(a, sent, known: [ka.uuid, kd.uuid])

      assert Enum.map(Checks.list(a.uuid), & &1.uuid) == [kd.uuid, ka.uuid, kc.uuid]
    end

    test "a save that changes something puts the unseen ones at the end of their phase", %{
      project: p
    } do
      a = row!(p, [c("start", "A"), c("start", "C"), c("start", "D"), c("finish", "F")])
      [ka, _kc, kd, kf] = Checks.list(a.uuid)

      sent = [
        %{"uuid" => ka.uuid, "phase" => "start", "title" => "A2"},
        %{"uuid" => kd.uuid, "phase" => "start", "title" => "D"}
      ]

      assert {:ok, [%{"op" => "renamed"}]} =
               Checks.replace(a, sent, known: [ka.uuid, kd.uuid])

      assert titles(a.uuid) == [
               {"start", "A2"},
               {"start", "D"},
               {"start", "C"},
               {"finish", "F"}
             ]
    end

    test "taking one out is not a reorder of the rest", %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "B"), c("start", "C")])
      [x, _y, z] = Checks.list(a.uuid)
      wanted = for k <- [x, z], do: %{"uuid" => k.uuid, "phase" => "start", "title" => k.title}

      assert {:ok, [%{"op" => "removed", "title" => "B"}]} = Checks.replace(a, wanted)
      assert titles(a.uuid) == [{"start", "A"}, {"start", "C"}]
    end

    test "the same list is :ok with nothing written, even on a done task", %{project: p} do
      a = row!(p, [c("start", "A"), c("finish", "B")])
      done!(a)
      before = Checks.list(a.uuid)

      assert {:ok, []} = Checks.replace(a, as_items(a.uuid))
      assert Checks.list(a.uuid) == before
      assert Checks.unchanged?(a.uuid, as_items(a.uuid))
      refute Checks.unchanged?(a.uuid, [])
      refute Checks.unchanged?(a.uuid, [c("middle", "x")])
    end

    test "a different list on a done task, or under a done task, is :closed", %{project: p} do
      a = row!(p, [c("start", "A")])
      done!(a)
      assert {:error, :closed} = Checks.replace(a, [c("start", "A"), c("start", "B")])
      assert titles(a.uuid) == [{"start", "A"}]

      parent = row!(p, [])
      child = row!(p, [c("start", "Inner")])
      {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)

      Repo.update_all(
        from(x in Assignment, where: x.uuid == ^parent.uuid),
        set: [status: "done"]
      )

      assert {:error, :closed} = Checks.replace(child, [])
    end

    test "the closed state is the row under the lock, not the caller's struct", %{project: p} do
      a = row!(p, [c("start", "A")])
      stale = Projects.get_assignment(a.uuid)
      done!(a)

      assert stale.status == "todo"
      assert {:error, :closed} = Checks.replace(stale, [])
    end

    test "more than twenty is :limit, twenty is fine, nothing half written", %{project: p} do
      a = row!(p, [c("start", "A")])
      twenty = for n <- 1..20, do: c("start", "C#{n}")

      assert {:error, :limit} = Checks.replace(a, twenty ++ [c("finish", "x")])
      assert titles(a.uuid) == [{"start", "A"}]
      assert {:ok, _} = Checks.replace(a, twenty)
      assert length(Checks.list(a.uuid)) == 20
    end

    test "a sub-project's row holds none", %{project: p} do
      {:ok, %{assignment: link}} = Projects.create_subproject(p.uuid, %{"name" => "Block"})

      assert {:error, :not_a_task} = Checks.replace(link, [c("start", "x")])
      assert {:ok, []} = Checks.replace(link, [])
    end

    test "a uuid of another task's condition is just a new condition", %{project: p} do
      mine = row!(p, [c("start", "Mine")])
      other = row!(p, [c("start", "Other")])
      [theirs] = Checks.list(other.uuid)

      assert {:ok, _} =
               Checks.replace(mine, [
                 %{"uuid" => theirs.uuid, "phase" => "start", "title" => "Stolen"}
               ])

      assert titles(mine.uuid) == [{"start", "Stolen"}]
      assert [%{uuid: uuid, title: "Other"}] = Checks.list(other.uuid)
      assert uuid == theirs.uuid
    end

    test "an invalid list is refused whole", %{project: p} do
      a = row!(p, [c("start", "A")])
      assert {:error, :invalid} = Checks.replace(a, [c("start", "B"), c("nowhere", "C")])
      assert titles(a.uuid) == [{"start", "A"}]
    end
  end

  describe "log_changes/2" do
    test "writes one line with what changed; nothing changed, no line", %{project: p, user: user} do
      a = row!(p, [c("start", "A")])
      assert :ok = Checks.log_changes([], assignment: a, actor_uuid: user.uuid)
      refute_activity_logged("projects.checks_changed")

      {:ok, changes} = Checks.replace(a, as_items(a.uuid) ++ [c("finish", "B")])
      assert :ok = Checks.log_changes(changes, assignment: a, actor_uuid: user.uuid)

      row =
        assert_activity_logged("projects.checks_changed",
          resource_uuid: a.uuid,
          actor_uuid: user.uuid,
          metadata_has: %{"project_uuid" => p.uuid}
        )

      assert [%{"op" => "added", "title" => "B", "phase" => "finish"}] =
               Enum.filter(row.metadata["checks"], &(&1["op"] == "added"))
    end
  end

  describe "replace/3: a move, a stale form, a vanished row" do
    test "a move to the other phase drops the tick; a rename inside the phase keeps it", %{
      project: p
    } do
      a = row!(p, [c("start", "Measured"), c("finish", "Paid")])
      [measured, paid] = Checks.list(a.uuid)

      {:ok, _} =
        Checks.tick(measured.uuid, assignment_uuid: a.uuid, key_uuid: Ecto.UUID.generate())

      {:ok, _} = Checks.tick(paid.uuid, assignment_uuid: a.uuid)

      {:ok, _} =
        Checks.replace(a, [
          %{"uuid" => measured.uuid, "phase" => "finish", "title" => "Measured"},
          %{"uuid" => paid.uuid, "phase" => "finish", "title" => "Paid in full"}
        ])

      by_uuid = Map.new(Checks.list(a.uuid), &{&1.uuid, &1})

      assert %{phase: "finish", checked_at: nil, checked_by_uuid: nil, checked_by_key_uuid: nil} =
               by_uuid[measured.uuid]

      assert %{title: "Paid in full", checked_at: %DateTime{}} = by_uuid[paid.uuid]
    end

    test "a form that did not see a condition does not delete it", %{project: p} do
      a = row!(p, [c("start", "A"), c("finish", "B")])
      [a_check, b_check] = Checks.list(a.uuid)

      # Somebody else adds C after the form was opened with [A, B].
      {:ok, _} = Checks.replace(a, as_items(a.uuid) ++ [c("start", "C")])
      [_, c_check, _] = Checks.list(a.uuid)
      assert c_check.title == "C"

      # The form drops B and renames A. C is not its to remove.
      assert {:ok, changes} =
               Checks.replace(
                 a,
                 [%{"uuid" => a_check.uuid, "phase" => "start", "title" => "A2"}],
                 known: [a_check.uuid, b_check.uuid]
               )

      assert titles(a.uuid) == [{"start", "A2"}, {"start", "C"}]
      assert Enum.sort(Enum.map(changes, & &1["op"])) == ["removed", "renamed"]
    end

    test "without `known` the list sent is the whole list, as before", %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "B")])
      [a_check, _] = Checks.list(a.uuid)

      assert {:ok, [%{"op" => "removed", "title" => "B"}]} =
               Checks.replace(a, [%{"uuid" => a_check.uuid, "phase" => "start", "title" => "A"}])

      assert titles(a.uuid) == [{"start", "A"}]
    end

    test "`known` that saw nothing deletes nothing; the unseen ones keep the twenty limit", %{
      project: p
    } do
      a = row!(p, [c("start", "A")])
      assert {:ok, []} = Checks.replace(a, [], known: [])
      assert titles(a.uuid) == [{"start", "A"}]

      full = row!(p, for(n <- 1..20, do: c("start", "C#{n}")))

      assert {:error, :limit} =
               Checks.replace(full, [c("finish", "One more")], known: [])
    end

    test "unchanged?/3 takes `known` into account", %{project: p} do
      a = row!(p, [c("start", "A"), c("start", "B")])
      [a_check, _b] = Checks.list(a.uuid)
      sent = [%{"uuid" => a_check.uuid, "phase" => "start", "title" => "A"}]

      refute Checks.unchanged?(a.uuid, sent)
      assert Checks.unchanged?(a.uuid, sent, known: [a_check.uuid])
    end

    test "a row that is gone is :not_found, not :closed", %{project: p} do
      a = row!(p, [c("start", "A")])
      {:ok, _} = Projects.delete_assignment(Projects.get_assignment(a.uuid))
      assert {:error, :not_found} = Checks.replace(a, [c("start", "B")])
    end
  end

  describe "the pages are told" do
    setup %{project: p} do
      PhoenixKitProjects.PubSub.subscribe(PhoenixKitProjects.PubSub.topic_project(p.uuid))
      :ok
    end

    test "a tick and an untick say :assignment_updated, once each, and a no-op says nothing", %{
      project: p
    } do
      a = row!(p, [c("start", "A")])
      [check] = Checks.list(a.uuid)
      flush_events()

      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)
      assert_receive {:projects, :assignment_updated, %{uuid: uuid, project_uuid: project}}
      assert {uuid, project} == {a.uuid, p.uuid}
      refute_receive {:projects, :assignment_updated, _}, 50

      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)
      refute_receive {:projects, :assignment_updated, _}, 50

      {:ok, _} = Checks.untick(check.uuid, assignment_uuid: a.uuid)
      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}
    end

    test "a refused tick says nothing", %{project: p} do
      a = row!(p, [c("start", "A")])
      [check] = Checks.list(a.uuid)
      done!(a)
      flush_events()

      assert {:error, :closed} = Checks.tick(check.uuid, assignment_uuid: a.uuid)
      refute_receive {:projects, :assignment_updated, _}, 50
    end

    test "log_changes says it once the list is written, unless the caller does", %{project: p} do
      a = row!(p, [c("start", "A")])
      {:ok, changes} = Checks.replace(a, as_items(a.uuid) ++ [c("finish", "B")])
      flush_events()

      :ok = Checks.log_changes(changes, assignment: a, broadcast: false)
      refute_receive {:projects, :assignment_updated, _}, 50

      :ok = Checks.log_changes(changes, assignment: a)
      assert_receive {:projects, :assignment_updated, %{uuid: uuid}}
      assert uuid == a.uuid

      :ok = Checks.log_changes([], assignment: a)
      refute_receive {:projects, :assignment_updated, _}, 50
    end

    defp flush_events do
      receive do
        {:projects, _, _} -> flush_events()
      after
        20 -> :ok
      end
    end
  end

  describe "a row moved by a conversion" do
    test "a tick that read the project before the move is stale; one read after goes through", %{
      project: p
    } do
      parent = row!(p, [])
      sub = row!(p, [c("start", "Measured")])
      {:ok, _} = Outline.move(Projects.get_assignment(sub.uuid), parent.uuid, :last)
      [check] = Checks.list(sub.uuid)

      # The caller read the condition's project before the conversion.
      assert {:ok, _} =
               PhoenixKitProjects.TaskConversion.to_subproject(
                 Projects.get_assignment(parent.uuid)
               )

      moved = Projects.get_assignment(sub.uuid)
      assert moved.project_uuid != p.uuid

      assert {:error, :stale} = Checks.tick_seen(check.uuid, sub.uuid, p.uuid, :tick, [])
      assert [%{checked_at: nil}] = Checks.list(sub.uuid)
      refute_activity_logged("projects.check_ticked")

      assert {:ok, %{checked_at: %DateTime{}}} =
               Checks.tick(check.uuid, assignment_uuid: sub.uuid)
    end
  end

  describe "the history lines" do
    test "a tick is in the project's story, on its task, and the edit of a list too", %{
      project: p,
      user: user
    } do
      a = row!(p, [c("start", "Measured")])
      [check] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid, actor_uuid: user.uuid)
      {:ok, changes} = Checks.replace(a, as_items(a.uuid) ++ [c("finish", "Paid")])
      :ok = Checks.log_changes(changes, assignment: a, actor_uuid: user.uuid)

      %{entries: entries} = PhoenixKitProjects.History.list(p)
      by_action = Map.new(entries, &{&1.action, &1})

      assert %{task: %{uuid: uuid}, meta: %{"title" => "Measured"}} =
               by_action["projects.check_ticked"]

      assert uuid == a.uuid
      assert %{task: %{uuid: ^uuid}} = by_action["projects.checks_changed"]
    end

    test "the new actions are part of a project's lasting history" do
      for action <-
            ~w(projects.check_ticked projects.check_unticked projects.checks_changed projects.block_inserted) do
        assert Activity.history?(action), action
      end
    end
  end

  describe "the schema" do
    test "a row reads back its phase, text, place and tick", %{project: p} do
      a = row!(p, [c("start", "A")])

      assert [%AssignmentCheck{phase: "start", title: "A", position: 0, checked_at: nil}] =
               Checks.list(a.uuid)
    end
  end

  describe "what a screen asks of the list" do
    test "names: who ticked, in one read; a key's tick and nobody are not names", ctx do
      a = row!(ctx.project, [c("start", "A"), c("start", "B"), c("finish", "C")])
      [one, two, three] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(one.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)
      {:ok, _} = Checks.tick(two.uuid, assignment_uuid: a.uuid, key_uuid: Ecto.UUID.generate())

      {names, reads} =
        PhoenixKitProjects.QueryCounter.count(fn -> Checks.names(Checks.list(a.uuid)) end)

      assert Map.keys(names) == [ctx.user.uuid]
      assert is_binary(names[ctx.user.uuid])
      assert three.checked_at == nil
      # The list, then the people: not one read per tick.
      assert reads == 2
      assert Checks.names([]) == %{}
    end

    test "closed?: a done task, and a task under one, are closed; an open one is not", ctx do
      parent = row!(ctx.project, [])
      child = row!(ctx.project, [])
      {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)

      refute Checks.closed?(Projects.get_assignment(child.uuid))

      {:ok, _} = Projects.update_assignment_status(parent, %{"status" => "done"})
      assert Checks.closed?(Projects.get_assignment(parent.uuid))
      assert Checks.closed?(Projects.get_assignment(child.uuid))
    end

    test "closed_uuids: the same answer for a whole page, with no read", ctx do
      parent = row!(ctx.project, [])
      child = row!(ctx.project, [])
      other = row!(ctx.project, [])
      {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)
      {:ok, _} = Projects.update_assignment_status(parent, %{"status" => "done"})
      rows = Projects.list_assignments(ctx.project.uuid)

      {closed, reads} =
        PhoenixKitProjects.QueryCounter.count(fn -> Checks.closed_uuids(rows) end)

      assert closed == MapSet.new([parent.uuid, child.uuid])
      refute MapSet.member?(closed, other.uuid)
      assert reads == 0
    end
  end
end
