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

  # V31: an event called off. Same sandboxed up/down as V30.
  describe "V31 (an event's cancelled_at)" do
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

    defp run_v31!(module) do
      TestRepo.query!("SET CONSTRAINTS ALL IMMEDIATE")
      version = System.unique_integer([:positive]) + 10_000_000
      Ecto.Migrator.up(TestRepo, version, module, log: false, migration_lock: false)
    end

    defp cancelled_column? do
      TestRepo.query!("""
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'phoenix_kit_project_events'
        AND column_name = 'cancelled_at'
      """).num_rows == 1
    end

    test "up adds the column and keeps a called-off mark on a replay; down drops it" do
      project = fixture_project()

      {:ok, event} =
        PhoenixKitProjects.ProjectEvents.create(project, %{
          title: "Visit",
          starts_at: ~U[2026-12-01 00:00:00Z]
        })

      {:ok, _} = PhoenixKitProjects.ProjectEvents.cancel(event)
      assert cancelled_column?()

      run_v31!(UpV31)
      assert PhoenixKitProjects.ProjectEvents.get(project.uuid, event.uuid).cancelled_at

      run_v31!(DownV31)
      refute cancelled_column?()

      run_v31!(UpV31)
      assert cancelled_column?()
    end
  end

  # V32: the request an Idempotency-Key was first used for. Same sandboxed
  # up/down as V31.
  describe "V32 (an idempotency row's request_hash)" do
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

    defp run_v32!(module) do
      TestRepo.query!("SET CONSTRAINTS ALL IMMEDIATE")
      version = System.unique_integer([:positive]) + 10_000_000
      Ecto.Migrator.up(TestRepo, version, module, log: false, migration_lock: false)
    end

    defp request_hash_column? do
      TestRepo.query!("""
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'phoenix_kit_project_api_idempotency'
        AND column_name = 'request_hash'
      """).num_rows == 1
    end

    test "up adds the column and keeps a stored hash on a replay; down drops it" do
      project = fixture_project()
      {:ok, key, _} = PhoenixKitProjects.ApiKeys.create(project, %{"name" => "k"})

      assert {:ok, 201, _} =
               PhoenixKitProjects.ApiKeys.idempotent(key, "v32", fn -> {201, %{}} end, "abc")

      assert request_hash_column?()

      run_v32!(UpV32)

      assert TestRepo.query!(
               "SELECT request_hash FROM phoenix_kit_project_api_idempotency WHERE idempotency_key = 'v32'"
             ).rows == [["abc"]]

      run_v32!(DownV32)
      refute request_hash_column?()

      run_v32!(UpV32)
      assert request_hash_column?()
    end
  end

  # V33: what a step can hold: its conditions, a library task's default list,
  # who answers a condition, and a step that may not be needed. As with V30,
  # the chain's real `up`/`down` run through Ecto.Migrator inside the test's
  # sandbox transaction and roll back with it.
  describe "V33 (conditions of a task, optional and skipped steps)" do
    alias PhoenixKitProjects.Schemas.Assignment
    alias PhoenixKitProjects.Schemas.AssignmentCheck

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

    defp exists?(name),
      do: TestRepo.query!("SELECT to_regclass('#{name}')").rows != [[nil]]

    defp column(table, name) do
      TestRepo.query!("""
      SELECT data_type, is_nullable, column_default FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = '#{table}' AND column_name = '#{name}'
      """).rows
    end

    defp check_column(name), do: column("phoenix_kit_project_assignment_checks", name)
    defp step_column(name), do: column("phoenix_kit_project_assignments", name)
    defp default_checks_column, do: column("phoenix_kit_project_tasks", "checks")

    defp assert_v33_shape do
      assert exists?("phoenix_kit_project_assignment_checks")
      assert exists?("phoenix_kit_project_assignment_checks_order_index")
      assert [["jsonb", "NO", "'[]'::jsonb"]] = default_checks_column()

      assert [["text", "NO", "'manual'::text"]] = check_column("mode")
      assert [["text", "YES", nil]] = check_column("check_key")
      assert [["jsonb", "NO", "'{}'::jsonb"]] = check_column("params")
      assert [["boolean", "NO", "false"]] = check_column("checked_by_system")
      assert [["text", "YES", nil]] = check_column("system_hint")
      assert [["timestamp with time zone", "YES", nil]] = check_column("system_asked_at")

      assert [["boolean", "NO", "false"]] = step_column("optional")
      assert [["boolean", "NO", "false"]] = step_column("skipped")
    end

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

      TestRepo.insert_all(AssignmentCheck, [row])
      row.uuid
    end

    defp system_row(extra),
      do: Map.merge(%{mode: "system", check_key: "host.paid"}, extra)

    defp set_step!(uuid, column) do
      TestRepo.query!(
        "UPDATE phoenix_kit_project_assignments SET #{column} = true WHERE uuid = $1",
        [Ecto.UUID.dump!(uuid)]
      )
    end

    test "the chain is at V33 and everything of it is there with its defaults" do
      assert Schema.current_version() >= 33
      assert_v33_shape()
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

    test "a condition that names nobody to answer it is a person's" do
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

    test "deleting the task takes its conditions" do
      a = task_row()
      insert_check(a.uuid)

      TestRepo.delete_all(from(x in Assignment, where: x.uuid == ^a.uuid))

      assert TestRepo.aggregate(AssignmentCheck, :count) == 0
    end

    test "up again changes nothing: the rows, the ticks and the marks stay" do
      a = task_row()
      set_step!(a.uuid, "skipped")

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

      run33!(UpV33)
      run33!(UpV33)

      assert %AssignmentCheck{
               mode: "system",
               check_key: "host.paid",
               params: %{"percent" => 50},
               checked_by_system: true,
               system_hint: "awaiting"
             } = TestRepo.get!(AssignmentCheck, uuid)

      assert TestRepo.get!(Assignment, a.uuid).skipped
      assert_v33_shape()
    end

    # `up` runs every step and does not ask the marker: a database whose
    # number is ahead of what it holds is made whole, and gets this chain's
    # number.
    test "up adds what is missing, whatever number the database bears" do
      TestRepo.query!("DROP TABLE phoenix_kit_project_assignment_checks")

      TestRepo.query!(
        "ALTER TABLE phoenix_kit_project_assignments DROP COLUMN optional, DROP COLUMN skipped"
      )

      ahead = Schema.current_version() + 1
      TestRepo.query!("COMMENT ON TABLE phoenix_kit_projects IS 'pkp_schema:#{ahead}'")

      run33!(UpV33)

      assert_v33_shape()
      assert Schema.migrated_version_runtime() == Schema.current_version()
    end

    test "down with nothing in them drops the table and the columns, up brings them back" do
      task_row()
      run33!(DownV33)

      refute exists?("phoenix_kit_project_assignment_checks")
      assert default_checks_column() == []
      assert step_column("optional") == []
      assert step_column("skipped") == []
      assert Schema.migrated_version_runtime() == 32

      # Again, with nothing left to drop.
      run33!(DownV33)

      run33!(UpV33)
      assert_v33_shape()
    end

    test "down refuses while a condition exists" do
      insert_check(task_row().uuid)

      assert_raise Postgrex.Error, ~r/V33 down: some tasks have conditions/, fn ->
        run33!(DownV33)
      end

      assert_v33_shape()
    end

    test "down refuses while a library task has default conditions" do
      TestRepo.query!(
        ~s|UPDATE phoenix_kit_project_tasks SET checks = '[{"phase":"start","title":"x"}]' WHERE uuid = $1|,
        [Ecto.UUID.dump!(fixture_task().uuid)]
      )

      assert_raise Postgrex.Error, ~r/V33 down: some library tasks have default conditions/, fn ->
        run33!(DownV33)
      end

      assert_v33_shape()
    end

    test "down refuses while a step is closed as not needed" do
      set_step!(task_row().uuid, "skipped")

      assert_raise Postgrex.Error, ~r/V33 down: some tasks are marked as not needed/, fn ->
        run33!(DownV33)
      end

      assert_v33_shape()
    end

    test "down refuses while a step is optional, though nothing is skipped" do
      set_step!(task_row().uuid, "optional")

      assert_raise Postgrex.Error, ~r/V33 down: some tasks are optional/, fn ->
        run33!(DownV33)
      end

      assert_v33_shape()
    end
  end

  # Two histories of this chain met: in one, V32 was what a step can hold (V33
  # above) and nothing had `request_hash`; in the other V32 is `request_hash`.
  # A database of either is made whole, whatever the number on it says.
  describe "a database whose V32 was another step" do
    alias __MODULE__.{DownV32, DownV33, UpV33}
    alias PhoenixKitProjects.Schemas.Assignment
    alias PhoenixKitProjects.Schemas.AssignmentCheck

    defp mark!(version),
      do: TestRepo.query!("COMMENT ON TABLE phoenix_kit_projects IS 'pkp_schema:#{version}'")

    defp assert_whole do
      assert request_hash_column?()
      assert_v33_shape()
      assert Schema.migrated_version_runtime() == Schema.current_version()
    end

    test "the conditions are there and request_hash is not: up adds it and keeps what was entered" do
      a = task_row()
      set_step!(a.uuid, "skipped")

      check =
        insert_check(
          a.uuid,
          system_row(%{checked_at: ~U[2026-12-21 10:00:00Z], checked_by_system: true})
        )

      {:ok, key, _} = PhoenixKitProjects.ApiKeys.create(fixture_project(), %{"name" => "k"})

      assert {:ok, 201, _} =
               PhoenixKitProjects.ApiKeys.idempotent(key, "old", fn -> {201, %{"n" => 1}} end)

      TestRepo.query!("ALTER TABLE phoenix_kit_project_api_idempotency DROP COLUMN request_hash")
      mark!(32)
      refute request_hash_column?()
      # What makes the host's updater write a migration at all.
      assert Schema.migrated_version_runtime() < Schema.current_version()

      run33!(UpV33)

      assert_whole()
      assert %AssignmentCheck{checked_by_system: true} = TestRepo.get!(AssignmentCheck, check)
      assert TestRepo.get!(Assignment, a.uuid).skipped
      # An answer stored before the column replays, whatever is sent now.
      assert {:replay, 201, %{"n" => 1}} =
               PhoenixKitProjects.ApiKeys.idempotent(key, "old", &run_again/0, "abc")
    end

    test "request_hash is there and the conditions are not: up adds them and keeps the hashes" do
      {:ok, key, _} = PhoenixKitProjects.ApiKeys.create(fixture_project(), %{"name" => "k"})

      assert {:ok, 201, _} =
               PhoenixKitProjects.ApiKeys.idempotent(key, "h", fn -> {201, %{}} end, "abc")

      run33!(DownV33)
      refute exists?("phoenix_kit_project_assignment_checks")
      assert request_hash_column?()
      assert Schema.migrated_version_runtime() == 32

      run33!(UpV33)

      assert_whole()

      assert {:ok, 409, %{error: %{code: "idempotency_key_reused"}}} =
               PhoenixKitProjects.ApiKeys.idempotent(key, "h", &run_again/0, "other")
    end

    test "down to 31 takes both, though request_hash was never there" do
      TestRepo.query!("ALTER TABLE phoenix_kit_project_api_idempotency DROP COLUMN request_hash")
      mark!(32)

      run_v32!(DownV32)

      refute request_hash_column?()
      refute exists?("phoenix_kit_project_assignment_checks")
      assert Schema.migrated_version_runtime() == 31

      run33!(UpV33)
      assert_whole()
    end

    defp run_again, do: flunk("ran again")
  end
end
