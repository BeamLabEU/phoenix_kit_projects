defmodule PhoenixKitProjects.Web.ApiTest do
  @moduledoc """
  The JSON API (`/api/projects/v1`) driven through the test router, which
  mirrors `Web.Routes.generate/1`'s API scope: auth, the role floors, the
  scopes, the feature gates, every task call, the ledger appends with their
  idempotency, the project status, and the docs.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Mentions
  alias PhoenixKit.Mentions.Token
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiKeys, Authz, Extensions, Features, Ledger, Members, Projects}
  alias PhoenixKitProjects.TaskNotes
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.Api.Docs

  @base "/api/projects/v1"

  setup do
    project = fixture_project()
    task = fixture_task(%{"title" => "Wire the API"})

    {:ok, assignment} =
      Projects.create_assignment(%{
        "project_uuid" => project.uuid,
        "task_uuid" => task.uuid,
        "status" => "todo"
      })

    {:ok, key, token} = ApiKeys.create(project, %{"name" => "Claude runner", "role" => "member"})

    {:ok, project: project, assignment: assignment, key: key, token: token}
  end

  defp api(conn, token) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
  end

  defp post_json(conn, path, body, headers \\ []) do
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    post(conn, path, JSON.encode!(body))
  end

  defp patch_json(conn, path, body), do: patch(conn, path, JSON.encode!(body))

  defp idem, do: [{"idempotency-key", Ecto.UUID.generate()}]

  describe "the Idempotency-Key header" do
    test "one it cannot keep is refused, never run without it", %{
      conn: conn,
      token: token,
      assignment: a
    } do
      c = api(conn, token)

      assert %{"error" => %{"code" => "idempotency_key_invalid"}} =
               c
               |> post_json("#{@base}/tasks/#{a.uuid}/time", %{"minutes" => 30}, [
                 {"idempotency-key", String.duplicate("k", 129)}
               ])
               |> json_response(422)

      assert PhoenixKitProjects.Ledger.list_entries(a.project_uuid) == []
    end
  end

  describe "the module switched off" do
    test "every call answers 503 module_disabled, and a write writes nothing", %{
      conn: conn,
      token: token,
      assignment: a
    } do
      {:ok, _} = PhoenixKit.Settings.update_boolean_setting("projects_enabled", false)
      c = api(conn, token)

      assert %{"error" => %{"code" => "module_disabled"}} =
               c |> get("#{@base}/tasks") |> json_response(503)

      assert %{"error" => %{"code" => "module_disabled"}} =
               c
               |> post_json("#{@base}/tasks/#{a.uuid}/time", %{"minutes" => 30}, idem())
               |> json_response(503)

      assert PhoenixKitProjects.Ledger.list_entries(a.project_uuid) == []
    end
  end

  # ── Sub-projects: the key's reach ───────────────────────────────

  describe "an archived project" do
    test "says so where only the archive refuses; time is still taken",
         %{conn: conn, token: token, project: project, assignment: a} do
      {:ok, project} = Authz.set_overrides(project, %{"delete_tasks" => "managers"})
      {:ok, project} = Projects.archive_project(project)
      c = api(conn, token)

      for {path, body} <- [
            {"/tasks/#{a.uuid}/start", %{}},
            {"/tasks/#{a.uuid}/complete", %{}},
            {"/tasks", %{"title" => "One more"}}
          ] do
        assert %{"error" => %{"code" => "project_archived", "details" => %{"action" => _}}} =
                 c |> post_json("#{@base}#{path}", body, idem()) |> json_response(403),
               path
      end

      assert %{"error" => %{"code" => "project_archived", "message" => message}} =
               c
               |> patch_json("#{@base}/tasks/#{a.uuid}", %{"title" => "Reworded"})
               |> json_response(403)

      # The word of the page's menu item, for the person the agent asks.
      assert message =~ "until a person unarchives it"

      assert Projects.get_assignment(a.uuid).status == "todo"
      assert length(Projects.list_assignments(project.uuid)) == 1

      # Restoring it would not let this key delete.
      assert %{"error" => %{"code" => "forbidden"}} =
               c |> delete("#{@base}/tasks/#{a.uuid}") |> json_response(403)

      c
      |> post_json("#{@base}/tasks/#{a.uuid}/time", %{"minutes" => 5}, idem())
      |> json_response(201)
    end

    test "the code is in the contract" do
      assert Docs.llms_txt() =~ "**403 `project_archived`**"
      assert Docs.llms_txt() =~ "until a person has unarchived it"
      assert inspect(Docs.openapi(), limit: :infinity) =~ ~s("project_archived")
    end
  end

  describe "sub-projects" do
    test "a key reaches its project and everything nested under it, and can nest more", %{
      conn: conn,
      project: project,
      token: token
    } do
      c = api(conn, token)

      # the root knows it is the root
      %{"project" => root} = c |> get("#{@base}/project") |> json_response(200)
      assert root["parent_uuid"] == nil
      assert root["subprojects"] == []

      # create one
      assert %{"error" => %{"code" => "validation_failed"}} =
               c |> post_json("#{@base}/subprojects", %{}) |> json_response(422)

      %{"project" => child, "task" => row} =
        c
        |> post_json("#{@base}/subprojects", %{
          "name" => "3D editor",
          "description" => "The editor"
        })
        |> json_response(201)

      assert child["name"] == "3D editor"
      assert child["parent_uuid"] == project.uuid
      assert row["kind"] == "subproject"
      assert row["child_project_uuid"] == child["uuid"]

      entry = assert_activity_logged("projects.subproject_created", resource_uuid: row["uuid"])
      assert entry.metadata["via"] == "api"

      %{"project" => root} = c |> get("#{@base}/project") |> json_response(200)
      assert [%{"uuid" => child_uuid, "name" => "3D editor"}] = root["subprojects"]
      assert child_uuid == child["uuid"]

      # read the child through the param
      %{"project" => again} =
        c |> get("#{@base}/project?project=#{child_uuid}") |> json_response(200)

      assert again["uuid"] == child_uuid

      # a task inside it, listed inside it and not on the parent
      %{"task" => task} =
        c
        |> post_json(
          "#{@base}/tasks",
          %{"title" => "Draw the walls", "project" => child_uuid},
          idem()
        )
        |> json_response(201)

      %{"tasks" => inside} =
        c |> get("#{@base}/tasks?project=#{child_uuid}") |> json_response(200)

      assert Enum.map(inside, & &1["uuid"]) == [task["uuid"]]

      %{"tasks" => outside} = c |> get("#{@base}/tasks") |> json_response(200)
      refute task["uuid"] in Enum.map(outside, & &1["uuid"])
      assert row["uuid"] in Enum.map(outside, & &1["uuid"])

      # task-level calls find it without the param and act in its project
      assert %{"task" => %{"uuid" => _}} =
               c |> get("#{@base}/tasks/#{task["uuid"]}") |> json_response(200)

      assert %{"task" => %{"status" => "done"}} =
               c
               |> post_json("#{@base}/tasks/#{task["uuid"]}/complete", %{}, idem())
               |> json_response(200)

      assert %{"entry" => _} =
               c
               |> post_json("#{@base}/tasks/#{task["uuid"]}/time", %{"minutes" => 7}, idem())
               |> json_response(201)

      # Time on the child as a whole needs its `project_time` on.
      {:ok, _} =
        child_uuid |> Projects.get_project() |> Features.set_flags(%{"project_time" => true})

      assert %{"entry" => _} =
               c
               |> post_json("#{@base}/time", %{"minutes" => 5, "project" => child_uuid}, idem())
               |> json_response(201)

      assert Ledger.totals_for_project(child_uuid).ai_minutes == 12.0
      assert Ledger.totals_for_project(project.uuid).ai_minutes == 0.0

      # nest one level deeper, from the child
      %{"project" => grandchild} =
        c
        |> post_json("#{@base}/subprojects", %{"name" => "Walls", "project" => child_uuid})
        |> json_response(201)

      assert grandchild["parent_uuid"] == child_uuid

      # the climb, and the way back: reopening the child's only task
      # reopens the child, and its row on the parent follows
      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(task["uuid"]), %{status: "done"})

      assert %{"task" => %{"status" => "todo"}} =
               c
               |> post_json("#{@base}/tasks/#{task["uuid"]}/reopen", %{}, idem())
               |> json_response(200)

      assert Projects.get_project(child_uuid).completed_at == nil
      link = Projects.get_assignment(row["uuid"])
      assert link.status in ["todo", "in_progress"]
      assert link.progress_pct == 0

      # amounts are whole numbers in JSON
      %{"task" => t} = c |> get("#{@base}/tasks/#{task["uuid"]}") |> json_response(200)
      assert t["totals"]["minutes"] === 7

      # llms.txt teaches it and openapi lists it
      llms = conn |> get("#{@base}/llms.txt") |> response(200)
      assert llms =~ "## Sub-projects"
      assert llms =~ "POST /subprojects"
      assert llms =~ "project=<child_project_uuid>"
      spec = conn |> get("#{@base}/openapi.json") |> json_response(200)
      assert Map.has_key?(spec["paths"], "/subprojects")
    end

    test "outside the reach is a 404; the gate and the depth hold", %{
      conn: conn,
      project: project,
      token: token
    } do
      c = api(conn, token)
      other = fixture_project()

      assert %{"error" => %{"code" => "not_found"}} =
               c |> get("#{@base}/project?project=#{other.uuid}") |> json_response(404)

      assert %{"error" => %{"code" => "not_found"}} =
               c
               |> post_json("#{@base}/tasks", %{"title" => "x", "project" => other.uuid}, idem())
               |> json_response(404)

      # a key minted on a child does not reach its parent, nor the parent's tasks
      {:ok, %{child_project: child}} =
        Projects.create_subproject(project.uuid, %{"name" => "Leaf"})

      {:ok, _, leaf_token} = ApiKeys.create(child, %{"name" => "Leaf runner"})
      leaf = api(conn, leaf_token)

      assert %{"error" => %{"code" => "not_found"}} =
               leaf |> get("#{@base}/project?project=#{project.uuid}") |> json_response(404)

      [parent_task] =
        Projects.list_assignments(project.uuid) |> Enum.reject(& &1.child_project_uuid)

      assert %{"error" => %{"code" => "not_found"}} =
               leaf |> get("#{@base}/tasks/#{parent_task.uuid}") |> json_response(404)

      # the parent's key reaches the child's tasks
      %{"task" => t} =
        c
        |> post_json(
          "#{@base}/tasks",
          %{"title" => "In the leaf", "project" => child.uuid},
          idem()
        )
        |> json_response(201)

      assert %{"task" => %{"uuid" => _}} =
               leaf |> get("#{@base}/tasks/#{t["uuid"]}") |> json_response(200)

      # the sub-projects feature off: no creating, the existing ones still reachable
      {:ok, _} = Features.set_flags(project, %{"subprojects" => false})

      assert %{"error" => %{"code" => "feature_disabled"}} =
               c |> post_json("#{@base}/subprojects", %{"name" => "No"}) |> json_response(403)

      assert %{"project" => _} =
               c |> get("#{@base}/project?project=#{child.uuid}") |> json_response(200)
    end
  end

  # ── Auth ────────────────────────────────────────────────────────

  test "an unknown status filter is a 422, not the whole list", %{conn: conn, token: token} do
    assert %{"error" => %{"code" => "validation_failed", "details" => %{"status" => "bogus"}}} =
             conn |> api(token) |> get("#{@base}/tasks?status=bogus") |> json_response(422)

    assert %{"tasks" => _} =
             conn |> api(token) |> get("#{@base}/tasks?status=open") |> json_response(200)
  end

  test "usage marked estimated keeps the flag on the entry", %{
    conn: conn,
    token: token,
    assignment: a
  } do
    %{"entries" => [e | _]} =
      conn
      |> api(token)
      |> post_json(
        "#{@base}/tasks/#{a.uuid}/usage",
        %{"tokens" => 1200, "cost_cents" => 3, "estimated" => true},
        idem()
      )
      |> json_response(201)

    assert e["amount"] === 1200 or e["amount"] === 3
    [entry | _] = Ledger.list_entries(project_uuid_of(a), metadata: %{"estimated" => true})
    assert entry.metadata["estimated"] == true
  end

  defp project_uuid_of(%{project_uuid: uuid}), do: uuid

  test "a personal key says whom it acts for, acts with their role, and dies with their membership",
       %{conn: conn, project: project} do
    {:ok, owner} =
      Auth.register_user(%{
        email: "owner-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!",
        first_name: "Max",
        last_name: "Don"
      })

    owner = PhoenixKitProjects.Test.Access.grant_projects!(owner)

    {:ok, _} = Members.add_member(project, owner.uuid, role: "owner")
    {:ok, _} = Members.add_member(project, fixture_user_uuid(), role: "owner")

    {:ok, key, token} =
      ApiKeys.create(project, %{"name" => "Max Don's AI", "user_uuid" => owner.uuid},
        actor_uuid: owner.uuid
      )

    me = conn |> api(token) |> get("#{@base}/me") |> json_response(200)
    assert is_map(me["extensions"])
    assert me["extensions"]["tasks"] == true
    assert me["key"]["kind"] == "personal"
    assert me["key"]["role"] == "manager"
    # `person_uuid`: their staff record (none here), what `assignee: "me"` names
    assert me["acting_for"] == %{"uuid" => owner.uuid, "name" => "Max Don", "person_uuid" => nil}
    assert "manage_members" not in me["allowed_actions"]

    # a task the key creates is logged under the person
    %{"task" => task} =
      conn
      |> api(token)
      |> post_json("#{@base}/tasks", %{"title" => "By Max's AI"}, idem())
      |> json_response(201)

    entry = assert_activity_logged("projects.assignment_created", resource_uuid: task["uuid"])
    assert Ecto.UUID.cast!(entry.actor_uuid) == owner.uuid
    assert entry.metadata["api_key"] == key.uuid

    # demoted: the same key is a viewer now
    {:ok, _} = Members.change_role(project, owner.uuid, "viewer")
    me = conn |> api(token) |> get("#{@base}/me") |> json_response(200)
    assert me["key"]["role"] == "viewer"

    # gone: refused, and told why
    {:ok, _} = Members.remove_member(project, owner.uuid)

    assert %{"error" => %{"code" => "unauthorized"}} =
             conn |> api(token) |> get("#{@base}/me") |> json_response(401)

    # a key that was not revoked with the membership is still refused, as a 403
    {:ok, back} = Members.add_member(project, owner.uuid, role: "member")
    {:ok, key2, token2} = ApiKeys.create(project, %{"name" => "Again", "user_uuid" => owner.uuid})
    assert conn |> api(token2) |> get("#{@base}/me") |> json_response(200)
    Repo.delete!(back)

    assert %{"home_refused" => "membership_ended", "home_project" => nil} =
             conn |> api(token2) |> get("#{@base}/me") |> json_response(200)

    assert %{"error" => %{"code" => "membership_ended"}} =
             conn |> api(token2) |> get("#{@base}/tasks") |> json_response(403)

    assert ApiKeys.get(key2.uuid).revoked_at == nil
  end

  defp fixture_user_uuid do
    {:ok, user} =
      Auth.register_user(%{
        email: "second-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    user = PhoenixKitProjects.Test.Access.grant_projects!(user)

    user.uuid
  end

  test "no key, a wrong key and a revoked key all answer the same 401", %{
    conn: conn,
    key: key,
    token: token
  } do
    assert %{"error" => %{"code" => "unauthorized"}} =
             conn |> get("#{@base}/me") |> json_response(401)

    assert %{"error" => %{"code" => "unauthorized"}} =
             conn |> api("pkp_nope_nope") |> get("#{@base}/me") |> json_response(401)

    {:ok, _} = ApiKeys.revoke(key, [])

    assert %{"error" => %{"code" => "unauthorized"}} =
             conn |> api(token) |> get("#{@base}/me") |> json_response(401)
  end

  test "the docs need no key", %{conn: conn} do
    docs_conn = get(conn, "#{@base}/llms.txt")
    assert get_resp_header(docs_conn, "content-type") |> hd() =~ "text/markdown"
    md = response(docs_conn, 200)
    assert md =~ "# Projects API v1"
    assert md =~ "Idempotency-Key"
    assert md =~ "POST /tasks/{id}/usage"
    assert md =~ "cost_cents"

    spec = conn |> get("#{@base}/openapi.json") |> json_response(200)
    assert spec["openapi"] == "3.1.0"
    assert Map.has_key?(spec["paths"], "/tasks/{id}/transition")
    assert get_in(spec, ["paths", "/tasks/{id}/time", "post", "operationId"]) == "logTaskTime"
  end

  # ── /me ─────────────────────────────────────────────────────────

  test "/me says who the key is and what it may do", %{conn: conn, token: token, project: project} do
    body = conn |> api(token) |> get("#{@base}/me") |> json_response(200)

    assert body["key"]["name"] == "Claude runner"
    assert body["key"]["role"] == "member"
    assert "usage:write" in body["key"]["scopes"]
    assert body["project"]["uuid"] == project.uuid
    assert body["features"]["tasks"] == true
    assert "view" in body["allowed_actions"]
    assert "create_tasks" in body["allowed_actions"]
    refute "manage_members" in body["allowed_actions"]
    assert body["docs"]["llms_txt"] =~ "/api/projects/v1/llms.txt"
  end

  # ── Tasks ───────────────────────────────────────────────────────

  test "list, read, create, edit and move a task", %{conn: conn, token: token, assignment: a} do
    c = api(conn, token)

    %{"tasks" => [listed], "count" => 1} = c |> get("#{@base}/tasks") |> json_response(200)
    assert listed["uuid"] == a.uuid
    assert listed["title"] == "Wire the API"
    assert listed["status"] == "todo"
    assert listed["allowed_transitions"] == ["waiting", "in_progress", "done"]
    assert listed["library_task"] == true

    %{"task" => one} = c |> get("#{@base}/tasks/#{a.uuid}") |> json_response(200)
    assert one["uuid"] == a.uuid

    # Create: a one-off task at the bottom, unstarted.
    %{"task" => created} =
      c
      |> post_json("#{@base}/tasks", %{
        title: "Write the tests",
        description: "cover every call",
        priority: "high",
        estimated_duration: 2,
        estimated_duration_unit: "hours"
      })
      |> json_response(201)

    assert created["status"] == "waiting"
    assert created["priority"] == "high"
    assert created["description"] == "cover every call"
    assert created["library_task"] == false
    assert_activity_logged("projects.assignment_created", resource_uuid: created["uuid"])

    # Content edits land on the one-off task; a library task refuses them.
    %{"task" => edited} =
      c
      |> patch_json("#{@base}/tasks/#{created["uuid"]}", %{
        title: "Write the tests, all of them",
        progress_pct: 40
      })
      |> json_response(200)

    assert edited["title"] == "Write the tests, all of them"
    assert edited["progress_pct"] == 40

    assert %{"error" => %{"code" => "library_task"}} =
             c
             |> patch_json("#{@base}/tasks/#{a.uuid}", %{title: "renamed"})
             |> json_response(409)

    # Plan fields on a library task are fine.
    %{"task" => %{"priority" => "urgent"}} =
      c |> patch_json("#{@base}/tasks/#{a.uuid}", %{priority: "urgent"}) |> json_response(200)

    # Lifecycle: start, then done, then reopen; a bad move is a 409 with the list.
    %{"task" => %{"status" => "in_progress"}} =
      c |> post_json("#{@base}/tasks/#{a.uuid}/start", %{}) |> json_response(200)

    assert_activity_logged("projects.assignment_started", resource_uuid: a.uuid)

    assert %{
             "error" => %{
               "code" => "invalid_transition",
               "message" => "The task is in_progress; from there it can only go to done or todo.",
               "details" => %{"allowed_transitions" => allowed}
             }
           } =
             c |> post_json("#{@base}/tasks/#{a.uuid}/start", %{}) |> json_response(409)

    assert allowed == ["done", "todo"]

    %{"task" => %{"status" => "done", "completed_at" => completed}} =
      c
      |> post_json("#{@base}/tasks/#{a.uuid}/transition", %{status: "done"})
      |> json_response(200)

    assert is_binary(completed)

    %{"task" => %{"status" => "todo", "completed_at" => nil}} =
      c |> post_json("#{@base}/tasks/#{a.uuid}/reopen", %{}) |> json_response(200)

    assert %{"error" => %{"code" => "validation_failed"}} =
             c
             |> post_json("#{@base}/tasks/#{a.uuid}/transition", %{status: "paused"})
             |> json_response(422)

    assert %{"error" => %{"code" => "not_found"}} =
             c |> get("#{@base}/tasks/#{Ecto.UUID.generate()}") |> json_response(404)
  end

  test "a task of another project is not found", %{conn: conn, token: token} do
    other = fixture_project()

    {:ok, a} =
      Projects.create_assignment(%{
        "project_uuid" => other.uuid,
        "task_uuid" => fixture_task().uuid,
        "status" => "todo"
      })

    assert %{"error" => %{"code" => "not_found"}} =
             conn |> api(token) |> get("#{@base}/tasks/#{a.uuid}") |> json_response(404)
  end

  test "bad fields are 422 with the allowed values", %{conn: conn, token: token} do
    c = api(conn, token)

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"priority" => list}}} =
             c
             |> post_json("#{@base}/tasks", %{title: "x", priority: "asap"})
             |> json_response(422)

    assert "urgent" in list

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"title" => _}}} =
             c |> post_json("#{@base}/tasks", %{title: "   "}) |> json_response(422)
  end

  # ── Roles, scopes, features ─────────────────────────────────────

  test "a viewer key reads but may not create where the project keeps creation to managers", %{
    conn: conn,
    project: project
  } do
    # The default floors let anyone with access create tasks; this project
    # narrows creation to managers, the override the Modules page offers.
    {:ok, project} = Authz.set_overrides(project, %{"create_tasks" => "managers"})
    {:ok, _key, token} = ApiKeys.create(project, %{"name" => "watcher", "role" => "viewer"})
    c = api(conn, token)

    assert %{"tasks" => _} = c |> get("#{@base}/tasks") |> json_response(200)

    assert %{"error" => %{"code" => "forbidden", "details" => %{"action" => "create_tasks"}}} =
             c |> post_json("#{@base}/tasks", %{title: "nope"}) |> json_response(403)
  end

  test "a metering-only key may report usage but not touch tasks", %{
    conn: conn,
    project: project,
    assignment: a
  } do
    {:ok, _key, token} =
      ApiKeys.create(project, %{
        "name" => "meter",
        "role" => "member",
        "scopes" => ["usage:write", "time:write"]
      })

    c = api(conn, token)

    assert %{"error" => %{"code" => "scope_missing", "details" => %{"scope" => "tasks:read"}}} =
             c |> get("#{@base}/tasks") |> json_response(403)

    assert %{"entries" => [_]} =
             c
             |> post_json("#{@base}/tasks/#{a.uuid}/usage", %{tokens: 500}, idem())
             |> json_response(201)
  end

  test "a project with the ledger off refuses time and usage", %{
    conn: conn,
    project: project,
    token: token,
    assignment: a
  } do
    {:ok, project} = Features.set_flags(project, %{"ledger" => false}, [])
    assert Features.gates(project).ledger == false

    assert %{"error" => %{"code" => "feature_disabled", "details" => %{"feature" => "ledger"}}} =
             conn
             |> api(token)
             |> post_json("#{@base}/tasks/#{a.uuid}/time", %{minutes: 5}, idem())
             |> json_response(403)
  end

  # ── Ledger ──────────────────────────────────────────────────────

  describe "time with no task follows project_time (Max, 2026-10-31)" do
    test "off (the default): 422 task_required, nothing recorded; a task's time still lands",
         %{conn: conn, token: token, project: project, assignment: a} do
      c = api(conn, token)

      assert %{"error" => %{"code" => "task_required", "message" => message}} =
               c |> post_json("#{@base}/time", %{minutes: 3}, idem()) |> json_response(422)

      assert message =~ "Name a task"
      assert Ledger.list_entries(project.uuid) == []

      assert %{"entry" => _} =
               c
               |> post_json("#{@base}/tasks/#{a.uuid}/time", %{minutes: 3}, idem())
               |> json_response(201)
    end

    test "on: the project-level entry is recorded",
         %{conn: conn, token: token, project: project} do
      {:ok, _} = Features.set_flags(project, %{"project_time" => true})

      assert %{"entry" => %{"task_uuid" => nil}} =
               api(conn, token)
               |> post_json("#{@base}/time", %{minutes: 3}, idem())
               |> json_response(201)
    end

    test "the error is in the contract's table" do
      assert Docs.llms_txt() =~ "task_required"
    end
  end

  test "time and usage are recorded as the key, never billable, and replay on the same idempotency key",
       %{conn: conn, token: token, key: key, project: project, assignment: a} do
    {:ok, _} = Features.set_flags(project, %{"project_time" => true})
    c = api(conn, token)

    assert %{"error" => %{"code" => "idempotency_key_required"}} =
             c |> post_json("#{@base}/tasks/#{a.uuid}/time", %{minutes: 12}) |> json_response(422)

    headers = idem()

    %{"entry" => %{"minutes" => 12, "task_uuid" => task_uuid}} =
      c
      |> post_json(
        "#{@base}/tasks/#{a.uuid}/time",
        %{minutes: 12, note: "tests", billable: true},
        headers
      )
      |> json_response(201)

    assert task_uuid == a.uuid

    # Same key, same request, same answer, no second row. (The same key
    # with another body is refused: `idempotency_fingerprint_test.exs`.)
    replay =
      c
      |> post_json(
        "#{@base}/tasks/#{a.uuid}/time",
        %{minutes: 12, note: "tests", billable: true},
        headers
      )

    assert json_response(replay, 201)["entry"]["minutes"] == 12
    assert get_resp_header(replay, "idempotent-replayed") == ["true"]

    [entry] = Ledger.list_entries(project.uuid)
    assert entry.actor_kind == "ai_agent"
    assert entry.actor_uuid == key.uuid
    assert entry.billable == false
    assert entry.source == "ai"
    assert entry.metadata["api_key_name"] == "Claude runner"

    %{"entries" => entries} =
      c
      |> post_json(
        "#{@base}/tasks/#{a.uuid}/usage",
        %{tokens: 1800, cost_cents: 3, model: "claude-haiku-4-5"},
        idem()
      )
      |> json_response(201)

    assert Enum.map(entries, & &1["kind"]) |> Enum.sort() == ["cost", "tokens"]

    %{"entries" => [_]} =
      c |> post_json("#{@base}/usage", %{tokens: 200}, idem()) |> json_response(201)

    %{"entry" => _} = c |> post_json("#{@base}/time", %{minutes: 3}, idem()) |> json_response(201)

    totals = Ledger.totals_for_project(project.uuid)
    assert totals.ai_minutes == 15.0
    assert totals.time_minutes == 0.0
    assert totals.billable_minutes == 0.0
    assert totals.tokens == 2000.0
    assert totals.cost_cents == 3.0

    assert %{"error" => %{"code" => "validation_failed"}} =
             c |> post_json("#{@base}/usage", %{tokens: 0}, idem()) |> json_response(422)

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"minutes" => _}}} =
             c |> post_json("#{@base}/time", %{minutes: 1.5}, idem()) |> json_response(422)
  end

  test "occurred_at dates a batch-reported entry; a bad or future one is 422", %{
    conn: conn,
    token: token,
    project: project,
    assignment: a
  } do
    {:ok, _} = Features.set_flags(project, %{"project_time" => true})
    c = api(conn, token)

    %{"entry" => %{"occurred_at" => "2026-10-04T09:15:00Z", "recorded_at" => recorded_at}} =
      c
      |> post_json(
        "#{@base}/tasks/#{a.uuid}/time",
        %{minutes: 4, occurred_at: "2026-10-04T11:15:00+02:00"},
        idem()
      )
      |> json_response(201)

    assert recorded_at != "2026-10-04T09:15:00Z"

    %{"entries" => [%{"occurred_at" => "2026-10-04T09:20:00Z"}]} =
      c
      |> post_json("#{@base}/usage", %{tokens: 50, occurred_at: "2026-10-04T09:20:00Z"}, idem())
      |> json_response(201)

    # Without it the entry carries only its receipt time.
    %{"entry" => %{"occurred_at" => nil}} =
      c |> post_json("#{@base}/time", %{minutes: 1}, idem()) |> json_response(201)

    assert project.uuid
           |> Ledger.list_entries()
           |> Enum.map(& &1.ended_at)
           |> Enum.sort()
           |> Enum.map(&(&1 && DateTime.to_iso8601(&1))) ==
             [nil, "2026-10-04T09:15:00Z", "2026-10-04T09:20:00Z"]

    for bad <- ["yesterday", 17, "2026-10-04"] do
      assert %{"error" => %{"code" => "validation_failed", "details" => %{"occurred_at" => _}}} =
               c
               |> post_json("#{@base}/time", %{minutes: 1, occurred_at: bad}, idem())
               |> json_response(422)
    end

    future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

    assert %{"error" => %{"details" => %{"occurred_at" => ["must not be in the future"]}}} =
             c
             |> post_json("#{@base}/usage", %{tokens: 1, occurred_at: future}, idem())
             |> json_response(422)
  end

  test "a # link in a created or edited description is indexed as a backlink", %{
    conn: conn,
    token: token,
    assignment: a
  } do
    c = api(conn, token)

    {:ok, token_text} =
      Token.to_string(:resource, "project_task", a.uuid, "Wire the API")

    %{"task" => %{"uuid" => created}} =
      c
      |> post_json("#{@base}/tasks", %{
        title: "Follow-up",
        description: "Came out of #{token_text}"
      })
      |> json_response(201)

    assert [%{source_type: "project_task", source_uuid: ^created}] =
             Mentions.list_backlinks("project_task", a.uuid)

    # Editing the link out of the text takes the backlink with it.
    assert c
           |> patch_json("#{@base}/tasks/#{created}", %{description: "plain"})
           |> json_response(200)

    assert Mentions.list_backlinks("project_task", a.uuid) == []
  end

  # ── Notes ───────────────────────────────────────────────────────

  describe "task notes" do
    setup %{project: project} do
      {:ok, _} = Settings.update_setting("comments_enabled", "true")
      on_exit(fn -> Settings.update_setting("comments_enabled", "false") end)

      {:ok, user} =
        Auth.register_user(%{
          email: "minter-#{System.unique_integer([:positive])}@example.com",
          password: "ValidPassword123!"
        })

      user = PhoenixKitProjects.Test.Access.grant_projects!(user)

      # A key with a person behind it: notes are written as that person.
      {:ok, key, token} =
        ApiKeys.create(project, %{"name" => "Runner", "role" => "member"}, actor_uuid: user.uuid)

      {:ok, minter: user, key: key, token: token}
    end

    test "a note is accepted on an archived project, from whoever may write it on a live one",
         %{conn: conn, token: token, project: project, minter: minter, assignment: a} do
      {:ok, project} = Authz.set_overrides(project, %{"edit_tasks" => "members"})

      {:ok, _key, viewer_token} =
        ApiKeys.create(project, %{"name" => "Reader", "role" => "viewer"},
          actor_uuid: minter.uuid
        )

      {:ok, _} = Projects.archive_project(project)
      path = "#{@base}/tasks/#{a.uuid}/notes"
      body = %{summary: "Closed out", usage: %{tokens: 10, minutes: 5}}

      assert %{"note" => %{"summary" => "Closed out"}, "entries" => [_, _]} =
               conn |> api(token) |> post_json(path, body, idem()) |> json_response(201)

      assert %{"error" => %{"code" => "forbidden"}} =
               conn |> api(viewer_token) |> post_json(path, body, idem()) |> json_response(403)

      assert [_] = TaskNotes.list(a.uuid)
    end

    test "a note with usage lands with its ledger rows; the task answers with what to read first",
         %{conn: conn, token: token, key: key, assignment: a} do
      c = api(conn, token)
      path = "#{@base}/tasks/#{a.uuid}/notes"

      assert %{"error" => %{"code" => "idempotency_key_required"}} =
               c |> post_json(path, %{summary: "x"}) |> json_response(422)

      assert %{"error" => %{"code" => "validation_failed", "details" => %{"summary" => _}}} =
               c |> post_json(path, %{content: "long"}, idem()) |> json_response(422)

      assert %{"error" => %{"details" => %{"refs" => _}}} =
               c
               |> post_json(path, %{summary: "s", refs: [%{type: "Bad Type", id: "1"}]}, idem())
               |> json_response(422)

      headers = idem()

      body = %{
        summary: "Batch import works; tests green",
        outcome: "done",
        content: "## What I did\nSwitched to the batch API.",
        next_steps: "Deploy to dev",
        refs: [
          %{type: "commit", id: "a1b2c3d", url: "https://example.com/c/a1b2c3d"},
          %{type: "pr", id: "42"}
        ],
        usage: %{tokens: 18_422, cost_cents: 7, minutes: 12, model: "m"}
      }

      %{"note" => note, "entries" => entries} =
        c |> post_json(path, body, headers) |> json_response(201)

      assert note["kind"] == "agent_note"
      assert note["author"] == "Runner"
      assert note["summary"] == "Batch import works; tests green"
      assert note["outcome"] == "done"
      assert length(note["refs"]) == 2
      assert note["usage"]["tokens"] == 18_422
      assert length(note["usage"]["entries"]) == 3
      assert Enum.sort(Enum.map(entries, & &1["kind"])) == ["cost", "time", "tokens"]

      # Replay: same note, no second set of rows.
      replay = c |> post_json(path, body, headers)
      assert json_response(replay, 201)["note"]["uuid"] == note["uuid"]
      assert get_resp_header(replay, "idempotent-replayed") == ["true"]

      [entry | _] = Ledger.list_entries(a.project_uuid)
      assert entry.actor_kind == "ai_agent"
      assert entry.actor_uuid == key.uuid
      assert entry.metadata["note_uuid"] == note["uuid"]
      assert length(Ledger.list_entries(a.project_uuid)) == 3

      %{"task" => task} = c |> get("#{@base}/tasks/#{a.uuid}") |> json_response(200)
      assert task["totals"] == %{"minutes" => 12.0, "tokens" => 18_422.0, "cost_cents" => 7.0}
      assert task["direction"] == nil
      assert task["last_outcome"] == "done"

      assert task["display_summary"] == %{
               "text" => "Batch import works; tests green",
               "source" => "agent"
             }

      assert task["notes_url"] =~ "/tasks/#{a.uuid}/notes"

      %{"notes" => [listed], "count" => 1, "latest_agent_note" => %{"uuid" => latest}} =
        c |> get(path) |> json_response(200)

      assert listed["uuid"] == note["uuid"] and latest == note["uuid"]

      # A person changes the direction (only people can): the task now leads with it.
      {:ok, fields} =
        TaskNotes.validate(
          %{"summary" => "No — keep the old parser"},
          "redirect"
        )

      {:ok, _} =
        TaskNotes.create(a, fields,
          user_uuid: key.created_by_uuid,
          kind: "redirect"
        )

      %{"task" => task} = c |> get("#{@base}/tasks/#{a.uuid}") |> json_response(200)
      assert task["direction"]["summary"] == "No — keep the old parser"
      assert task["display_summary"]["source"] == "redirect"
      assert %{"direction" => %{"kind" => "redirect"}} = c |> get(path) |> json_response(200)
    end

    test "usage on a note needs the usage scope; a key with nobody behind it cannot write notes",
         %{conn: conn, project: project, assignment: a, minter: user} do
      {:ok, _, narrow} =
        ApiKeys.create(
          project,
          %{
            "name" => "Narrow",
            "scopes" => ["tasks:read", "tasks:write", "notes:read", "notes:write"]
          },
          actor_uuid: user.uuid
        )

      path = "#{@base}/tasks/#{a.uuid}/notes"

      assert %{"error" => %{"code" => "scope_missing"}} =
               conn
               |> api(narrow)
               |> post_json(path, %{summary: "s", usage: %{tokens: 1}}, idem())
               |> json_response(403)

      assert %{"note" => _} =
               conn
               |> api(narrow)
               |> post_json(path, %{summary: "s"}, idem())
               |> json_response(201)

      {:ok, _, orphan} = ApiKeys.create(project, %{"name" => "Orphan"})

      assert %{"error" => %{"code" => "forbidden"}} =
               conn
               |> api(orphan)
               |> post_json(path, %{summary: "s"}, idem())
               |> json_response(403)

      {:ok, _} = Settings.update_setting("comments_enabled", "false")

      assert %{"error" => %{"code" => "feature_disabled", "details" => %{"feature" => "notes"}}} =
               conn |> api(narrow) |> get(path) |> json_response(403)
    end
  end

  # ── Rate limit ──────────────────────────────────────────────────

  test "a key over its window answers 429 with Retry-After; the limit is per key",
       %{conn: conn, token: token, project: project} do
    previous = Application.get_env(:phoenix_kit_projects, :api_rate_limit)
    Application.put_env(:phoenix_kit_projects, :api_rate_limit, limit: 3, window_ms: 60_000)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_projects, :api_rate_limit, previous),
        else: Application.delete_env(:phoenix_kit_projects, :api_rate_limit)
    end)

    c = api(conn, token)

    remaining =
      for _ <- 1..3 do
        resp = get(c, "#{@base}/me")
        assert json_response(resp, 200)
        assert get_resp_header(resp, "x-ratelimit-limit") == ["3"]
        resp |> get_resp_header("x-ratelimit-remaining") |> hd()
      end

    assert remaining == ["2", "1", "0"]

    denied = get(c, "#{@base}/me")

    assert %{"error" => %{"code" => "rate_limited", "details" => %{"retry_after_seconds" => s}}} =
             json_response(denied, 429)

    assert s >= 1
    assert get_resp_header(denied, "retry-after") == ["#{s}"]
    assert get_resp_header(denied, "x-ratelimit-remaining") == ["0"]

    # The docs tell the agent the live figure, and the limit is per key: a
    # second key of the same project is untouched.
    assert conn |> get("#{@base}/llms.txt") |> response(200) =~ "3 calls per 60 seconds"

    {:ok, _, other} = ApiKeys.create(project, %{"name" => "other"})
    assert conn |> api(other) |> get("#{@base}/me") |> json_response(200)
  end

  # ── Project ─────────────────────────────────────────────────────

  test "the project's workflow status is set from the available slugs", %{
    conn: conn,
    token: token,
    project: project
  } do
    c = api(conn, token)

    %{"project" => %{"available_workflow_statuses" => statuses}} =
      c |> get("#{@base}/project") |> json_response(200)

    case statuses do
      [%{"slug" => slug} | _] ->
        %{"project" => %{"workflow_status" => ^slug}} =
          c |> post_json("#{@base}/project/status", %{status: slug}) |> json_response(200)

      [] ->
        # No status catalogue in this env: the call still refuses an unknown slug properly.
        assert %{"error" => %{"code" => _}} =
                 c
                 |> post_json("#{@base}/project/status", %{status: "nope"})
                 |> json_response(422)
    end

    assert Projects.get_project(project.uuid)
  end

  # ── Keys ────────────────────────────────────────────────────────

  test "rotation keeps the key and ends the old token; expiry ends it too", %{
    conn: conn,
    key: key,
    token: token
  } do
    {:ok, rotated, new_token} = ApiKeys.rotate(key, [])
    assert rotated.uuid == key.uuid
    refute new_token == token

    assert conn |> api(token) |> get("#{@base}/me") |> json_response(401)
    assert conn |> api(new_token) |> get("#{@base}/me") |> json_response(200)

    past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)

    {:ok, _} =
      rotated |> Ecto.Changeset.change(expires_at: past) |> Repo.update()

    assert conn |> api(new_token) |> get("#{@base}/me") |> json_response(401)
  end

  test "a key's tasks extension gate: tasks off means 403 feature_disabled", %{
    conn: conn,
    token: token,
    project: project
  } do
    {:ok, _} = Extensions.disable(project, "tasks")

    assert %{"error" => %{"code" => "feature_disabled", "details" => %{"feature" => "tasks"}}} =
             conn |> api(token) |> get("#{@base}/tasks") |> json_response(403)
  end

  # ── Deadlines and the waiting / can-be-started moves (V26) ──────

  describe "a task's deadline" do
    test "an ISO moment with its offset is stored as that instant", %{
      conn: conn,
      token: token,
      assignment: a
    } do
      %{"task" => task} =
        conn
        |> api(token)
        |> patch_json("#{@base}/tasks/#{a.uuid}", %{deadline: "2030-03-04T15:00:00+02:00"})
        |> json_response(200)

      assert task["deadline"] == "2030-03-04T13:00:00Z"
      assert Projects.get_assignment(a.uuid).deadline == ~U[2030-03-04 13:00:00Z]
    end

    test "null clears it", %{conn: conn, token: token, assignment: a} do
      {:ok, _} = Projects.update_assignment_form(a, %{"deadline" => "2030-03-04T13:00:00Z"})

      %{"task" => %{"deadline" => nil}} =
        conn
        |> api(token)
        |> patch_json("#{@base}/tasks/#{a.uuid}", %{deadline: nil})
        |> json_response(200)

      assert Projects.get_assignment(a.uuid).deadline == nil
    end

    test "a bare day, a time without an offset or a number is a 422", %{
      conn: conn,
      token: token,
      assignment: a
    } do
      for bad <- ["2030-03-04", "2030-03-04T15:00:00", "soon", 1_700_000_000] do
        assert %{
                 "error" => %{
                   "code" => "validation_failed",
                   "details" => %{"deadline" => [_ | _]}
                 }
               } =
                 conn
                 |> api(token)
                 |> patch_json("#{@base}/tasks/#{a.uuid}", %{deadline: bad})
                 |> json_response(422),
               "accepted #{inspect(bad)}"
      end

      assert Projects.get_assignment(a.uuid).deadline == nil
    end

    test "with the project's dates off it is refused, as the form leaves it out", %{
      conn: conn,
      token: token,
      project: project,
      assignment: a
    } do
      {:ok, _} =
        Projects.update_project(project, %{"settings" => %{"features" => %{"dates" => false}}})

      assert %{"error" => %{"code" => "feature_disabled", "details" => %{"feature" => "dates"}}} =
               conn
               |> api(token)
               |> patch_json("#{@base}/tasks/#{a.uuid}", %{deadline: "2030-03-04T15:00:00Z"})
               |> json_response(403)

      assert %{"error" => %{"code" => "feature_disabled"}} =
               conn
               |> api(token)
               |> post_json("#{@base}/tasks", %{title: "Dated", deadline: "2030-03-04T15:00:00Z"})
               |> json_response(403)

      assert Projects.get_assignment(a.uuid).deadline == nil
    end
  end

  describe "waiting and can be started" do
    test "todo goes back to waiting, and waiting is released to todo", %{
      conn: conn,
      token: token,
      assignment: a
    } do
      c = api(conn, token)

      %{"task" => %{"status" => "waiting", "allowed_transitions" => from_waiting}} =
        c
        |> post_json("#{@base}/tasks/#{a.uuid}/transition", %{status: "waiting"})
        |> json_response(200)

      assert "todo" in from_waiting
      assert_activity_logged("projects.assignment_made_idle", resource_uuid: a.uuid)

      %{"task" => %{"status" => "todo"}} =
        c
        |> post_json("#{@base}/tasks/#{a.uuid}/transition", %{status: "todo"})
        |> json_response(200)

      assert_activity_logged("projects.assignment_made_ready", resource_uuid: a.uuid)
      refute_activity_logged("projects.assignment_reopened", resource_uuid: a.uuid)
    end

    test "a started task cannot be put straight back to waiting", %{
      conn: conn,
      token: token,
      assignment: a
    } do
      c = api(conn, token)
      c |> post_json("#{@base}/tasks/#{a.uuid}/start", %{}) |> json_response(200)

      assert %{"error" => %{"code" => "invalid_transition"}} =
               c
               |> post_json("#{@base}/tasks/#{a.uuid}/transition", %{status: "waiting"})
               |> json_response(409)

      assert Projects.get_assignment(a.uuid).status == "in_progress"
    end
  end

  describe "PATCHing a task's assignees (admission, 2026-11-19)" do
    test "the people the write adds are admitted after it commits, marked as the API's", %{
      conn: conn,
      project: project,
      assignment: a
    } do
      # The first account a database gets is its Owner, who opens everything:
      # made here so the helper below is an ordinary account.
      {:ok, _owner} =
        Auth.register_user(%{
          "email" => "site-owner-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, helper} =
        Auth.register_user(%{
          "email" => "helper-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      person =
        Repo.insert!(%PhoenixKitStaff.Schemas.Person{
          user_uuid: helper.uuid,
          status: "active",
          name: "Hal Helper"
        })

      {:ok, _key, manager_token} =
        ApiKeys.create(project, %{"name" => "Assigner", "role" => "manager"})

      refute Members.get_member(project.uuid, helper.uuid)

      # The core activity topic: the admission's row is announced on it.
      Phoenix.PubSub.subscribe(:phoenix_kit_internal_pubsub, "phoenix_kit:activity")

      %{"task" => %{"assignees" => assignees}} =
        conn
        |> api(manager_token)
        |> patch_json("#{@base}/tasks/#{a.uuid}", %{"assignees" => [%{"person" => person.uuid}]})
        |> json_response(200)

      assert %{"kind" => "person", "uuid" => uuid} =
               Enum.find(assignees, &(&1["kind"] == "person"))

      assert uuid == person.uuid

      # Admitted now that the PATCH's transaction has committed: a seat, and
      # the history row naming the key's person and the API as the source.
      assert Members.get_member(project.uuid, helper.uuid)

      entry = assert_activity_logged("projects.member_added", resource_uuid: project.uuid)
      assert Ecto.UUID.cast!(entry.target_uuid) == helper.uuid
      assert entry.metadata["via"] == "assignment"
      assert entry.metadata["source"] == "api"

      assert_receive {:activity_logged, %{action: "projects.member_added"}}, 500
    end
  end
end
