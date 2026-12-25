defmodule PhoenixKitProjects.Integration.MigrationsSchemaTest do
  @moduledoc """
  Pins the module-owned migration chain's protocol surface
  (`PhoenixKitProjects.Migrations.Schema`).

  Full-chain idempotency is proven structurally on every test boot:
  `test_helper.exs` runs `Schema.up/1` (via the version-keyed migrator
  wrapper) AFTER core's `ensure_current/2` already built the tables, so a
  non-idempotent statement would crash the boot before any test runs. These
  tests cover the version-resolution contract on top of that.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query

  alias Ecto.Migration.Runner
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.Migrations.Schema
  alias PhoenixKitProjects.Test.Repo, as: TestRepo
  alias PhoenixKitProjects.Test.SchemaMigration

  # document_creator links a document to a project but does not depend on
  # this package: its chain skips the key while `phoenix_kit_projects` is
  # missing and still stamps itself current. Where it ran first (a fresh
  # install replaying a host's history), this chain adds the key. Without the
  # documents table (this suite's boot) it must do nothing and not fail.
  test "the chain adds document_creator's project key when that table is there" do
    TestRepo.query!("""
    CREATE TABLE public.phoenix_kit_doc_documents (uuid uuid PRIMARY KEY, project_uuid uuid)
    """)

    Runner.run(
      TestRepo,
      TestRepo.config(),
      1,
      SchemaMigration,
      :forward,
      :up,
      :up,
      log: false
    )

    assert %{rows: [[1]]} =
             TestRepo.query!("""
             SELECT count(*) FROM pg_constraint
             WHERE conrelid = 'public.phoenix_kit_doc_documents'::regclass
               AND conname = 'phoenix_kit_doc_documents_project_uuid_fkey'
               AND confrelid = 'public.phoenix_kit_projects'::regclass
             """)
  end

  # A host that already lost the key keeps documents pointing at projects
  # deleted since (nothing set them to NULL). Those references are cleared,
  # as the key's ON DELETE SET NULL would have done, instead of failing the
  # whole projects migration on the key's check.
  test "a document pointing at a deleted project does not stop the key" do
    TestRepo.query!("""
    CREATE TABLE public.phoenix_kit_doc_documents (uuid uuid PRIMARY KEY, project_uuid uuid)
    """)

    dangling = Ecto.UUID.generate()

    TestRepo.query!(
      "INSERT INTO public.phoenix_kit_doc_documents (uuid, project_uuid) VALUES ($1, $2)",
      [Ecto.UUID.dump!(Ecto.UUID.generate()), Ecto.UUID.dump!(dangling)]
    )

    Runner.run(TestRepo, TestRepo.config(), 1, SchemaMigration, :forward, :up, :up, log: false)

    assert %{rows: [[nil]]} =
             TestRepo.query!("SELECT project_uuid FROM public.phoenix_kit_doc_documents")

    assert %{rows: [[1]]} =
             TestRepo.query!("""
             SELECT count(*) FROM pg_constraint
             WHERE conname = 'phoenix_kit_doc_documents_project_uuid_fkey'
             """)
  end

  # A host's replay reaches this chain with neither package's tables built
  # (core 3.x no longer creates them). `test_helper.exs` builds them itself, so
  # booting the suite proves nothing about it: take two away and ask the chain.
  test "the chain builds staff's and entities' tables when they are missing" do
    TestRepo.query!("DROP TABLE public.phoenix_kit_staff_teams CASCADE")
    TestRepo.query!("DROP TABLE public.phoenix_kit_entity_data CASCADE")

    Runner.run(TestRepo, TestRepo.config(), 1, SchemaMigration, :forward, :up, :up, log: false)

    assert %{rows: [["phoenix_kit_staff_teams", "phoenix_kit_entity_data"]]} =
             TestRepo.query!("""
             SELECT to_regclass('public.phoenix_kit_staff_teams')::text,
                    to_regclass('public.phoenix_kit_entity_data')::text
             """)
  end

  # `up/1` can add this key, and it points at the table a full `down/1` drops.
  test "a full down takes document_creator's key off, and keeps the documents" do
    TestRepo.query!("""
    CREATE TABLE public.phoenix_kit_doc_documents (uuid uuid PRIMARY KEY, project_uuid uuid)
    """)

    Runner.run(TestRepo, TestRepo.config(), 1, SchemaMigration, :forward, :up, :up, log: false)

    Runner.run(TestRepo, TestRepo.config(), 1, SchemaMigration, :forward, :down, :down,
      log: false
    )

    assert %{rows: [[nil, "phoenix_kit_doc_documents"]]} =
             TestRepo.query!("""
             SELECT to_regclass('public.phoenix_kit_projects')::text,
                    to_regclass('public.phoenix_kit_doc_documents')::text
             """)

    assert %{rows: [[0]]} =
             TestRepo.query!("""
             SELECT count(*) FROM pg_constraint
             WHERE conname = 'phoenix_kit_doc_documents_project_uuid_fkey'
             """)
  end

  test "migration_module/0 points at the chain" do
    assert PhoenixKitProjects.migration_module() == Schema
  end

  test "current_version/0 is a positive integer" do
    assert is_integer(Schema.current_version())
    assert Schema.current_version() >= 1
  end

  test "runtime version resolves to current after boot (marker stamped)" do
    assert Schema.migrated_version_runtime() == Schema.current_version()
    assert Schema.migrated_version_runtime(prefix: "public") == Schema.current_version()
  end

  test "a marker-less existing table reads as V1 (core-chain-built install)" do
    # Sandbox transaction — the comment change rolls back after the test.
    TestRepo.query!("COMMENT ON TABLE public.phoenix_kit_projects IS NULL")
    assert Schema.migrated_version_runtime() == 1
  end

  test "a foreign/garbled marker reads as V1, never crashes" do
    TestRepo.query!("COMMENT ON TABLE public.phoenix_kit_projects IS 'someone elses note'")
    assert Schema.migrated_version_runtime() == 1

    TestRepo.query!("COMMENT ON TABLE public.phoenix_kit_projects IS 'pkp_schema:garbage'")
    assert Schema.migrated_version_runtime() == 1
  end

  test "an absent table reads as V0" do
    # Point resolution at a schema where the table genuinely doesn't exist.
    assert Schema.migrated_version_runtime(prefix: "no_such_schema") == 0
  end

  test "a future marker round-trips" do
    TestRepo.query!("COMMENT ON TABLE public.phoenix_kit_projects IS 'pkp_schema:7'")
    assert Schema.migrated_version_runtime() == 7
  end

  # V30: several assignees on projects and library tasks. DDL is
  # transactional, so each test runs the chain's real `up`/`down` through
  # Ecto.Migrator inside the test's sandbox transaction and everything rolls
  # back with it.
  describe "V30 (several assignees on projects and library tasks)" do
    alias PhoenixKitProjects.Schemas.{Project, ProjectAssignee, Task, TaskDefaultAssignee}
    alias PhoenixKitStaff.Schemas.{Department, Person, Team}

    defmodule UpV30 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.up(prefix: "public")
      def down, do: :ok
    end

    defmodule DownV30 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.down(prefix: "public", version: 29)
      def down, do: :ok
    end

    # No migration lock: it would hold the sandbox's one connection while the
    # migration's own process asks for it.
    defp run!(module) do
      # The holders' references are deferred; DDL on a table with pending
      # trigger events is refused.
      TestRepo.query!("SET CONSTRAINTS ALL IMMEDIATE")
      version = System.unique_integer([:positive]) + 10_000_000
      Ecto.Migrator.up(TestRepo, version, module, log: false, migration_lock: false)
    end

    defp person!(name) do
      {:ok, user} =
        Auth.register_user(%{
          "email" => "mig-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      TestRepo.insert!(%Person{user_uuid: user.uuid, status: "active", name: name})
    end

    defp subjects do
      n = System.unique_integer([:positive])
      dept = TestRepo.insert!(%Department{name: "Dept #{n}"})
      team = TestRepo.insert!(%Team{name: "Team #{n}", department_uuid: dept.uuid})
      ann = person!("Ann #{n}")
      bob = person!("Bob #{n}")
      %{dept: dept, team: team, ann: ann, bob: bob}
    end

    defp rows(schema, fk, uuid),
      do: TestRepo.all(from(r in schema, where: field(r, ^fk) == ^uuid, order_by: r.position))

    # A holder as it was before V30: only its single column, no rows.
    defp legacy_project(cols) do
      project = fixture_project()
      TestRepo.delete_all(from(r in ProjectAssignee, where: r.project_uuid == ^project.uuid))

      if cols != [],
        do: TestRepo.update_all(from(p in Project, where: p.uuid == ^project.uuid), set: cols)

      project
    end

    test "up backfills one row for a holder with exactly one old column, and leaves the rest" do
      s = subjects()
      one_person = legacy_project(assigned_person_uuid: s.ann.uuid)
      one_team = legacy_project(assigned_team_uuid: s.team.uuid)
      nobody = legacy_project([])

      # Already has rows (two of them, mirror empty): left as it is.
      two = fixture_project()

      TestRepo.insert_all(ProjectAssignee, [
        %{project_uuid: two.uuid, person_uuid: s.ann.uuid, position: 0},
        %{project_uuid: two.uuid, person_uuid: s.bob.uuid, position: 1}
      ])

      task = fixture_task()

      TestRepo.update_all(from(t in Task, where: t.uuid == ^task.uuid),
        set: [default_assigned_department_uuid: s.dept.uuid]
      )

      TestRepo.delete_all(from(r in TaskDefaultAssignee, where: r.task_uuid == ^task.uuid))

      assert :ok = run!(UpV30) |> then(fn _ -> :ok end)

      assert [%{person_uuid: p, position: 0}] =
               rows(ProjectAssignee, :project_uuid, one_person.uuid)

      assert p == s.ann.uuid

      assert [%{team_uuid: t}] = rows(ProjectAssignee, :project_uuid, one_team.uuid)
      assert t == s.team.uuid

      assert rows(ProjectAssignee, :project_uuid, nobody.uuid) == []

      assert Enum.map(rows(ProjectAssignee, :project_uuid, two.uuid), & &1.person_uuid) ==
               [s.ann.uuid, s.bob.uuid]

      assert [%{department_uuid: d}] = rows(TaskDefaultAssignee, :task_uuid, task.uuid)
      assert d == s.dept.uuid
    end

    test "up again changes nothing" do
      s = subjects()
      project = legacy_project(assigned_person_uuid: s.ann.uuid)

      run!(UpV30)
      before = rows(ProjectAssignee, :project_uuid, project.uuid)
      run!(UpV30)

      assert rows(ProjectAssignee, :project_uuid, project.uuid) == before
    end

    test "up recreates a missing table and fills it from the old columns" do
      s = subjects()
      project = legacy_project(assigned_person_uuid: s.ann.uuid)
      TestRepo.query!("DROP TABLE phoenix_kit_project_assignees")

      run!(UpV30)

      assert [%{person_uuid: p}] = rows(ProjectAssignee, :project_uuid, project.uuid)
      assert p == s.ann.uuid
    end

    test "down refuses while a project has several assignees" do
      s = subjects()
      project = fixture_project()

      TestRepo.insert_all(ProjectAssignee, [
        %{project_uuid: project.uuid, person_uuid: s.ann.uuid, position: 0},
        %{project_uuid: project.uuid, person_uuid: s.bob.uuid, position: 1}
      ])

      assert_raise Postgrex.Error, ~r/several assignees/, fn -> run!(DownV30) end

      assert TestRepo.query!("SELECT to_regclass('phoenix_kit_project_assignees')").rows != [
               [nil]
             ]
    end

    test "down puts the one assignee back in the old column and drops the tables" do
      s = subjects()
      project = fixture_project()
      # The row says Ann; the old column went stale (empty).
      TestRepo.insert_all(ProjectAssignee, [
        %{project_uuid: project.uuid, person_uuid: s.ann.uuid, position: 0}
      ])

      TestRepo.update_all(from(p in Project, where: p.uuid == ^project.uuid),
        set: [assigned_person_uuid: nil]
      )

      run!(DownV30)

      assert TestRepo.get!(Project, project.uuid).assigned_person_uuid == s.ann.uuid

      assert TestRepo.query!("SELECT to_regclass('phoenix_kit_project_assignees')").rows == [
               [nil]
             ]

      assert TestRepo.query!("SELECT to_regclass('phoenix_kit_project_task_assignees')").rows ==
               [[nil]]
    end
  end

  # V31: the conditions of a task and a library task's default list. As with
  # V30, the chain's real `up`/`down` run through Ecto.Migrator inside the
  # test's sandbox transaction and roll back with it.
  describe "V31 (conditions of a task)" do
    defmodule UpV31 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.up(prefix: "public")
      def down, do: :ok
    end

    defmodule DownV31 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.down(prefix: "public", version: 30)
      def down, do: :ok
    end

    defp run31!(module) do
      version = System.unique_integer([:positive]) + 20_000_000
      Ecto.Migrator.up(TestRepo, version, module, log: false, migration_lock: false)
    end

    defp exists?(name),
      do: TestRepo.query!("SELECT to_regclass('#{name}')").rows != [[nil]]

    defp task_row do
      project = fixture_project()
      task = fixture_task()

      {:ok, a} =
        PhoenixKitProjects.Projects.create_assignment(%{
          "project_uuid" => project.uuid,
          "task_uuid" => task.uuid
        })

      a
    end

    defp insert_check(assignment_uuid, extra \\ %{}) do
      row =
        Map.merge(
          %{
            uuid: UUIDv7.generate(),
            assignment_uuid: assignment_uuid,
            phase: "start",
            title: "Measured",
            position: 0,
            inserted_at: ~U[2026-12-17 10:00:00Z],
            updated_at: ~U[2026-12-17 10:00:00Z]
          },
          extra
        )

      TestRepo.insert_all(PhoenixKitProjects.Schemas.AssignmentCheck, [row])
      row.uuid
    end

    test "the chain is at V31 and the table and the column are there" do
      assert Schema.current_version() >= 31
      assert exists?("phoenix_kit_project_assignment_checks")

      assert %{rows: [["jsonb", "NO", "'[]'::jsonb"]]} =
               TestRepo.query!("""
               SELECT data_type, is_nullable, column_default FROM information_schema.columns
               WHERE table_name = 'phoenix_kit_project_tasks' AND column_name = 'checks'
               """)
    end

    test "the table refuses a phase, a text and a tick that the rules do not know" do
      a = task_row()

      assert_raise Postgrex.Error, ~r/phase_check/, fn ->
        insert_check(a.uuid, %{phase: "middle"})
      end

      assert_raise Postgrex.Error, ~r/title_check/, fn -> insert_check(a.uuid, %{title: ""}) end

      assert_raise Postgrex.Error, ~r/title_check/, fn ->
        insert_check(a.uuid, %{title: String.duplicate("x", 201)})
      end

      # Who ticked, without when, is not a tick.
      assert_raise Postgrex.Error, ~r/checked_check/, fn ->
        insert_check(a.uuid, %{checked_by_uuid: Ecto.UUID.generate()})
      end

      # The longest text, and a tick by someone who is not a user (no foreign key).
      insert_check(a.uuid, %{title: String.duplicate("x", 200)})

      insert_check(a.uuid, %{
        checked_at: ~U[2026-12-17 10:00:00Z],
        checked_by_uuid: Ecto.UUID.generate(),
        checked_by_key_uuid: Ecto.UUID.generate()
      })
    end

    test "deleting the task takes its conditions" do
      a = task_row()
      insert_check(a.uuid)

      TestRepo.delete_all(
        from(x in PhoenixKitProjects.Schemas.Assignment, where: x.uuid == ^a.uuid)
      )

      assert TestRepo.aggregate(PhoenixKitProjects.Schemas.AssignmentCheck, :count) == 0
    end

    test "up again changes nothing, and recreates a missing table" do
      a = task_row()
      uuid = insert_check(a.uuid)

      run31!(UpV31)
      run31!(UpV31)

      assert [^uuid] =
               TestRepo.all(from(c in PhoenixKitProjects.Schemas.AssignmentCheck, select: c.uuid))

      TestRepo.query!("DROP TABLE phoenix_kit_project_assignment_checks")
      run31!(UpV31)
      assert exists?("phoenix_kit_project_assignment_checks")
    end

    test "down refuses while a condition exists" do
      insert_check(task_row().uuid)

      assert_raise Postgrex.Error, ~r/V31 down: some tasks have conditions/, fn ->
        run31!(DownV31)
      end

      assert exists?("phoenix_kit_project_assignment_checks")
    end

    test "down refuses while a library task has default conditions" do
      task = fixture_task()

      TestRepo.query!(
        ~s|UPDATE phoenix_kit_project_tasks SET checks = '[{"phase":"start","title":"x"}]' WHERE uuid = $1|,
        [Ecto.UUID.dump!(task.uuid)]
      )

      assert_raise Postgrex.Error, ~r/V31 down: some library tasks have default conditions/, fn ->
        run31!(DownV31)
      end
    end

    test "down with nothing in them drops the table and the column" do
      run31!(DownV31)

      refute exists?("phoenix_kit_project_assignment_checks")

      assert %{rows: [[0]]} =
               TestRepo.query!("""
               SELECT count(*) FROM information_schema.columns
               WHERE table_name = 'phoenix_kit_project_tasks' AND column_name = 'checks'
               """)
    end
  end

  # V32: a condition the system answers. As with V30 and V31, the chain's real
  # `up`/`down` run through Ecto.Migrator inside the test's sandbox
  # transaction and roll back with it.
  describe "V32 (conditions the system answers)" do
    defmodule UpV32 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.up(prefix: "public")
      def down, do: :ok
    end

    defmodule DownV32 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.down(prefix: "public", version: 31)
      def down, do: :ok
    end

    defmodule DownV30FromV32 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.down(prefix: "public", version: 30)
      def down, do: :ok
    end

    alias PhoenixKitProjects.Schemas.AssignmentCheck

    defp run32!(module) do
      version = System.unique_integer([:positive]) + 30_000_000
      Ecto.Migrator.up(TestRepo, version, module, log: false, migration_lock: false)
    end

    defp column(name) do
      TestRepo.query!("""
      SELECT data_type, is_nullable, column_default FROM information_schema.columns
      WHERE table_name = 'phoenix_kit_project_assignment_checks' AND column_name = '#{name}'
      """).rows
    end

    defp system_row(extra \\ %{}),
      do: Map.merge(%{mode: "system", check_key: "host.paid"}, extra)

    test "the chain is at V32 and the six columns are there with their defaults" do
      assert Schema.current_version() >= 32
      assert [["text", "NO", "'manual'::text"]] = column("mode")
      assert [["text", "YES", nil]] = column("check_key")
      assert [["jsonb", "NO", "'{}'::jsonb"]] = column("params")
      assert [["boolean", "NO", "false"]] = column("checked_by_system")
      assert [["text", "YES", nil]] = column("system_hint")
      assert [["timestamp with time zone", "YES", nil]] = column("system_asked_at")
    end

    test "a row made the old way is a manual condition" do
      uuid = insert_check(task_row().uuid)

      assert %AssignmentCheck{
               mode: "manual",
               check_key: nil,
               params: %{},
               checked_by_system: false
             } =
               TestRepo.get!(AssignmentCheck, uuid)
    end

    test "the table refuses a mode, a key, a hint and params the rules do not know" do
      a = task_row()

      assert_raise Postgrex.Error, ~r/mode_check/, fn ->
        insert_check(a.uuid, system_row(%{mode: "robot"}))
      end

      # A condition the system answers names its check; a manual one needs none.
      assert_raise Postgrex.Error, ~r/key_check/, fn ->
        insert_check(a.uuid, %{mode: "system"})
      end

      assert_raise Postgrex.Error, ~r/key_check/, fn ->
        insert_check(a.uuid, %{mode: "system_or_manual"})
      end

      insert_check(a.uuid, %{mode: "manual", check_key: nil})

      assert_raise Postgrex.Error, ~r/key_len_check/, fn ->
        insert_check(a.uuid, system_row(%{check_key: String.duplicate("k", 101)}))
      end

      insert_check(a.uuid, system_row(%{check_key: String.duplicate("k", 100)}))

      assert_raise Postgrex.Error, ~r/hint_len_check/, fn ->
        insert_check(a.uuid, system_row(%{system_hint: String.duplicate("h", 65)}))
      end

      insert_check(a.uuid, system_row(%{system_hint: String.duplicate("h", 64)}))

      assert_raise Postgrex.Error, ~r/params_check/, fn ->
        TestRepo.query!(
          "INSERT INTO phoenix_kit_project_assignment_checks (assignment_uuid, phase, title, mode, check_key, params) VALUES ($1, 'start', 'x', 'system', 'k', '[]')",
          [Ecto.UUID.dump!(a.uuid)]
        )
      end
    end

    test "a tick of the system has no person and no key, and a tick has a time" do
      a = task_row()
      at = ~U[2026-12-21 10:00:00Z]

      # Both writers of a tick at once are no tick.
      assert_raise Postgrex.Error, ~r/system_tick_check/, fn ->
        insert_check(
          a.uuid,
          system_row(%{
            checked_at: at,
            checked_by_system: true,
            checked_by_uuid: Ecto.UUID.generate()
          })
        )
      end

      assert_raise Postgrex.Error, ~r/system_tick_check/, fn ->
        insert_check(
          a.uuid,
          system_row(%{
            checked_at: at,
            checked_by_system: true,
            checked_by_key_uuid: Ecto.UUID.generate()
          })
        )
      end

      # "The system ticked" without a time is no tick either.
      assert_raise Postgrex.Error, ~r/checked_check/, fn ->
        insert_check(a.uuid, system_row(%{checked_by_system: true}))
      end

      insert_check(a.uuid, system_row(%{checked_at: at, checked_by_system: true}))
    end

    test "up again changes nothing, the system's rows and ticks stay" do
      a = task_row()

      uuid =
        insert_check(
          a.uuid,
          system_row(%{
            checked_at: ~U[2026-12-21 10:00:00Z],
            checked_by_system: true,
            system_hint: "awaiting",
            params: %{"percent" => 50}
          })
        )

      run32!(UpV32)
      run32!(UpV32)

      assert %AssignmentCheck{
               mode: "system",
               check_key: "host.paid",
               params: %{"percent" => 50},
               checked_by_system: true,
               system_hint: "awaiting"
             } = TestRepo.get!(AssignmentCheck, uuid)
    end

    test "down to V31 with nothing of the system's drops the columns and the new rules" do
      a = task_row()
      uuid = insert_check(a.uuid, %{checked_at: ~U[2026-12-21 10:00:00Z]})

      run32!(DownV32)

      for name <- ~w(mode check_key params checked_by_system system_hint system_asked_at),
          do: assert(column(name) == [])

      # The V31 rule is back: who without when is no tick, a person's tick is.
      assert_raise Postgrex.Error, ~r/checked_check/, fn ->
        TestRepo.query!(
          "INSERT INTO phoenix_kit_project_assignment_checks (assignment_uuid, phase, title, checked_by_uuid) VALUES ($1, 'start', 'x', $2)",
          [Ecto.UUID.dump!(a.uuid), Ecto.UUID.dump!(Ecto.UUID.generate())]
        )
      end

      assert exists_check?(uuid)

      # And up again brings the V32 shape back, the row with it.
      run32!(UpV32)
      assert [["text", "NO", "'manual'::text"]] = column("mode")
      assert %AssignmentCheck{mode: "manual"} = TestRepo.get!(AssignmentCheck, uuid)
    end

    defp exists_check?(uuid),
      do: TestRepo.exists?(from(c in AssignmentCheck, where: c.uuid == ^uuid))

    test "down refuses while a condition is the system's" do
      insert_check(task_row().uuid, system_row())

      assert_raise Postgrex.Error, ~r/V32 down: some conditions are checked by the system/, fn ->
        run32!(DownV32)
      end

      assert [["text", "NO", "'manual'::text"]] = column("mode")
    end

    test "down refuses for a system_or_manual condition too" do
      insert_check(
        task_row().uuid,
        %{mode: "system_or_manual", check_key: "host.paid"}
      )

      assert_raise Postgrex.Error, ~r/V32 down/, fn -> run32!(DownV32) end
    end

    test "down refuses while a library task has a default the system answers" do
      task = fixture_task()

      TestRepo.query!(
        ~s|UPDATE phoenix_kit_project_tasks SET checks = '[{"phase":"start","title":"x","mode":"system","check_key":"k"}]' WHERE uuid = $1|,
        [Ecto.UUID.dump!(task.uuid)]
      )

      assert_raise Postgrex.Error, ~r/V32 down: some library tasks have default conditions/, fn ->
        run32!(DownV32)
      end
    end

    test "a library default of a person's is no reason to refuse" do
      task = fixture_task()

      TestRepo.query!(
        ~s|UPDATE phoenix_kit_project_tasks SET checks = '[{"phase":"start","title":"x"},{"phase":"finish","title":"y","mode":"manual"}]' WHERE uuid = $1|,
        [Ecto.UUID.dump!(task.uuid)]
      )

      run32!(DownV32)
      assert column("mode") == []
    end

    test "down to V30 runs V32's guard and then V31's, with the table there or gone" do
      run32!(DownV30FromV32)

      refute exists?("phoenix_kit_project_assignment_checks")
      run32!(UpV32)
      assert exists?("phoenix_kit_project_assignment_checks")
      assert [["text", "NO", "'manual'::text"]] = column("mode")
    end
  end

  # V33: a step that may not be needed.
  describe "V33 (optional and skipped steps)" do
    defmodule UpV33 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.up(prefix: "public")
      def down, do: :ok
    end

    defmodule DownV33 do
      @moduledoc false
      use Ecto.Migration
      alias PhoenixKitProjects.Migrations.Schema
      def up, do: Schema.down(prefix: "public", version: 32)
      def down, do: :ok
    end

    defp run33!(module) do
      version = System.unique_integer([:positive]) + 33_000_000
      Ecto.Migrator.up(TestRepo, version, module, log: false, migration_lock: false)
    end

    defp step_columns do
      TestRepo.query!("""
      SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns
      WHERE table_name = 'phoenix_kit_project_assignments' AND column_name IN ('optional', 'skipped')
      ORDER BY column_name
      """).rows
    end

    defp skip_row!(uuid) do
      TestRepo.query!(
        "UPDATE phoenix_kit_project_assignments SET skipped = true WHERE uuid = $1",
        [
          Ecto.UUID.dump!(uuid)
        ]
      )
    end

    @columns [
      ["optional", "boolean", "NO", "false"],
      ["skipped", "boolean", "NO", "false"]
    ]

    test "the chain is at V33 and both columns default to false" do
      assert Schema.current_version() >= 33
      assert step_columns() == @columns
      run33!(UpV33)
      assert step_columns() == @columns
    end

    test "down drops them and up brings them back" do
      run33!(DownV33)
      assert step_columns() == []
      run33!(UpV33)
      assert step_columns() == @columns
    end

    test "down refuses while a row is skipped" do
      skip_row!(task_row().uuid)

      assert_raise Postgrex.Error, ~r/V33 down: some tasks are marked as not needed/, fn ->
        run33!(DownV33)
      end

      assert step_columns() == @columns
    end

    test "down refuses while a row is optional, though nothing is skipped" do
      TestRepo.query!(
        "UPDATE phoenix_kit_project_assignments SET optional = true WHERE uuid = $1",
        [Ecto.UUID.dump!(task_row().uuid)]
      )

      assert_raise Postgrex.Error, ~r/V33 down: some tasks are optional/, fn ->
        run33!(DownV33)
      end

      assert step_columns() == @columns
    end
  end
end
