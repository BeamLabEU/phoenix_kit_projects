defmodule PhoenixKitProjects.Integration.SystemChecksApplyTest do
  @moduledoc """
  What a person may do with a condition the system answers (tick, take the
  tick back, the one override), and the system's own write of an answer the
  application gave (`Checks.apply_system/2`): under the project's locks,
  skipping what is no longer what was asked, never calling the application.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{Checks, Gate, Projects}
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.AssignmentCheck
  alias PhoenixKitProjects.Test.FakeCheckCatalog
  alias PhoenixKitProjects.Web.Api.Json

  setup do
    FakeCheckCatalog.use_catalog(%{"host.paid" => :enabled}, described: true)
    project = fixture_project()
    {:ok, _} = Projects.start_project(project)
    %{project: project}
  end

  defp item(phase, title, mode, extra \\ %{}) do
    Map.merge(
      %{
        "phase" => phase,
        "title" => title,
        "mode" => mode,
        "check_key" => "host.paid",
        "params" => %{"percent" => 50}
      },
      extra
    )
  end

  defp row!(project, items) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "Task #{System.unique_integer([:positive])}", "ad_hoc" => true},
        %{"status" => "todo"},
        checks: items,
        system_rights?: true
      )

    a
  end

  # One condition of the given mode on a new row — made while its check is
  # switched on (a condition cannot be made for a check that is off), then the
  # catalog is as the test had it.
  defp cond!(project, mode, state \\ :open) do
    was = Application.get_env(:phoenix_kit_projects, :fake_check_states)
    FakeCheckCatalog.set_states(%{"host.paid" => :enabled})
    a = row!(project, [item("start", "Paid", mode)])
    FakeCheckCatalog.set_states(was)
    [check] = Checks.list(a.uuid)
    {a, put_state!(check, state)}
  end

  defp put_state!(check, :open), do: reload(check)

  defp put_state!(check, :system),
    do: update!(check, checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true)

  defp put_state!(check, :person),
    do:
      update!(check, checked_at: ~U[2026-12-21 10:00:00Z], checked_by_uuid: Ecto.UUID.generate())

  defp update!(check, set) do
    Repo.update_all(from(c in AssignmentCheck, where: c.uuid == ^check.uuid), set: set)
    reload(check)
  end

  defp reload(check), do: Repo.get!(AssignmentCheck, check.uuid)

  defp tick(a, check, opts \\ []),
    do:
      Checks.tick(check.uuid, [assignment_uuid: a.uuid, actor_uuid: Ecto.UUID.generate()] ++ opts)

  defp untick(a, check), do: Checks.untick(check.uuid, assignment_uuid: a.uuid)

  describe "a person ticks and unticks" do
    test "a manual condition, as ever", %{project: p} do
      a = row!(p, [%{"phase" => "start", "title" => "Plain"}])
      [check] = Checks.list(a.uuid)
      assert {:ok, %{checked_at: %DateTime{}, checked_by_system: false}} = tick(a, check)
      assert {:ok, %{checked_at: nil}} = untick(a, check)
    end

    test "a system condition is the system's, whether on or not told (unavailable)", %{project: p} do
      for state <- [:enabled, :unavailable] do
        FakeCheckCatalog.set_states(%{"host.paid" => state})
        {a, check} = cond!(p, "system")
        assert {:error, :system_only} = tick(a, check)
        assert reload(check).checked_at == nil

        {a, check} = cond!(p, "system", :system)
        assert {:error, :system_only} = untick(a, check)
        assert reload(check).checked_by_system

        # Not even a person's tick of the past is taken back by a person.
        {a, check} = cond!(p, "system", :person)
        assert {:error, :system_only} = untick(a, check)
      end
    end

    test "a system condition whose check is off or gone is a system_or_manual one", %{project: p} do
      for state <- [:disabled, :undeclared] do
        FakeCheckCatalog.set_states(%{"host.paid" => state})
        {a, check} = cond!(p, "system")
        assert {:ok, %{checked_by_system: false, checked_by_uuid: by}} = tick(a, check)
        assert is_binary(by)
        assert {:ok, %{checked_at: nil}} = untick(a, check)

        {a, check} = cond!(p, "system", :system)
        assert {:error, :system_only} = untick(a, check)
      end
    end

    test "system_or_manual: a person's tick is theirs, the system's is not", %{project: p} do
      {a, check} = cond!(p, "system_or_manual")
      assert {:ok, %{checked_by_system: false}} = tick(a, check)
      assert {:ok, %{checked_at: nil}} = untick(a, check)

      {a, check} = cond!(p, "system_or_manual", :system)
      assert {:error, :system_only} = untick(a, check)
      # Ticking what the system ticked is the quiet "ok": the tick stays the system's.
      assert {:ok, _} = tick(a, check)
      assert reload(check).checked_by_system
    end

    test "an API key's tick is a person's in this", %{project: p} do
      {a, check} = cond!(p, "system")

      assert {:error, :system_only} =
               Checks.tick(check.uuid, assignment_uuid: a.uuid, key_uuid: Ecto.UUID.generate())
    end
  end

  describe "clear_system_tick/2" do
    test "needs the right, a system tick and a check that is off or gone", %{project: p} do
      {a, check} = cond!(p, "system", :system)
      opts = [assignment_uuid: a.uuid, actor_uuid: Ecto.UUID.generate()]

      assert {:error, :system_rights} = Checks.clear_system_tick(check.uuid, opts)

      assert {:error, :system_rights} =
               Checks.clear_system_tick(check.uuid, [system_rights?: false] ++ opts)

      # The check is on: the system would put it again.
      assert {:error, :system_only} =
               Checks.clear_system_tick(check.uuid, [system_rights?: true] ++ opts)

      assert reload(check).checked_by_system

      for state <- [:disabled, :undeclared] do
        FakeCheckCatalog.set_states(%{"host.paid" => state})
        {a, check} = cond!(p, "system", :system)
        opts = [assignment_uuid: a.uuid, actor_uuid: Ecto.UUID.generate(), system_rights?: true]

        assert {:ok, %{checked_at: nil, checked_by_system: false}} =
                 Checks.clear_system_tick(check.uuid, opts)

        assert_activity_logged("projects.check_unticked",
          resource_uuid: a.uuid,
          metadata_has: %{"via" => "manual_override"}
        )
      end
    end

    test "a person's tick is not the system's to clear; a done task is closed", %{project: p} do
      FakeCheckCatalog.set_states(%{})
      {a, check} = cond!(p, "system", :person)
      opts = [assignment_uuid: a.uuid, system_rights?: true]
      assert {:error, :stale} = Checks.clear_system_tick(check.uuid, opts)

      {a, check} = cond!(p, "system", :system)

      Repo.update_all(from(x in PhoenixKitProjects.Schemas.Assignment, where: x.uuid == ^a.uuid),
        set: [status: "done"]
      )

      assert {:error, :closed} =
               Checks.clear_system_tick(check.uuid, assignment_uuid: a.uuid, system_rights?: true)
    end
  end

  # ── apply_system ──────────────────────────────────────────────────

  defp capture!(check, at \\ DateTime.utc_now()) do
    update!(check, system_asked_at: at)
    at
  end

  defp ask(a, check, outcome, asked_at, extra \\ %{}) do
    c = reload(check)

    Map.merge(
      %{
        check_uuid: c.uuid,
        assignment_uuid: a.uuid,
        project_uuid: a.project_uuid,
        asked_at: asked_at,
        snapshot: %{mode: c.mode, check_key: c.check_key, params: c.params, phase: c.phase},
        outcome: outcome
      },
      extra
    )
  end

  defp apply!(answers, opts \\ []) do
    {:ok, result} = Checks.apply_system(List.wrap(answers), opts)
    result
  end

  defp answer_now(a, check, outcome, extra \\ %{}) do
    at = capture!(check)
    ask(a, check, outcome, at, extra)
  end

  describe "apply_system/2: a yes" do
    test "puts the system's tick on an open condition, clears the hint, logs it as the system's",
         %{project: p} do
      {a, check} = cond!(p, "system_or_manual")
      update!(check, system_hint: "awaiting")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(p.uuid))

      assert %{ticks: [uuid], hints: []} = apply!(answer_now(a, check, {:ok, true}))
      assert uuid == a.uuid

      assert %{
               checked_by_system: true,
               checked_by_uuid: nil,
               checked_by_key_uuid: nil,
               system_hint: nil,
               checked_at: %DateTime{}
             } =
               reload(check)

      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}

      assert_activity_logged("projects.check_ticked",
        resource_uuid: a.uuid,
        metadata_has: %{"via" => "system"}
      )
    end

    test "on what the system ticked: only the hint goes, and nothing is told by default", %{
      project: p
    } do
      {a, check} = cond!(p, "system", :system)
      update!(check, system_hint: "old")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(p.uuid))

      assert %{ticks: [], hints: [uuid]} = apply!(answer_now(a, check, {:ok, true}))
      assert uuid == a.uuid
      assert %{system_hint: nil, checked_by_system: true} = reload(check)
      refute_receive {:projects, :assignment_updated, _}, 50

      {a, check} = cond!(p, "system", :system)
      update!(check, system_hint: "old")
      apply!(answer_now(a, check, {:ok, true}), announce: true)
      uuid = a.uuid
      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}
    end

    test "a person's tick in a system condition is rewritten as the system's", %{project: p} do
      {a, check} = cond!(p, "system", :person)

      assert %{ticks: [_]} = apply!(answer_now(a, check, {:ok, true}))

      assert %{checked_by_system: true, checked_by_uuid: nil, checked_by_key_uuid: nil} =
               reload(check)
    end

    test "a person's tick in a system_or_manual condition stands", %{project: p} do
      {a, check} = cond!(p, "system_or_manual", :person)
      before = reload(check)

      assert %{ticks: [], hints: []} = apply!(answer_now(a, check, {:ok, true}))
      assert %{checked_by_system: false, checked_by_uuid: by} = reload(check)
      assert by == before.checked_by_uuid
    end
  end

  describe "apply_system/2: a no" do
    test "takes back the system's tick, and a person's in a system condition, with the hint", %{
      project: p
    } do
      for state <- [:system, :person] do
        {a, check} = cond!(p, "system", state)

        assert %{ticks: [_]} = apply!(answer_now(a, check, {:ok, false, "awaiting_payment"}))

        assert %{
                 checked_at: nil,
                 checked_by_system: false,
                 checked_by_uuid: nil,
                 system_hint: "awaiting_payment"
               } =
                 reload(check)

        assert_activity_logged("projects.check_unticked",
          resource_uuid: a.uuid,
          metadata_has: %{"via" => "system"}
        )
      end
    end

    test "leaves a person's tick in a system_or_manual condition", %{project: p} do
      {a, check} = cond!(p, "system_or_manual", :person)
      assert %{ticks: [], hints: []} = apply!(answer_now(a, check, {:ok, false, "late"}))
      assert %{checked_at: %DateTime{}, system_hint: nil} = reload(check)
    end

    test "on an open condition only the hint is written — in one UPDATE, once", %{project: p} do
      {a1, c1} = cond!(p, "system")
      {a2, c2} = cond!(p, "system_or_manual")

      answers = [
        answer_now(a1, c1, {:ok, false, "awaiting_payment"}),
        answer_now(a2, c2, {:ok, false, "other_code"})
      ]

      assert %{ticks: [], hints: hints} = apply!(answers)
      assert Enum.sort(hints) == Enum.sort([a1.uuid, a2.uuid])
      assert reload(c1).system_hint == "awaiting_payment"
      assert reload(c2).system_hint == "other_code"

      # The same hint again changes nothing, tells nothing.
      assert %{ticks: [], hints: []} = apply!(answers)
    end
  end

  describe "apply_system/2: no answer" do
    test "keeps the tick and writes the host_unavailable hint", %{project: p} do
      {a, check} = cond!(p, "system", :system)

      for outcome <- [:no_answer, {:error, :timeout}, :nonsense, {:ok, false, "Bad Code!"}] do
        update!(check, system_hint: nil)
        assert %{ticks: [], hints: [_]} = apply!(answer_now(a, check, outcome))
        assert %{checked_by_system: true, system_hint: "host_unavailable"} = reload(check)
      end

      assert Checks.host_unavailable_code() == "host_unavailable"
    end
  end

  describe "apply_system/2: what is skipped" do
    setup %{project: p} do
      {a, check} = cond!(p, "system")
      %{a: a, check: check, project: p}
    end

    test "a condition changed since the question (mode, key, params, phase)", %{
      a: a,
      check: check
    } do
      answer = answer_now(a, check, {:ok, true})

      for set <- [
            [params: %{"percent" => 60}],
            [check_key: "host.other"],
            [mode: "system_or_manual"],
            [phase: "finish"]
          ] do
        update!(check, set)
        assert %{ticks: [], hints: []} = apply!(answer)
        assert reload(check).checked_at == nil

        update!(check,
          mode: "system",
          check_key: "host.paid",
          params: %{"percent" => 50},
          phase: "start"
        )
      end

      # The hint-only path too.
      update!(check, params: %{"percent" => 60})

      assert %{hints: []} =
               apply!(
                 Map.put(answer, :outcome, {false, "x"})
                 |> Map.put(:outcome, {:ok, false, "x"})
               )

      assert reload(check).system_hint == nil
    end

    test "a later question took it: the older answer is dropped, whatever the order", %{
      a: a,
      check: check
    } do
      t1 = DateTime.utc_now()
      t2 = DateTime.add(t1, 5, :second)
      yes = ask(a, check, {:ok, true}, t2)
      no = ask(a, check, {:ok, false, "late"}, t1)
      update!(check, system_asked_at: t2)

      assert %{ticks: []} = apply!(no)
      assert reload(check).system_hint == nil

      assert %{ticks: [_]} = apply!([yes, no])
      assert %{checked_by_system: true, system_hint: nil} = reload(check)

      # …and in the other order: the same.
      update!(check, checked_at: nil, checked_by_system: false)
      assert %{ticks: [_]} = apply!([no, yes])
      assert %{checked_by_system: true} = reload(check)
    end

    test "a closed task, a task under a done one, a template, a deleted condition", %{
      a: a,
      check: check,
      project: p
    } do
      answer = answer_now(a, check, {:ok, true})

      Repo.update_all(from(x in PhoenixKitProjects.Schemas.Assignment, where: x.uuid == ^a.uuid),
        set: [status: "done"]
      )

      assert %{ticks: [], hints: []} = apply!(answer)
      assert %{hints: []} = apply!(%{answer | outcome: :no_answer})
      assert reload(check).checked_at == nil

      Repo.update_all(from(x in PhoenixKitProjects.Schemas.Assignment, where: x.uuid == ^a.uuid),
        set: [status: "todo"]
      )

      Repo.update_all(from(x in PhoenixKitProjects.Schemas.Project, where: x.uuid == ^p.uuid),
        set: [is_template: true]
      )

      assert %{ticks: []} = apply!(answer)

      Repo.update_all(from(x in PhoenixKitProjects.Schemas.Project, where: x.uuid == ^p.uuid),
        set: [is_template: false]
      )

      Repo.delete!(reload(check))
      assert %{ticks: [], hints: []} = apply!(answer)
    end

    test "an answer for a row that is not the condition's", %{check: check, project: p} do
      {other, _} = cond!(p, "system")
      assert %{ticks: []} = apply!(answer_now(other, check, {:ok, true}))
      assert reload(check).checked_at == nil
    end
  end

  describe "apply_system/2: several at once" do
    test "two projects in one call, each its own transaction", %{project: p} do
      p2 = fixture_project()
      {:ok, _} = Projects.start_project(p2)
      {a1, c1} = cond!(p, "system")
      {a2, c2} = cond!(p2, "system")

      assert %{ticks: ticks} =
               apply!([answer_now(a1, c1, {:ok, true}), answer_now(a2, c2, {:ok, true})])

      assert Enum.sort(ticks) == Enum.sort([a1.uuid, a2.uuid])
      assert reload(c1).checked_by_system and reload(c2).checked_by_system
    end

    test "no answers: nothing, no error" do
      assert {:ok, %{ticks: [], hints: []}} = Checks.apply_system([])
    end
  end

  describe "the rest of the system's marks" do
    test "the Gate's reason carries mode, hint_code and where the check stands", %{project: p} do
      {a, check} = cond!(p, "system")
      update!(check, system_hint: "awaiting_payment")

      plain = row!(p, [%{"phase" => "start", "title" => "Plain"}])

      assert [
               %{
                 kind: :check,
                 mode: "system",
                 hint_code: "awaiting_payment",
                 check_state: :enabled
               }
             ] =
               Gate.transition_refusals(p.uuid, Projects.get_assignment(a.uuid), "in_progress")

      FakeCheckCatalog.set_states(%{"host.paid" => :disabled})

      assert [%{check_state: :disabled}] =
               Gate.transition_refusals(p.uuid, Projects.get_assignment(a.uuid), "in_progress")

      assert [%{kind: :check, mode: "manual", hint_code: nil, check_state: nil}] =
               Gate.transition_refusals(
                 p.uuid,
                 Projects.get_assignment(plain.uuid),
                 "in_progress"
               )
    end

    test "the API says mode and the code, never a text", %{project: p} do
      {a, check} = cond!(p, "system", :system)
      update!(check, system_hint: "awaiting_payment")
      [c] = Checks.list(a.uuid)

      reasons = [
        %{
          kind: :check,
          uuid: c.uuid,
          title: c.title,
          phase: "start",
          assignment_uuid: a.uuid,
          mode: "system",
          hint_code: "awaiting_payment",
          check_state: :enabled
        }
      ]

      assert [%{kind: "check", mode: "system", hint_code: "awaiting_payment"} = json] =
               Json.refusal_reasons(reasons)

      refute Map.has_key?(json, :check_state)
      refute Map.has_key?(json, :hint)
    end
  end

  describe "apply_system/2: a project that raises" do
    test "does not take the others with it: what committed before it is written and told",
         %{project: p} do
      {a1, c1} = cond!(p, "system")
      p2 = fixture_project()
      {:ok, _} = Projects.start_project(p2)
      {a2, c2} = cond!(p2, "system")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(p.uuid))

      good = answer_now(a1, c1, {:ok, true})
      # A project uuid that is none: the write of that project raises.
      bad = answer_now(a2, c2, {:ok, true}) |> Map.put(:project_uuid, "zzz-not-a-uuid")

      assert {:ok, %{ticks: ticks, failed: ["zzz-not-a-uuid"]}} =
               Checks.apply_system([bad, good])

      assert ticks == [a1.uuid]
      assert reload(c1).checked_by_system
      refute reload(c2).checked_by_system
      uuid = a1.uuid
      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}

      assert_activity_logged("projects.check_ticked",
        resource_uuid: a1.uuid,
        metadata_has: %{"via" => "system"}
      )
    end
  end

  describe "apply_system/2: a hint alone" do
    test "is not written for a condition of a template", %{project: p} do
      template = fixture_template()
      a = row!(template, [item("start", "Paid", "system")])
      [check] = Checks.list(a.uuid)

      assert %{hints: []} = apply!(answer_now(a, check, {:ok, false, "late"}))
      assert reload(check).system_hint == nil
      assert %{hints: []} = apply!(answer_now(a, check, :no_answer))
      assert reload(check).system_hint == nil
      assert p.uuid != template.uuid
    end

    test "is not written through a row that is not the condition's", %{project: p} do
      {a, check} = cond!(p, "system")
      {other, _} = cond!(p, "system")

      wrong_row =
        answer_now(a, check, {:ok, false, "late"}) |> Map.put(:assignment_uuid, other.uuid)

      assert %{hints: []} = apply!(wrong_row)

      wrong_project =
        answer_now(a, check, {:ok, false, "late"}) |> Map.put(:project_uuid, Ecto.UUID.generate())

      assert %{hints: []} = apply!(wrong_project)
      assert reload(check).system_hint == nil

      assert %{hints: [uuid]} = apply!(answer_now(a, check, {:ok, false, "late"}))
      assert uuid == a.uuid
      assert reload(check).system_hint == "late"
    end
  end

  describe "apply_system/2: two answers for one condition" do
    test "the one that asked later is kept, whatever the order of the list", %{project: p} do
      {a, check} = cond!(p, "system")
      t1 = DateTime.utc_now()
      t2 = DateTime.add(t1, 5, :second)
      # Both are newer than what the condition was last taken for.
      update!(check, system_asked_at: DateTime.add(t1, -5, :second))
      early = ask(a, check, {:ok, false, "early"}, t1)
      late = ask(a, check, {:ok, false, "late"}, t2)

      assert %{hints: [_]} = apply!([late, early])
      assert reload(check).system_hint == "late"

      update!(check, system_hint: nil)
      assert %{hints: [_]} = apply!([early, late])
      assert reload(check).system_hint == "late"
    end
  end

  describe "apply_system/2: the history of many ticks" do
    test "reads the tasks once, not once per tick", %{project: p} do
      small = for _ <- 1..2, do: cond!(p, "system")
      p2 = fixture_project()
      {:ok, _} = Projects.start_project(p2)
      big = for _ <- 1..6, do: cond!(p2, "system")

      reads = fn rows ->
        answers = for {a, check} <- rows, do: answer_now(a, check, {:ok, true})

        PhoenixKitProjects.QueryCounter.statements(fn -> apply!(answers) end)
        |> Enum.count(&(&1 =~ ~s(FROM "phoenix_kit_project_tasks")))
      end

      assert reads.(big) == reads.(small)
    end
  end

  describe "apply_system/2: what fails after the commit" do
    test "the history failing leaves the project written, in ticks, told", %{project: p} do
      {a, check} = cond!(p, "system")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(p.uuid))

      assert {:ok, %{ticks: ticks, failed: []}} =
               Checks.apply_system([answer_now(a, check, {:ok, true})],
                 log: fn _done -> raise "history is down" end
               )

      assert ticks == [a.uuid]
      assert reload(check).checked_by_system
      uuid = a.uuid
      assert_receive {:projects, :assignment_updated, %{uuid: ^uuid}}
    end

    test "the news failing leaves the project written, in ticks, and its history there",
         %{project: p} do
      {a, check} = cond!(p, "system")

      assert {:ok, %{ticks: ticks, failed: []}} =
               Checks.apply_system([answer_now(a, check, {:ok, true})],
                 tell: fn _rows -> raise "pubsub is down" end
               )

      assert ticks == [a.uuid]
      assert reload(check).checked_by_system
      assert_activity_logged("projects.check_ticked", resource_uuid: a.uuid)
    end

    test "the same for a hint alone", %{project: p} do
      {a, check} = cond!(p, "system")

      assert {:ok, %{hints: [uuid], failed: []}} =
               Checks.apply_system([answer_now(a, check, {:ok, false, "late"})],
                 announce: true,
                 tell: fn _rows -> raise "pubsub is down" end
               )

      assert uuid == a.uuid
      assert reload(check).system_hint == "late"
    end
  end

  describe "apply_system/2: a hint under a closed parent" do
    test "is not written for a task under a done one (ancestors read in one go)", %{project: p} do
      {parent, _} = cond!(p, "system")
      {child, check} = cond!(p, "system")

      Repo.update_all(
        from(x in PhoenixKitProjects.Schemas.Assignment, where: x.uuid == ^child.uuid),
        set: [parent_uuid: parent.uuid]
      )

      Repo.update_all(
        from(x in PhoenixKitProjects.Schemas.Assignment, where: x.uuid == ^parent.uuid),
        set: [status: "done"]
      )

      assert %{hints: []} = apply!(answer_now(child, check, {:ok, false, "late"}))
      assert reload(check).system_hint == nil
    end
  end
end
