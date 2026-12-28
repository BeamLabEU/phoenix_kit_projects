defmodule PhoenixKitProjects.Integration.SystemChecksRefreshTest do
  @moduledoc """
  `SystemChecks.refresh/2` and `data_changed/1` against a fake application
  (`Test.FakeCheckProvider`): what is asked, what is written, and that the
  caller never fails.
  """

  use PhoenixKitProjects.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitProjects.{CheckCatalog, Checks, Projects, QueryCounter, SystemChecks}
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck}
  alias PhoenixKitProjects.Test.FakeCheckProvider

  setup do
    FakeCheckProvider.install()

    project = fixture_project()
    {:ok, _} = Projects.start_project(project)
    %{project: project}
  end

  defp item(mode, params),
    do: %{
      "phase" => "start",
      "title" => "x",
      "mode" => mode,
      "check_key" => "host.paid",
      "params" => params
    }

  defp row!(project, items) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "T #{System.unique_integer([:positive])}", "ad_hoc" => true},
        %{"status" => "todo"},
        checks: items,
        system_rights?: true
      )

    a
  end

  defp cond!(project, mode, params \\ %{"percent" => 50}) do
    a = row!(project, [item(mode, params)])
    {a, hd(Checks.list(a.uuid))}
  end

  defp reload(check), do: Repo.get!(AssignmentCheck, check.uuid)

  defp update!(check, set) do
    Repo.update_all(from(c in AssignmentCheck, where: c.uuid == ^check.uuid), set: set)
    reload(check)
  end

  defp refresh(p, opts \\ []), do: SystemChecks.refresh([p.uuid], opts)

  describe "the answers" do
    test "a yes ticks it as the system's, with its history; a no takes it back with the code",
         %{project: p} do
      {a, check} = cond!(p, "system_or_manual")
      assert {:ok, %{ticks: [uuid], failed: []}} = refresh(p)
      assert uuid == a.uuid
      assert %{checked_by_system: true, checked_at: %DateTime{}} = reload(check)
      assert %DateTime{} = reload(check).system_asked_at

      assert_activity_logged("projects.check_ticked",
        resource_uuid: a.uuid,
        metadata_has: %{"via" => "system"}
      )

      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      assert {:ok, %{ticks: [^uuid]}} = refresh(p)
      assert %{checked_at: nil, checked_by_system: false, system_hint: "awaiting"} = reload(check)
    end

    test "a system condition holding a person's tick is asked and rewritten; system_or_manual's is not asked",
         %{project: p} do
      {a1, c1} = cond!(p, "system")
      {_a2, c2} = cond!(p, "system_or_manual")
      by = Ecto.UUID.generate()
      update!(c1, checked_at: ~U[2026-12-21 10:00:00Z], checked_by_uuid: by)
      update!(c2, checked_at: ~U[2026-12-21 10:00:00Z], checked_by_uuid: by)

      assert {:ok, %{ticks: [uuid]}} = refresh(p)
      assert uuid == a1.uuid
      assert %{checked_by_system: true, checked_by_uuid: nil} = reload(c1)
      assert %{checked_by_system: false, checked_by_uuid: ^by} = reload(c2)
      assert_receive {:asked, [%{} = q]}
      refute Map.has_key?(q, :members)
    end

    test "conditions with the same check, params and root are one question; another params, another",
         %{project: p} do
      {_a1, c1} = cond!(p, "system")
      {_a2, c2} = cond!(p, "system")
      {_a3, c3} = cond!(p, "system", %{"percent" => 70})

      assert {:ok, %{ticks: ticks}} = refresh(p)
      assert length(ticks) == 3
      assert_receive {:asked, questions}
      assert length(questions) == 2
      assert Enum.sort(Enum.map(questions, & &1.params["percent"])) == [50, 70]
      assert Enum.all?(questions, &(&1.root_project_uuid == p.uuid and &1.key == "host.paid"))
      assert Enum.all?([c1, c2, c3], &reload(&1).checked_by_system)
    end

    test "the root is the top of the chain, not the sub-project", %{project: p} do
      {:ok, %{child_project: child}} = Projects.create_subproject(p.uuid, %{"name" => "Child"})
      {_a, check} = cond!(child, "system")

      assert {:ok, %{ticks: [_]}} = SystemChecks.refresh([child.uuid])
      assert_receive {:asked, [%{root_project_uuid: root, project_uuid: proj}]}
      assert {root, proj} == {p.uuid, child.uuid}
      assert reload(check).checked_by_system
    end
  end

  describe "a host that does not answer is no answer, and the caller lives" do
    setup %{project: p} do
      {a, check} = cond!(p, "system")
      update!(check, checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true)
      %{a: a, check: check}
    end

    test "late", %{project: p, check: check} do
      FakeCheckProvider.set_fun(fn _q ->
        Process.sleep(3_500)
        %{}
      end)

      capture_log(fn ->
        assert {:ok, %{ticks: [], hints: [_], failed: []}} = refresh(p)
      end)

      assert %{checked_by_system: true, system_hint: "host_unavailable"} = reload(check)
    end

    test "raises, exits, a wrong shape, a ref missing", %{project: p, check: check} do
      for fun <- [
            fn _q -> raise "down" end,
            fn _q -> exit(:gone) end,
            fn _q -> :nope end,
            fn _q -> [1, 2] end,
            fn _q -> %{} end,
            fn q -> Map.new(q, &{&1.ref, {:error, :nope}}) end,
            fn q -> Map.new(q, &{&1.ref, :maybe}) end,
            fn q -> Map.new(q, &{&1.ref, {:ok, false, "Not A Code!"}}) end
          ] do
        update!(check, system_hint: nil)
        FakeCheckProvider.set_fun(fun)

        capture_log(fn ->
          assert {:ok, %{ticks: [], failed: []}} = refresh(p)
        end)

        assert %{checked_by_system: true, system_hint: "host_unavailable"} = reload(check)
      end
    end

    test "the supervisor of the questions is not running", %{project: p, check: check} do
      :ok =
        Supervisor.terminate_child(
          PhoenixKitProjects.TestChildren,
          PhoenixKitProjects.AskSupervisor
        )

      try do
        capture_log(fn -> assert {:ok, %{ticks: []}} = refresh(p) end)
        assert %{checked_by_system: true, system_hint: "host_unavailable"} = reload(check)
      after
        {:ok, _} =
          Supervisor.restart_child(
            PhoenixKitProjects.TestChildren,
            PhoenixKitProjects.AskSupervisor
          )
      end
    end
  end

  # Found under its name and gone when it is asked for a task.
  defp stop_when_called(name) do
    test = self()

    spawn(fn ->
      Process.register(self(), name)
      send(test, :registered)

      receive do
        _call -> :ok
      end
    end)

    assert_receive :registered
  end

  describe "the supervisor of the questions stops" do
    setup %{project: p} do
      {a, check} = cond!(p, "system")
      update!(check, checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true)

      on_exit(fn ->
        Supervisor.restart_child(
          PhoenixKitProjects.TestChildren,
          PhoenixKitProjects.AskSupervisor
        )
      end)

      %{a: a, check: check}
    end

    test "between the look and the question: no answer, the caller lives", ctx do
      :ok =
        Supervisor.terminate_child(
          PhoenixKitProjects.TestChildren,
          PhoenixKitProjects.AskSupervisor
        )

      stop_when_called(PhoenixKitProjects.AskSupervisor)

      capture_log(fn -> assert {:ok, %{ticks: []}} = refresh(ctx.project) end)
      assert %{checked_by_system: true, system_hint: "host_unavailable"} = reload(ctx.check)
    end

    test "while the application thinks: the same", ctx do
      FakeCheckProvider.set_fun(fn questions ->
        spawn(fn ->
          Supervisor.terminate_child(
            PhoenixKitProjects.TestChildren,
            PhoenixKitProjects.AskSupervisor
          )
        end)

        receive do
          :never -> FakeCheckProvider.yes(questions)
        end
      end)

      capture_log(fn -> assert {:ok, %{ticks: []}} = refresh(ctx.project) end)
      assert %{checked_by_system: true, system_hint: "host_unavailable"} = reload(ctx.check)
    end
  end

  describe "the catalog" do
    test "an unknown key in a condition is not asked", %{project: p} do
      {_a, check} = cond!(p, "system")
      update!(check, check_key: "host.gone")
      assert {:ok, %{ticks: [], hints: []}} = refresh(p)
      refute_received {:asked, _}
    end

    test "a check that is switched off is not asked", %{project: p} do
      {_a, check} = cond!(p, "system")
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      assert {:ok, %{ticks: []}} = refresh(p)
      refute_received {:asked, _}
      refute reload(check).checked_by_system
    end

    test "a provider that raises is not remembered: the catalog is degraded, the key unavailable, and heals" do
      capture_log(fn ->
        FakeCheckProvider.set_degraded(true)
        catalog = CheckCatalog.refresh()
        assert catalog.degraded?
        assert CheckCatalog.state("host.paid") == :unavailable

        FakeCheckProvider.set_degraded(false)
        # Nothing refreshed it: the failure is kept for a moment only.
        FakeCheckProvider.end_pause()
        refute CheckCatalog.degraded?()
        assert CheckCatalog.state("host.paid") == :enabled
      end)
    end

    test "a key the healthy catalog does not hold is undeclared; a switched-off one is disabled" do
      assert CheckCatalog.state("host.nothing") == :undeclared
      {:ok, _} = CheckCatalog.set_enabled("host.kind", false)
      assert CheckCatalog.state("host.kind") == :disabled
      assert {:error, :unknown_check} = CheckCatalog.set_enabled("host.nothing", true)
    end

    test "a check with no `answer` is dropped" do
      assert CheckCatalog.get("host.broken") == nil
      assert %{key: "host.paid", answer: {_, :answer}} = CheckCatalog.get("host.paid")
    end
  end

  describe "while it is asked" do
    test "params edited during the question: the answer to the old ones is not written",
         %{project: p} do
      test = self()

      FakeCheckProvider.set_fun(fn q ->
        send(test, {:inside, self()})

        receive do
          :go -> FakeCheckProvider.yes(q)
        end
      end)

      {_a, check} = cond!(p, "system")
      task = Task.async(fn -> refresh(p) end)
      assert_receive {:inside, host}
      update!(check, params: %{"percent" => 60})
      send(host, :go)

      assert {:ok, %{ticks: [], hints: []}} = Task.await(task)
      assert %{checked_at: nil, checked_by_system: false} = reload(check)
    end

    test "two answers, the older arriving last: the older is dropped", %{project: p} do
      test = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      FakeCheckProvider.set_fun(fn q ->
        n = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})
        send(test, {:call, n, self()})

        if n == 1 do
          receive do
            :go -> Map.new(q, &{&1.ref, {:ok, false, "stale"}})
          end
        else
          FakeCheckProvider.yes(q)
        end
      end)

      {_a, check} = cond!(p, "system_or_manual")
      first = Task.async(fn -> refresh(p) end)
      assert_receive {:call, 1, host}
      assert {:ok, %{ticks: [_]}} = refresh(p)
      assert reload(check).checked_by_system

      send(host, :go)
      assert {:ok, %{ticks: [], hints: []}} = Task.await(first)
      assert %{checked_by_system: true, system_hint: nil} = reload(check)
    end

    test "a refresh in flight does not stop the next door from asking: max_age 0 asks again",
         %{project: p} do
      {_a, _check} = cond!(p, "system")
      assert {:ok, _} = refresh(p, max_age: 20_000)
      assert_receive {:asked, _}
      # Throttled: not asked again.
      assert {:ok, _} = refresh(p, max_age: 20_000)
      refute_receive {:asked, _}, 50
      # A door: always.
      assert {:ok, _} = refresh(p, max_age: 0)
      assert_receive {:asked, _}
    end
  end

  describe "what is not asked" do
    test "manual, a template, a sub-project's row, a closed task, no enabled check", %{project: p} do
      {_a, c_manual} = cond!(p, "system")
      update!(c_manual, mode: "manual", check_key: nil)

      template = fixture_template()
      {_ta, tc} = cond!(template, "system")

      {done, dc} = cond!(p, "system")
      Repo.update_all(from(x in Assignment, where: x.uuid == ^done.uuid), set: [status: "done"])

      assert {:ok, %{ticks: []}} = SystemChecks.refresh([p.uuid, template.uuid])
      refute_received {:asked, _}
      refute reload(tc).checked_by_system
      refute reload(dc).checked_by_system

      {_b, bc} = cond!(p, "system")
      {:ok, _} = CheckCatalog.set_enabled("host.paid", false)
      assert {:ok, %{ticks: []}} = refresh(p)
      refute_received {:asked, _}
      refute reload(bc).checked_by_system
    end

    test "an archived project, by a signal or a door; asked again once it is restored", %{
      project: p
    } do
      {a, check} = cond!(p, "system")
      {:ok, archived} = Projects.archive_project(p)

      assert {:ok, %{ticks: []}} = refresh(p)
      assert :ok = SystemChecks.before_move(a, "in_progress")
      refute_received {:asked, _}
      assert %{checked_at: nil, system_asked_at: nil} = reload(check)

      {:ok, _} = Projects.unarchive_project(archived)
      assert {:ok, %{ticks: [_]}} = refresh(p)
      assert reload(check).checked_by_system
    end

    test "only and phases narrow the choice", %{project: p} do
      {a1, c1} = cond!(p, "system")
      {_a2, c2} = cond!(p, "system")
      assert {:ok, %{ticks: [uuid]}} = refresh(p, only: [a1.uuid])
      assert uuid == a1.uuid
      assert reload(c1).checked_by_system
      refute reload(c2).checked_by_system

      assert {:ok, %{ticks: []}} = refresh(p, phases: ["finish"])
      refute reload(c2).checked_by_system
    end

    test "no project: nothing is asked" do
      assert {:ok, %{ticks: [], hints: [], failed: []}} = SystemChecks.refresh([])
      refute_received {:asked, _}
    end
  end

  # `Checks.apply_system/2` takes the rows by uuid too: two orders would let a
  # page's question and a person's Done wait for each other.
  test "the conditions are taken for the question in the order of their uuids", %{project: p} do
    for _ <- 1..2, do: cond!(p, "system")

    assert [taken] =
             fn -> refresh(p) end
             |> QueryCounter.statements()
             |> Enum.filter(&(&1 =~ ~r/^UPDATE .*clock_timestamp/s))

    assert taken =~ ~r/ORDER BY \w+\."uuid" FOR NO KEY UPDATE/
  end

  test "the top project of each block is read level by level, not block by block", %{project: p} do
    blocks =
      for n <- 1..3 do
        {:ok, %{child_project: block}} = Projects.create_subproject(p.uuid, %{"name" => "B#{n}"})
        cond!(block, "system")
        block.uuid
      end

    # The reads of who is above, up to the question.
    climbs = fn uuids ->
      fn -> {:ok, _} = SystemChecks.refresh(uuids) end
      |> QueryCounter.statements()
      |> Enum.count(&(&1 =~ ~r/^SELECT .*WHERE \(\w+\."child_project_uuid" = /s))
    end

    FakeCheckProvider.set_fun(fn questions -> Map.new(questions, &{&1.ref, {:error, :down}}) end)

    assert climbs.(Enum.take(blocks, 1)) == climbs.(blocks)
    assert_receive {:asked, _}
    assert_receive {:asked, questions}
    assert Enum.map(questions, & &1.root_project_uuid) == [p.uuid]
  end

  describe "the transaction guard" do
    test "inside a transaction the host is not asked, and it is said", %{project: p} do
      {_a, check} = cond!(p, "system")

      log =
        capture_log(fn ->
          assert {:ok, %{ticks: []}} =
                   Repo.transaction(fn -> refresh(p) end) |> elem(1)

          assert {:error, :in_transaction} =
                   Repo.transaction(fn -> SystemChecks.data_changed(p.uuid) end) |> elem(1)
        end)

      assert log =~ "inside a transaction"
      refute_received {:asked, _}
      refute reload(check).checked_by_system
    end
  end

  describe "data_changed/1" do
    test "re-asks the conditions of the project and its sub-projects, and the stored tick shows it",
         %{project: p} do
      {:ok, %{child_project: child}} = Projects.create_subproject(p.uuid, %{"name" => "Child"})
      {a, check} = cond!(child, "system_or_manual")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(child.uuid))

      assert :ok = SystemChecks.data_changed(p.uuid)
      uuid = a.uuid
      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}, 2_000
      assert %{checked_by_system: true, checked_at: %DateTime{}} = reload(check)

      # Payment withdrawn: the host's next signal takes the tick back.
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      assert :ok = SystemChecks.data_changed([child.uuid])
      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}, 2_000
      assert %{checked_at: nil, system_hint: "awaiting"} = reload(check)
    end

    test "tells the pages of a changed hint too (announce)", %{project: p} do
      FakeCheckProvider.set_fun(FakeCheckProvider.no("awaiting"))
      {a, check} = cond!(p, "system")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(p.uuid))
      assert :ok = SystemChecks.data_changed(p.uuid)
      uuid = a.uuid
      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}, 2_000
      assert reload(check).system_hint == "awaiting"
    end

    test "a stopped supervisor is a warning, not a crash", %{project: p} do
      :ok =
        Supervisor.terminate_child(
          PhoenixKitProjects.TestChildren,
          PhoenixKitProjects.SignalSupervisor
        )

      try do
        log = capture_log(fn -> assert :ok = SystemChecks.data_changed(p.uuid) end)
        assert log =~ "lost"
      after
        {:ok, _} =
          Supervisor.restart_child(
            PhoenixKitProjects.TestChildren,
            PhoenixKitProjects.SignalSupervisor
          )
      end
    end
  end

  describe "the hint's text" do
    test "is the host's, in the viewer's process; a failure or an unknown code is the module's" do
      assert CheckCatalog.hint_text("host.paid", "awaiting") == "Awaiting payment"

      capture_log(fn ->
        assert CheckCatalog.hint_text("host.paid", "boom") == "The check did not confirm"
      end)

      assert CheckCatalog.hint_text("host.paid", "unknown") == "The check did not confirm"
      assert CheckCatalog.hint_text("host.gone", "awaiting") == "The check did not confirm"

      assert CheckCatalog.hint_text(
               "host.paid",
               AssignmentCheck.host_unavailable()
             ) =~
               "not available just now"
    end
  end
end
