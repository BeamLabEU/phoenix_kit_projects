defmodule PhoenixKitProjects.Integration.SystemChecksDataTest do
  @moduledoc """
  A condition the system answers (V33), as the writes of conditions treat
  it: the three fields (`mode`, `check_key`, `params`) travel through every
  path that writes or copies a condition, only a person with the right to
  change the settings makes, changes or removes one (fail-closed: no option,
  no right), what a copy takes from the library is not "making", and the one
  way to take a tick back drops the system's mark too.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{Checks, Features, Projects}
  alias PhoenixKitProjects.Schemas.{AssignmentCheck, Task}
  alias PhoenixKitProjects.Test.FakeCheckCatalog

  # The title of `sys/3`'s condition: made from its check, whatever was sent.
  @paid "Paid at least 50 %"

  # Every check is switched on unless a test says otherwise.
  setup do
    FakeCheckCatalog.use_catalog(%{}, default: :enabled)
    project = fixture_project()
    {:ok, _} = Projects.start_project(project)
    %{project: project}
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp sys(phase, title, extra \\ %{}) do
    Map.merge(
      %{
        "phase" => phase,
        "title" => title,
        "mode" => "system",
        "check_key" => "host.paid",
        "params" => %{"percent" => 50}
      },
      extra
    )
  end

  defp shape(uuid),
    do: uuid |> Checks.list() |> Enum.map(&{&1.phase, &1.title, &1.mode, &1.check_key, &1.params})

  defp row!(project, checks, opts \\ []) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "Task #{System.unique_integer([:positive])}", "ad_hoc" => true},
        %{"status" => "todo"},
        [checks: checks, system_rights?: true] ++ opts
      )

    a
  end

  defp library!(checks) do
    {:ok, task} =
      Projects.create_task(
        %{"title" => "Lib #{System.unique_integer([:positive])}", "checks" => checks},
        system_rights?: true
      )

    task
  end

  defp form(a, items, opts \\ []),
    do:
      Projects.update_assignment_form(
        Projects.get_assignment(a.uuid),
        %{"description" => "x"},
        [checks: items] ++ opts
      )

  defp as_items(uuid, extra \\ %{}) do
    for x <- Checks.list(uuid) do
      Map.merge(
        %{
          "uuid" => x.uuid,
          "phase" => x.phase,
          "title" => x.title,
          "mode" => x.mode,
          "check_key" => x.check_key,
          "params" => x.params
        },
        extra
      )
    end
  end

  describe "the fields are carried" do
    test "a row made by a person with the right keeps mode, key and params", %{project: p} do
      a = row!(p, [c("start", "Plain"), sys("finish", "Paid")])

      assert shape(a.uuid) == [
               {"start", "Plain", "manual", nil, %{}},
               {"finish", @paid, "system", "host.paid", %{"percent" => 50}}
             ]

      assert [%{system_hint: nil, system_asked_at: nil, checked_by_system: false}, _] =
               Checks.list(a.uuid)
    end

    test "normalize: no mode is manual for a new one, and keys of both kinds are read" do
      assert {:ok, [%{mode: "manual", check_key: nil, params: %{}}]} =
               Checks.normalize([c("start", "Plain")])

      assert {:ok, [%{mode: "system_or_manual", params: %{"percent" => 1}}]} =
               Checks.normalize(
                 [
                   %{
                     phase: :start,
                     title: "T",
                     mode: :system_or_manual,
                     check_key: "host.paid",
                     params: %{percent: 1}
                   }
                 ],
                 system_rights?: true
               )
    end

    test "a mode that does not exist, a system condition with no key, params that are not an object" do
      opts = [system_rights?: true]

      assert {:error, :invalid} =
               Checks.normalize([sys("start", "T", %{"mode" => "robot"})], opts)

      assert {:error, :invalid} =
               Checks.normalize([sys("start", "T", %{"check_key" => nil})], opts)

      assert {:error, :invalid} =
               Checks.normalize([sys("start", "T", %{"check_key" => ""})], opts)

      assert {:error, :invalid} =
               Checks.normalize(
                 [sys("start", "T", %{"check_key" => String.duplicate("k", 101)})],
                 opts
               )

      assert {:error, :invalid} = Checks.normalize([sys("start", "T", %{"params" => [1]})], opts)
      assert {:error, :invalid} = Checks.normalize([sys("start", "T", %{"params" => "x"})], opts)
    end

    test "a manual condition's key and params are dropped, not stored", %{project: p} do
      a =
        row!(p, [
          %{
            "phase" => "start",
            "title" => "P",
            "mode" => "manual",
            "check_key" => "x",
            "params" => %{"a" => 1}
          }
        ])

      assert shape(a.uuid) == [{"start", "P", "manual", nil, %{}}]
    end

    test "copy_rows carries the three and none of the system's marks", %{project: p} do
      a = row!(p, [sys("start", "Paid")])
      [check] = Checks.list(a.uuid)

      Repo.update_all(AssignmentCheck,
        set: [
          checked_at: ~U[2026-12-21 10:00:00Z],
          checked_by_system: true,
          system_hint: "late",
          system_asked_at: ~U[2026-12-21 10:00:00.123456Z]
        ]
      )

      b = row!(p, [])
      Repo.transaction(fn -> Checks.copy_rows(a.uuid, b.uuid) end)

      assert [copy] = Checks.list(b.uuid)
      assert copy.uuid != check.uuid

      assert {copy.mode, copy.check_key, copy.params} ==
               {"system", "host.paid", %{"percent" => 50}}

      assert {copy.checked_at, copy.checked_by_system, copy.system_hint, copy.system_asked_at} ==
               {nil, false, nil, nil}
    end

    test "a template cloned into a project, and a block inserted, carry them", %{project: p} do
      template = fixture_template()
      src = row!(template, [c("start", "Plain"), sys("finish", "Paid")])
      want = shape(src.uuid)

      Repo.update_all(AssignmentCheck,
        set: [checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true, system_hint: "x"]
      )

      {:ok, built} = Projects.create_project_from_template(template.uuid, %{"name" => "Built"})
      [copy] = Projects.list_assignments(built.uuid)
      assert shape(copy.uuid) == want

      assert Enum.all?(
               Checks.list(copy.uuid),
               &(is_nil(&1.checked_at) and not &1.checked_by_system and is_nil(&1.system_hint))
             )

      assert {:ok, %{child_project: block}} =
               Projects.insert_template_copy(p.uuid, template.uuid, [])

      [inner] = Projects.list_assignments(block.uuid)
      assert shape(inner.uuid) == want

      assert Enum.all?(
               Checks.list(inner.uuid),
               &(is_nil(&1.checked_at) and not &1.checked_by_system)
             )
    end

    test "a repeating task comes back with its system conditions, unticked", %{project: p} do
      a =
        row!(p, [sys("finish", "Paid")])

      {:ok, a} =
        Projects.update_assignment_form(Projects.get_assignment(a.uuid), %{
          "deadline" => ~U[2026-11-02 10:00:00Z],
          "repeat_rule" => %{"every" => 1, "unit" => "week"}
        })

      [check] = Checks.list(a.uuid)

      Repo.update_all(AssignmentCheck,
        set: [checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true]
      )

      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{
          status: "done",
          progress_pct: 100,
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      [next] =
        Enum.filter(
          Projects.list_assignments(p.uuid),
          &(&1.repeat_rule != nil and &1.uuid != a.uuid)
        )

      assert [copy] = Checks.list(next.uuid)
      assert copy.uuid != check.uuid

      assert {copy.mode, copy.check_key, copy.params} ==
               {"system", "host.paid", %{"percent" => 50}}

      assert {copy.checked_at, copy.checked_by_system} == {nil, false}
    end
  end

  describe "no option, no right — on every path that writes a list" do
    test "normalize, insert_defaults and replace", %{project: p} do
      a = row!(p, [])
      assert {:error, :system_rights} = Checks.normalize([sys("start", "T")])

      assert {:error, :system_rights} =
               Checks.normalize([sys("start", "T")], system_rights?: false)

      assert {:error, :system_rights} = Checks.insert_defaults([sys("start", "T")], a.uuid)

      assert {:error, :system_rights} =
               Checks.replace(Projects.get_assignment(a.uuid), [sys("start", "T")])

      assert Checks.list(a.uuid) == []
    end

    test "create_assignment, create_task_with_assignment, create_task, the closure", %{project: p} do
      task = fixture_task()
      rows = length(Projects.list_assignments(p.uuid))
      tasks = Repo.aggregate(Task, :count)

      assert {:error, %Ecto.Changeset{} = cs} =
               Projects.create_assignment(%{"project_uuid" => p.uuid, "task_uuid" => task.uuid},
                 checks: [sys("start", "T")]
               )

      assert %{checks: [_]} = errors_on(cs)

      assert {:error, :assignment, %Ecto.Changeset{}} =
               Projects.create_task_with_assignment(p.uuid, %{"title" => "X"}, %{},
                 checks: [sys("start", "T")]
               )

      assert {:error, %Ecto.Changeset{} = cs} =
               Projects.create_task(%{"title" => "Y", "checks" => [sys("start", "T")]})

      assert %{checks: [_]} = errors_on(cs)

      assert {:error, %Ecto.Changeset{}} =
               Projects.create_assignments_with_closure(task.uuid, p.uuid, %{},
                 checks: [sys("start", "T")]
               )

      assert length(Projects.list_assignments(p.uuid)) == rows
      assert Repo.aggregate(Task, :count) == tasks
    end

    test "update_assignment_form and update_task", %{project: p} do
      a = row!(p, [c("start", "Plain")])
      [plain] = Checks.list(a.uuid)

      assert {:error, :system_rights} =
               form(a, [
                 %{"uuid" => plain.uuid, "phase" => "start", "title" => "Plain"},
                 sys("finish", "T")
               ])

      assert Projects.get_assignment(a.uuid).description == a.description
      assert shape(a.uuid) == [{"start", "Plain", "manual", nil, %{}}]

      task = fixture_task()

      assert {:error, %Ecto.Changeset{} = cs} =
               Projects.update_task(task, %{"checks" => [sys("start", "T")]})

      assert %{checks: ["The list of conditions has changed — open the task again."]} =
               errors_on(cs)
    end

    test "with the right every one of them makes it", %{project: p} do
      task = library!([sys("start", "Lib")])
      assert [%{"mode" => "system", "check_key" => "host.paid"}] = task.checks
      a = row!(p, [sys("finish", "Row")])
      assert [{"finish", @paid, "system", "host.paid", _}] = shape(a.uuid)
    end
  end

  describe "what a row takes from the library is a copy" do
    setup %{project: p} do
      {:ok, _} = Features.set_flags(p, %{"conditions" => true})
      %{task: library!([sys("start", "Lib"), c("finish", "Plain")]), project: p}
    end

    test "create_assignment_from_template and the closure's root, without the right", %{
      task: task,
      project: p
    } do
      {:ok, a} = Projects.create_assignment_from_template(task.uuid, %{"project_uuid" => p.uuid})

      assert [
               {"start", @paid, "system", "host.paid", %{"percent" => 50}},
               {"finish", "Plain", "manual", nil, %{}}
             ] = shape(a.uuid)

      assert {:ok, %{root: root}} =
               Projects.create_assignments_with_closure(task.uuid, p.uuid, %{"status" => "todo"})

      assert [{"start", @paid, "system", _, _}, _] = shape(root.uuid)
    end

    test "create_assignment with the library's own list, and not more of it", %{
      task: task,
      project: p
    } do
      attrs = %{"project_uuid" => p.uuid, "task_uuid" => task.uuid}

      assert {:ok, a} = Projects.create_assignment(attrs, checks: task.checks)
      assert [{"start", @paid, "system", _, _}, _] = shape(a.uuid)

      # Twice the library has one.
      assert {:error, %Ecto.Changeset{}} =
               Projects.create_assignment(attrs, checks: [sys("start", "A"), sys("start", "B")])

      # Another threshold is another condition.
      assert {:error, %Ecto.Changeset{}} =
               Projects.create_assignment(attrs,
                 checks: [sys("start", "A", %{"params" => %{"percent" => 60}})]
               )

      # Not of this task's library.
      other = fixture_task()

      assert {:error, %Ecto.Changeset{}} =
               Projects.create_assignment(
                 %{"project_uuid" => p.uuid, "task_uuid" => other.uuid},
                 checks: task.checks
               )
    end
  end

  describe "update_assignment_form/3 without the right" do
    setup %{project: p} do
      a = row!(p, [c("start", "Plain"), sys("finish", "Paid")])
      [plain, system] = Checks.list(a.uuid)
      %{a: a, plain: plain, system: system, project: p}
    end

    test "the list sent back as it is goes through, the mode told or not", %{a: a} do
      assert {:ok, _} = form(a, as_items(a.uuid))

      told = for i <- as_items(a.uuid), do: Map.drop(i, ["mode", "check_key", "params"])
      assert {:ok, _} = form(a, told)

      renamed =
        for i <- told, do: if(i["title"] == "Plain", do: %{i | "title" => "Renamed"}, else: i)

      assert {:ok, _} = form(a, renamed)

      assert [
               {"start", "Renamed", "manual", nil, %{}},
               {"finish", @paid, "system", "host.paid", %{"percent" => 50}}
             ] =
               shape(a.uuid)
    end

    test "a title sent for a system condition is not taken", %{a: a, system: system} do
      items =
        for i <- as_items(a.uuid),
            do: if(i["uuid"] == system.uuid, do: %{i | "title" => "Hacked"}, else: i)

      assert {:ok, _} = form(a, items)
      assert [_, {"finish", @paid, "system", _, _}] = shape(a.uuid)
    end

    test "changed, made manual, moved, removed, added: refused, nothing written", %{
      a: a,
      system: system,
      plain: plain
    } do
      change = fn extra ->
        for i <- as_items(a.uuid),
            do: if(i["uuid"] == system.uuid, do: Map.merge(i, extra), else: i)
      end

      for extra <- [
            %{"params" => %{"percent" => 1}},
            %{"check_key" => "host.other"},
            %{"mode" => "system_or_manual"},
            %{"mode" => "manual"},
            %{"phase" => "start"}
          ] do
        assert {:error, :system_rights} = form(a, change.(extra)), inspect(extra)
      end

      # removed (the form saw it) and added
      assert {:error, :system_rights} =
               form(a, [hd(as_items(a.uuid))], checks_known: [plain.uuid, system.uuid])

      assert {:error, :system_rights} = form(a, as_items(a.uuid) ++ [sys("start", "New")])

      # a manual one made the system's
      made =
        for i <- as_items(a.uuid),
            do:
              if(i["uuid"] == plain.uuid,
                do: Map.merge(i, %{"mode" => "system", "check_key" => "k"}),
                else: i
              )

      assert {:error, :system_rights} = form(a, made)

      assert Projects.get_assignment(a.uuid).description == a.description

      assert [
               {"start", "Plain", "manual", nil, %{}},
               {"finish", @paid, "system", "host.paid", %{"percent" => 50}}
             ] =
               shape(a.uuid)
    end

    test "a condition the form never saw keeps its mode when the list is saved", %{
      a: a,
      plain: plain,
      system: system
    } do
      # The form was opened before the system's one was added: it knows only `plain`.
      known = [plain.uuid]
      sent = [%{"uuid" => plain.uuid, "phase" => "start", "title" => "Plain 2"}]

      assert {:ok, _} = form(a, sent, checks_known: known)

      assert [
               {"start", "Plain 2", "manual", nil, %{}},
               {"finish", @paid, "system", "host.paid", %{"percent" => 50}}
             ] =
               shape(a.uuid)

      assert %{mode: "system", check_key: "host.paid"} = Repo.get!(AssignmentCheck, system.uuid)
    end

    test "a uuid of another task's condition is a new, manual one", %{a: a, project: p} do
      other = row!(p, [sys("start", "Other's")])
      [foreign] = Checks.list(other.uuid)

      items =
        as_items(a.uuid) ++ [%{"uuid" => foreign.uuid, "phase" => "start", "title" => "Mine"}]

      assert {:ok, _} = form(a, items)
      mine = Enum.find(Checks.list(a.uuid), &(&1.title == "Mine"))
      assert {mine.mode, mine.check_key} == {"manual", nil}

      assert shape(other.uuid) == [
               {"start", @paid, "system", "host.paid", %{"percent" => 50}}
             ]

      # With a mode of its own it is a making.
      forged = as_items(a.uuid) ++ [Map.put(sys("start", "Mine"), "uuid", foreign.uuid)]
      assert {:error, :system_rights} = form(a, forged)
    end
  end

  describe "update_assignment_form/3 with the right" do
    setup %{project: p} do
      a = row!(p, [c("start", "Plain"), sys("finish", "Paid")])
      [plain, system] = Checks.list(a.uuid)
      %{a: a, plain: plain, system: system}
    end

    test "changes params, mode, check; each drops the tick and says mode_set", %{
      a: a,
      system: system
    } do
      Repo.update_all(from(c in AssignmentCheck, where: c.uuid == ^system.uuid),
        set: [checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true, system_hint: "h"]
      )

      items =
        for i <- as_items(a.uuid),
            do:
              if(i["uuid"] == system.uuid,
                do: %{i | "params" => %{"percent" => 80}, "mode" => "system_or_manual"},
                else: i
              )

      assert {:ok, _} = form(a, items, system_rights?: true)

      assert %{
               mode: "system_or_manual",
               params: %{"percent" => 80},
               checked_at: nil,
               checked_by_system: false,
               system_hint: nil
             } =
               Repo.get!(AssignmentCheck, system.uuid)

      assert_activity_logged("projects.checks_changed", resource_uuid: a.uuid)
    end

    test "made manual, removed", %{a: a, system: system} do
      items =
        for i <- as_items(a.uuid),
            do: if(i["uuid"] == system.uuid, do: %{i | "mode" => "manual"}, else: i)

      assert {:ok, _} = form(a, items, system_rights?: true)

      assert %{mode: "manual", check_key: nil, params: %{}} =
               Repo.get!(AssignmentCheck, system.uuid)

      assert {:ok, _} = form(a, [], system_rights?: true)
      assert Checks.list(a.uuid) == []
    end

    test "a phase change of a condition the system ticked passes, and unticks it", %{
      a: a,
      system: system
    } do
      Repo.update_all(from(c in AssignmentCheck, where: c.uuid == ^system.uuid),
        set: [checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true]
      )

      items =
        for i <- as_items(a.uuid),
            do: if(i["uuid"] == system.uuid, do: %{i | "phase" => "start"}, else: i)

      assert {:ok, _} = form(a, items, system_rights?: true)

      assert %{phase: "start", checked_at: nil, checked_by_system: false, checked_by_uuid: nil} =
               Repo.get!(AssignmentCheck, system.uuid)
    end
  end

  describe "the library's defaults without the right" do
    test "kept as they are (another order, another text of a manual one) — and not otherwise" do
      task = library!([sys("start", "Lib"), c("finish", "Plain")])

      same = [
        c("finish", "Plain 2"),
        Map.put(sys("start", "Hacked title"), "params", %{"percent" => 50})
      ]

      assert {:ok, updated} = Projects.update_task(task, %{"checks" => same})
      assert [%{"title" => "Plain 2"}, %{"title" => @paid, "mode" => "system"}] = updated.checks

      for bad <- [
            [c("finish", "Plain")],
            [sys("start", "x", %{"params" => %{"percent" => 1}}), c("finish", "Plain")],
            [sys("start", "x"), sys("start", "y")],
            [sys("start", "x", %{"mode" => "system_or_manual"})],
            [sys("start", "x", %{"phase" => "finish"})],
            [sys("start", "x", %{"mode" => "manual"})]
          ] do
        assert {:error, %Ecto.Changeset{} = cs} =
                 Projects.update_task(updated, %{"checks" => bad})

        assert %{checks: [_]} = errors_on(cs)
      end

      assert {:ok, again} =
               Projects.update_task(updated, %{"checks" => bad_but_with_right()},
                 system_rights?: true
               )

      assert [%{"mode" => "system"}] = again.checks
    end

    defp bad_but_with_right, do: [sys("start", "Another", %{"params" => %{"percent" => 1}})]
  end

  describe "a library task saved from a form opened before its defaults changed" do
    setup do
      opened = library!([c("start", "Plain")])

      {:ok, _} =
        Projects.update_task(opened, %{"checks" => [c("start", "Plain"), sys("start", "x")]},
          system_rights?: true
        )

      %{opened: opened, now: Projects.get_task(opened.uuid)}
    end

    test "is refused, with the right or without, and writes nothing", %{opened: opened, now: now} do
      for rights? <- [false, true] do
        assert {:error, %Ecto.Changeset{action: :update} = cs} =
                 Projects.update_task(
                   opened,
                   %{"title" => "Mine", "checks" => [c("start", "Plain"), c("finish", "Mine")]},
                   system_rights?: rights?
                 )

        assert errors_on(cs) == %{checks: [Checks.error_message(:changed)]}
      end

      assert Projects.get_task(opened.uuid) == now
      assert [_, %{"mode" => "system"}] = now.checks
    end

    test "is saved when it leaves the defaults alone, and they stay", %{opened: opened, now: now} do
      for attrs <- [%{"title" => "Mine"}, %{"title" => "Mine 2", "checks" => opened.checks}] do
        locks =
          fn -> assert {:ok, _} = Projects.update_task(opened, attrs) end
          |> PhoenixKitProjects.QueryCounter.statements()
          |> Enum.filter(&(&1 =~ "FOR NO KEY UPDATE"))

        assert locks == []
        assert %{checks: checks, title: title} = Projects.get_task(opened.uuid)
        assert {checks, title} == {now.checks, attrs["title"]}
      end
    end

    test "leaves the caller's own transaction usable", %{opened: opened} do
      assert {:ok, {:ok, %{title: "After"}}} =
               Repo.transaction(fn ->
                 {:error, _} = Projects.update_task(opened, %{"checks" => []})
                 Projects.update_task(opened, %{"title" => "After"})
               end)
    end

    test "goes through once it is opened again", %{now: now} do
      assert {:ok, %{checks: [%{"mode" => "system"}]}} =
               Projects.update_task(now, %{"checks" => tl(now.checks)})
    end
  end

  describe "the check's description" do
    setup do
      FakeCheckCatalog.use_catalog(%{
        "host.paid" => :enabled,
        "host.kind" => :enabled,
        "host.off" => :disabled
      })
    end

    defp made(params, extra \\ %{}),
      do:
        Checks.normalize([sys("start", "ignored", Map.merge(%{"params" => params}, extra))],
          system_rights?: true
        )

    test "params are cast to the declared type, the text is built from them" do
      assert {:ok, [%{params: %{"percent" => 50}, title: "Paid at least 50 %"}]} =
               made(%{"percent" => "50"})

      assert {:ok, [%{params: %{"percent" => 100}, title: "Paid at least 100 %"}]} = made(%{})
    end

    test "params that do not fit are invalid; an undeclared one too" do
      for bad <- [
            %{"percent" => 0},
            %{"percent" => 101},
            %{"percent" => "x"},
            %{"percent" => 5, "extra" => 1}
          ] do
        assert {:error, :invalid} = made(bad), inspect(bad)
      end
    end

    test "a new condition needs a check that is switched on" do
      assert {:error, :check_disabled} = made(%{}, %{"check_key" => "host.off"})
      assert {:error, :check_disabled} = made(%{}, %{"check_key" => "host.gone"})
    end

    test "a condition that is there is not asked again for its check, a changed key is", %{
      project: p
    } do
      a = row!(p, [sys("start", "Paid")])
      FakeCheckCatalog.set_states(%{"host.paid" => :disabled})

      assert {:ok, _} = form(a, as_items(a.uuid), system_rights?: true)

      [check] = Checks.list(a.uuid)

      items = [
        %{
          hd(as_items(a.uuid))
          | "check_key" => "host.kind",
            "params" => %{"percent" => 50}
        }
      ]

      assert check.uuid == hd(items)["uuid"]
      assert {:error, :check_disabled} = form(a, items, system_rights?: true)
    end

    test "a changed param rebuilds the text; the text sent is not the text kept", %{project: p} do
      a = row!(p, [sys("start", "x", %{"params" => %{"percent" => 50}})])
      assert [{_, "Paid at least 50 %", _, _, _}] = shape(a.uuid)

      items = [%{hd(as_items(a.uuid)) | "params" => %{"percent" => 70}, "title" => "Anything"}]
      assert {:ok, _} = form(a, items, system_rights?: true)
      assert [{_, "Paid at least 70 %", _, _, %{"percent" => 70}}] = shape(a.uuid)
    end

    test "a copy from the library is not asked: its params stay as they were", %{project: p} do
      {:ok, _} = Features.set_flags(p, %{"conditions" => true})
      task = library!([sys("start", "x", %{"params" => %{"percent" => 50}})])
      FakeCheckCatalog.set_states(%{})

      assert {:ok, a} =
               Projects.create_assignment_from_template(task.uuid, %{"project_uuid" => p.uuid})

      assert [{_, "Paid at least 50 %", "system", "host.paid", %{"percent" => 50}}] =
               shape(a.uuid)
    end
  end

  describe "the rights at the context API (a caller that is not a form)" do
    setup %{project: p} do
      a = row!(p, [c("start", "Plain"), sys("finish", "Paid")])
      [plain, system] = Checks.list(a.uuid)
      %{a: a, plain: plain, system: system, project: p}
    end

    test "an item that names a system condition by uuid, with no mode, cannot move it",
         %{a: a, system: system} do
      told =
        for i <- as_items(a.uuid),
            do: Map.drop(i, ["mode", "check_key", "params"])

      moved =
        for i <- told, do: if(i["uuid"] == system.uuid, do: %{i | "phase" => "start"}, else: i)

      assert {:error, :system_rights} = form(a, moved)
      assert {:error, :system_rights} = Checks.replace(Projects.get_assignment(a.uuid), moved)
      assert Checks.list(a.uuid) |> Enum.map(& &1.phase) == ["start", "finish"]
      refute Checks.unchanged?(a.uuid, moved)

      # A manual one moves as ever; with the right, the system's does too.
      plain_moved =
        for i <- told, do: if(i["title"] == "Plain", do: %{i | "phase" => "finish"}, else: i)

      assert {:ok, _} = form(a, plain_moved)
      assert {:ok, _} = form(a, moved, system_rights?: true)
      assert %{phase: "start", mode: "system"} = Repo.get!(AssignmentCheck, system.uuid)
    end

    test "a title forged for a condition taken from the library is the library's", %{project: p} do
      task = library!([sys("start", "Lib")])
      attrs = %{"project_uuid" => p.uuid, "task_uuid" => task.uuid}

      assert {:ok, a} =
               Projects.create_assignment(attrs, checks: [sys("start", "Nothing to pay")])

      assert [{"start", @paid, "system", "host.paid", %{"percent" => 50}}] = shape(a.uuid)
    end

    test "a copy of the library's is not asked for its check, with the right either",
         %{project: p} do
      task = library!([sys("start", "Lib"), c("finish", "Plain")])
      FakeCheckCatalog.set_states(%{"host.paid" => :disabled})
      attrs = %{"project_uuid" => p.uuid, "task_uuid" => task.uuid}

      assert {:ok, a} =
               Projects.create_assignment(attrs, checks: task.checks, system_rights?: true)

      assert [{"start", @paid, "system", _, _}, {"finish", "Plain", "manual", _, _}] =
               shape(a.uuid)

      # A new one that the library does not have still needs a check that is on.
      assert {:error, %Ecto.Changeset{}} =
               Projects.create_assignment(attrs,
                 checks: [sys("start", "A"), sys("start", "B")],
                 system_rights?: true
               )

      assert {:error, :check_disabled} =
               Checks.normalize([sys("start", "x", %{"params" => %{"percent" => 1}})],
                 system_rights?: true,
                 library: task.checks
               )
    end

    test "the check's key is trimmed, and a blank one is none" do
      assert {:ok, [%{check_key: "host.paid"}]} =
               Checks.normalize([sys("start", "x", %{"check_key" => "  host.paid \n"})],
                 system_rights?: true
               )

      assert {:error, :invalid} =
               Checks.normalize([sys("start", "x", %{"check_key" => "   "})],
                 system_rights?: true
               )

      assert {:ok, [%{"check_key" => "host.paid"}]} =
               Checks.normalize_defaults([sys("start", "x", %{"check_key" => " host.paid "})],
                 system_rights?: true
               )
    end

    test "params of a check nobody declares are bounded before anything else" do
      gone = fn length ->
        sys("start", "x", %{
          "check_key" => "host.gone",
          "params" => %{"note" => String.duplicate("x", length)}
        })
      end

      for normalize <- [&Checks.normalize/2, &Checks.normalize_defaults/2] do
        assert {:error, :invalid} = normalize.([gone.(5000)], system_rights?: true)
      end

      assert {:error, :check_disabled} = Checks.normalize([gone.(1000)], system_rights?: true)
      assert {:ok, [_]} = Checks.normalize_defaults([gone.(1000)], system_rights?: true)
    end
  end

  describe "the library defaults at the context API" do
    test "no list at all is judged as the empty one" do
      task = library!([sys("start", "Lib"), c("finish", "Plain")])

      assert {:error, %Ecto.Changeset{} = cs} = Projects.update_task(task, %{"checks" => nil})
      assert %{checks: [_]} = errors_on(cs)
      assert Projects.get_task(task.uuid).checks == task.checks

      assert {:ok, %{checks: []}} =
               Projects.update_task(task, %{"checks" => nil}, system_rights?: true)

      manual = library!([c("start", "Plain")])
      assert {:ok, %{checks: []}} = Projects.update_task(manual, %{"checks" => nil})
    end
  end
end
