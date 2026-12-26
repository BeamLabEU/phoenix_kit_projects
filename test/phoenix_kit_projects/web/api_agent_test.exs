defmodule PhoenixKitProjects.Web.ApiAgentTest do
  @moduledoc """
  What the first agent on the API asked for (2026-10-05): an ongoing
  project that never completes on its own, provenance and claims, wording
  protection, deletion and ledger corrections under the project's agent
  policy, waiting / origin / labels on a task, polling by
  `updated_since`, project-level notes and the briefing.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiKeys, Features, IdempotencyHold, Labels, Ledger, Projects}
  alias PhoenixKitProjects.Schemas.{ApiIdempotency, Assignment, Project}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.Api.Json

  @base "/api/projects/v1"

  setup do
    {:ok, _} = Settings.update_setting("comments_enabled", "true")
    on_exit(fn -> Settings.update_setting("comments_enabled", "false") end)

    project = fixture_project()

    {:ok, user} =
      Auth.register_user(%{
        email: "agent-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    {:ok, key, token} =
      ApiKeys.create(project, %{"name" => "Agent A", "role" => "manager"}, actor_uuid: user.uuid)

    {:ok, key_b, token_b} =
      ApiKeys.create(project, %{"name" => "Agent B", "role" => "member"}, actor_uuid: user.uuid)

    {:ok, project: project, key: key, token: token, key_b: key_b, token_b: token_b}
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

  defp set_policy(project, policy) do
    settings = Map.put(project.settings || %{}, "agents", policy)
    {:ok, p} = Projects.update_project(project, %{"settings" => settings})
    p
  end

  test "an ongoing project is all caught up, never completed; a sub-project copies the mode", %{
    conn: conn,
    project: project,
    token: token
  } do
    {:ok, project} =
      Projects.update_project(project, %{"settings" => %{"completion" => "manual"}})

    assert Project.ongoing?(project)
    c = api(conn, token)

    %{"task" => t} =
      c |> post_json("#{@base}/tasks", %{"title" => "Only one"}, idem()) |> json_response(201)

    assert %{"task" => %{"status" => "done"}} =
             c
             |> post_json("#{@base}/tasks/#{t["uuid"]}/complete", %{}, idem())
             |> json_response(200)

    %{"project" => p} = c |> get("#{@base}/project") |> json_response(200)
    assert p["completion"] == "manual"
    assert p["caught_up"] == true
    assert p["completed_at"] == nil

    # the child copies the parent's mode, and can be told otherwise
    %{"project" => child} =
      c |> post_json("#{@base}/subprojects", %{"name" => "Ongoing child"}) |> json_response(201)

    assert child["completion"] == "manual"

    %{"project" => finite} =
      c
      |> post_json("#{@base}/subprojects", %{"name" => "Finite child", "completion" => "auto"})
      |> json_response(201)

    assert finite["completion"] == "auto"

    # the finite child completes itself; the ongoing parent stays open and the row shows caught up
    %{"task" => ct} =
      c
      |> post_json(
        "#{@base}/tasks",
        %{"title" => "In the finite child", "project" => finite["uuid"]},
        idem()
      )
      |> json_response(201)

    c |> post_json("#{@base}/tasks/#{ct["uuid"]}/complete", %{}, idem()) |> json_response(200)
    assert Projects.get_project(finite["uuid"]).completed_at != nil
    assert Projects.get_project(project.uuid).completed_at == nil

    # the ongoing child's row is open (no tasks yet), so the parent is no longer caught up
    assert %{"project" => %{"caught_up" => false, "completed_at" => nil}, "subprojects" => [_, _]} =
             c |> get("#{@base}/briefing") |> json_response(200)
  end

  test "provenance, claims and wording protection follow the project's policy", %{
    conn: conn,
    project: project,
    key: key,
    token: token,
    key_b: key_b,
    token_b: token_b
  } do
    a = api(conn, token)
    b = api(conn, token_b)

    %{"task" => t} =
      a
      |> post_json("#{@base}/tasks", %{"title" => "Mine", "description" => "by A"}, idem())
      |> json_response(201)

    assert t["created_by"]["key"] == key.uuid

    me = a |> get("#{@base}/me") |> json_response(200)
    assert me["agent_policy"]["take_started_task"] == false

    # A starts it; B may not take it over
    %{"task" => started} =
      a |> post_json("#{@base}/tasks/#{t["uuid"]}/start", %{}, idem()) |> json_response(200)

    assert started["started_by"]["key"] == key.uuid

    # B may not move A's in-progress task at all — not reopen it, not finish it
    assert %{
             "error" => %{
               "code" => "already_started",
               "details" => %{"started_by" => %{"key" => k}}
             }
           } =
             b
             |> post_json("#{@base}/tasks/#{t["uuid"]}/reopen", %{}, idem())
             |> json_response(409)

    assert k == key.uuid

    assert %{"error" => %{"code" => "already_started"}} =
             b
             |> post_json("#{@base}/tasks/#{t["uuid"]}/complete", %{}, idem())
             |> json_response(409)

    # A puts it back; B still may not start it
    a |> post_json("#{@base}/tasks/#{t["uuid"]}/reopen", %{}, idem()) |> json_response(200)

    assert %{"error" => %{"code" => "already_started"}} =
             b
             |> post_json("#{@base}/tasks/#{t["uuid"]}/start", %{}, idem())
             |> json_response(409)

    # B may not reword A's task, may set its own fields
    assert %{"error" => %{"code" => "foreign_text"}} =
             b
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"title" => "Theirs"})
             |> json_response(403)

    assert %{"task" => %{"waiting_on" => "the client"}} =
             b
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"waiting_on" => "the client"})
             |> json_response(200)

    # a person rewords A's task in the form: the words are theirs now, A may not reword
    {:ok, _} =
      Projects.stamp_assignment(Projects.get_assignment(t["uuid"]), %{words_by_key_uuid: nil})

    assert %{"error" => %{"code" => "foreign_text"}} =
             a
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"title" => "Mine again"})
             |> json_response(403)

    # the project opens both
    project = set_policy(project, %{"take_started_task" => true, "edit_foreign_text" => true})
    assert Project.agent_policy(project)["take_started_task"] == true

    assert %{"task" => %{"started_by" => %{"key" => kb}}} =
             b
             |> post_json("#{@base}/tasks/#{t["uuid"]}/start", %{}, idem())
             |> json_response(200)

    assert kb == key_b.uuid

    assert %{"task" => %{"title" => "Theirs"}} =
             b
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"title" => "Theirs"})
             |> json_response(200)
  end

  test "deletion is a policy: none, own, any", %{
    conn: conn,
    project: project,
    token: token,
    token_b: token_b
  } do
    a = api(conn, token)
    b = api(conn, token_b)

    %{"task" => t} =
      a |> post_json("#{@base}/tasks", %{"title" => "Doomed"}, idem()) |> json_response(201)

    assert %{"error" => %{"code" => "delete_not_allowed"}} =
             a |> delete("#{@base}/tasks/#{t["uuid"]}") |> json_response(403)

    project = set_policy(project, %{"delete_tasks" => "own"})

    assert %{"error" => %{"code" => "delete_not_allowed"}} =
             b |> delete("#{@base}/tasks/#{t["uuid"]}") |> json_response(403)

    assert %{"deleted" => _} = a |> delete("#{@base}/tasks/#{t["uuid"]}") |> json_response(200)
    assert Projects.get_assignment(t["uuid"]) == nil

    _ = set_policy(project, %{"delete_tasks" => "any"})

    %{"task" => t2} =
      a |> post_json("#{@base}/tasks", %{"title" => "Doomed too"}, idem()) |> json_response(201)

    assert %{"deleted" => _} = b |> delete("#{@base}/tasks/#{t2["uuid"]}") |> json_response(200)
  end

  test "origin, labels, position and updated_since", %{
    conn: conn,
    project: project,
    token: token
  } do
    c = api(conn, token)
    {:ok, _} = Features.set_flags(project, %{"labels" => true})

    %{"task" => first} =
      c |> post_json("#{@base}/tasks", %{"title" => "First"}, idem()) |> json_response(201)

    %{"task" => t} =
      c
      |> post_json(
        "#{@base}/tasks",
        %{
          "title" => "Relayed",
          "origin" => "client",
          "labels" => ["Furniture", "Urgent"],
          "position" => "top"
        },
        idem()
      )
      |> json_response(201)

    assert t["origin"] == "client"
    assert Enum.sort(t["labels"]) == ["Furniture", "Urgent"]
    assert t["subtasks"] == %{"done" => 0, "total" => 0}
    assert t["position"] < first["position"]
    assert [%{name: _}, %{name: _}] = Labels.list_for_project(project.uuid)

    %{"task" => detail} = c |> get("#{@base}/tasks/#{t["uuid"]}") |> json_response(200)
    assert detail["subtask_refs"] == []
    refute Map.has_key?(detail, "checklist_items")

    # labels by name again: existing reused, one new
    %{"task" => relabelled} =
      c
      |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"labels" => ["furniture", "Later"]})
      |> json_response(200)

    assert Enum.sort(relabelled["labels"]) == ["Furniture", "Later"]
    assert length(Labels.list_for_project(project.uuid)) == 3

    # updated_since: what moved at or after the moment (inclusive — a change in
    # the same second as `now` is never lost; the caller dedupes by uuid)
    Process.sleep(1100)
    %{"now" => now} = c |> get("#{@base}/tasks") |> json_response(200)
    Process.sleep(1100)

    c
    |> patch_json("#{@base}/tasks/#{first["uuid"]}", %{"waiting_on" => "boss"})
    |> json_response(200)

    %{"tasks" => moved} = c |> get("#{@base}/tasks?updated_since=#{now}") |> json_response(200)
    assert Enum.map(moved, & &1["uuid"]) == [first["uuid"]]
  end

  test "a note's minutes are time: they need time:write, and project time on a project note",
       %{conn: conn, project: project} do
    {:ok, minter} =
      Auth.register_user(%{
        email: "agent-minter-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    # Usage, notes and tasks — but time "none".
    {:ok, _key, narrow} =
      ApiKeys.create(
        project,
        %{
          "name" => "No time",
          "role" => "member",
          "scopes" => ["tasks:read", "tasks:write", "notes:write", "usage:write"]
        },
        actor_uuid: minter.uuid
      )

    c = api(conn, narrow)

    %{"task" => t} =
      c |> post_json("#{@base}/tasks", %{"title" => "Measure"}, idem()) |> json_response(201)

    assert %{"error" => %{"code" => "scope_missing"}} =
             c
             |> post_json(
               "#{@base}/tasks/#{t["uuid"]}/notes",
               %{"summary" => "Measured", "usage" => %{"minutes" => 600}},
               idem()
             )
             |> json_response(403)

    assert Ledger.totals_for_project(project.uuid).ai_minutes in [0, 0.0]

    # Tokens alone stay a usage report.
    assert %{"note" => _} =
             c
             |> post_json(
               "#{@base}/tasks/#{t["uuid"]}/notes",
               %{"summary" => "Measured", "usage" => %{"tokens" => 50}},
               idem()
             )
             |> json_response(201)
  end

  test "project notes and the briefing", %{conn: conn, project: project, token: token} do
    c = api(conn, token)

    %{"task" => t} =
      c
      |> post_json("#{@base}/tasks", %{"title" => "Open one", "waiting_on" => "client"}, idem())
      |> json_response(201)

    %{"task" => _} =
      c |> post_json("#{@base}/tasks", %{"title" => "Done one"}, idem()) |> json_response(201)

    assert %{"note" => note, "entries" => [_ | _]} =
             c
             |> post_json(
               "#{@base}/notes",
               %{
                 "summary" => "Rooms dropdown answered",
                 "outcome" => "done",
                 "usage" => %{"tokens" => 500}
               },
               idem()
             )
             |> json_response(201)

    assert note["kind"] == "agent_note"
    assert Ledger.totals_for_project(project.uuid).tokens == 500.0

    %{"notes" => [one], "count" => 1} = c |> get("#{@base}/notes") |> json_response(200)
    assert one["summary"] == "Rooms dropdown answered"

    later = DateTime.utc_now() |> DateTime.add(60) |> DateTime.to_iso8601()

    %{"notes" => [], "count" => 0} =
      c |> get("#{@base}/notes?since=#{later}") |> json_response(200)

    c
    |> post_json(
      "#{@base}/tasks/#{t["uuid"]}/notes",
      %{"summary" => "Waiting on the CIX set", "outcome" => "blocked"},
      idem()
    )
    |> json_response(201)

    b = c |> get("#{@base}/briefing") |> json_response(200)
    assert b["project"]["completion"] == "auto"
    assert b["open_total"] == 2
    assert b["truncated"] == false
    assert [%{"summary" => "Rooms dropdown answered"}] = b["project_notes"]
    open = Enum.find(b["tasks"], &(&1["uuid"] == t["uuid"]))
    assert open["waiting_on"] == "client"
    assert open["last_outcome"] == "blocked"
    assert open["latest_agent_note"]["summary"] == "Waiting on the CIX set"

    %{"tasks" => [_], "truncated" => true} =
      c |> get("#{@base}/briefing?limit=1") |> json_response(200)

    # the agent's own in-progress task comes first, its latest note is the resume pointer, done today is a tail
    c |> post_json("#{@base}/tasks/#{t["uuid"]}/start", %{}, idem()) |> json_response(200)

    %{"task" => other} =
      c
      |> post_json("#{@base}/tasks", %{"title" => "Third", "priority" => "urgent"}, idem())
      |> json_response(201)

    c |> post_json("#{@base}/tasks/#{other["uuid"]}/complete", %{}, idem()) |> json_response(200)

    b2 = c |> get("#{@base}/briefing") |> json_response(200)
    assert hd(b2["tasks"])["uuid"] == t["uuid"]
    assert b2["counts"]["mine"] == 1
    assert b2["resume"]["task_uuid"] == t["uuid"]
    assert b2["resume"]["summary"] == "Waiting on the CIX set"
    assert [%{"uuid" => done_uuid}] = b2["done_today"]
    assert done_uuid == other["uuid"]
  end

  defmodule FakeInteractions do
    @moduledoc false
    def resource, do: "interactions"
    def scopes, do: %{read: "interactions:read", write: "interactions:write"}
    def action, do: :log_interaction

    def list(_ctx, params),
      do: {:ok, %{interactions: [%{uuid: "i-1", subject: "Call", since: params["since"]}]}}

    # the interaction belongs to ONE project (the test pins it): a lookup from a sub-project has to walk up
    def get(%{project: %{uuid: uuid}}, "01a10000-0000-7000-8000-000000000001") do
      if is_nil(Process.get(:fake_client_root)) or Process.get(:fake_client_root) == uuid,
        do:
          {:ok,
           %{
             interaction: %{
               uuid: "01a10000-0000-7000-8000-000000000001",
               subject: "Kickoff | call"
             }
           }},
        else: {:error, {404, "not_found", "Not on this project.", nil}}
    end

    def get(_ctx, _), do: {:error, {404, "not_found", "No such interaction.", nil}}
  end

  defmodule FakeClient do
    @moduledoc false
    def phoenix_kit_project_extensions do
      [
        %{
          key: "crm_client",
          name: "Client",
          description: "A test client extension",
          permission_actions: [:view, :log_interaction],
          api: PhoenixKitProjects.Web.ApiAgentTest.FakeInteractions
        }
      ]
    end
  end

  test "entries can be read back, with the estimate flag and who recorded them", %{
    conn: conn,
    token: token,
    key: key
  } do
    c = api(conn, token)

    %{"task" => t} =
      c |> post_json("#{@base}/tasks", %{"title" => "Costly"}, idem()) |> json_response(201)

    %{"entries" => [e | _]} =
      c
      |> post_json(
        "#{@base}/tasks/#{t["uuid"]}/usage",
        %{"tokens" => 800, "model" => "claude", "estimated" => true},
        idem()
      )
      |> json_response(201)

    assert e["estimated"] == true
    assert e["model"] == "claude"
    assert e["actor"] == %{"kind" => "ai_agent", "uuid" => key.uuid}

    %{"entries" => on_task, "task_uuid" => _} =
      c |> get("#{@base}/tasks/#{t["uuid"]}/entries") |> json_response(200)

    assert Enum.map(on_task, & &1["uuid"]) == [e["uuid"]]

    %{"entries" => all, "truncated" => false, "limit" => 200} =
      c |> get("#{@base}/entries") |> json_response(200)

    assert e["uuid"] in Enum.map(all, & &1["uuid"])

    c |> post_json("#{@base}/usage", %{"tokens" => 5}, idem()) |> json_response(201)

    %{"entries" => [_], "truncated" => true} =
      c |> get("#{@base}/entries?limit=1") |> json_response(200)

    # a note's usage keeps the flag too, and its entries are whole numbers
    %{"note" => note, "entries" => [ne | _]} =
      c
      |> post_json(
        "#{@base}/tasks/#{t["uuid"]}/notes",
        %{"summary" => "Guessed", "usage" => %{"tokens" => 10, "estimated" => true}},
        idem()
      )
      |> json_response(201)

    assert note["usage"]["estimated"] == true
    assert ne["amount"] === 10
    assert ne["estimated"] == true

    me = c |> get("#{@base}/me") |> json_response(200)
    assert Map.has_key?(me["features"], "labels")
  end

  test "a task links to a client interaction with a mention token; the briefing carries the client",
       %{
         conn: conn,
         project: project
       } do
    previous = Application.get_env(:phoenix_kit_projects, :extension_providers, [])
    Application.put_env(:phoenix_kit_projects, :extension_providers, [FakeClient | previous])
    PhoenixKitProjects.Extensions.Registry.refresh()

    on_exit(fn ->
      Application.put_env(:phoenix_kit_projects, :extension_providers, previous)
      PhoenixKitProjects.Extensions.Registry.refresh()
    end)

    {:ok, _} = PhoenixKitProjects.Extensions.enable(project, "crm_client")
    # the link needs the interactions scope: a key minted now carries it (the setup's does not)
    {:ok, _, scoped} = ApiKeys.create(project, %{"name" => "Linker", "role" => "manager"})
    c = api(conn, scoped)
    uuid = "01a10000-0000-7000-8000-000000000001"

    %{"task" => t} =
      c
      |> post_json("#{@base}/tasks", %{"title" => "From the call", "interaction" => uuid}, idem())
      |> json_response(201)

    assert t["interactions"] == [uuid]

    assert Projects.get_assignment(t["uuid"]).task.description =~
             "#[crm_interaction:#{uuid}|Kickoff   call]"

    # linking again is a no-op; an unknown interaction is a 404
    %{"task" => again} =
      c
      |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"interaction" => uuid})
      |> json_response(200)

    assert again["interactions"] == [uuid]

    # a rewrite of the description does not unlink: the join is the truth and the token comes back
    %{"task" => rewritten} =
      c
      |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"description" => "Rewritten"})
      |> json_response(200)

    assert rewritten["interactions"] == [uuid]

    assert Projects.get_assignment(t["uuid"]).task.description =~
             "Rewritten\n#[crm_interaction:#{uuid}|"

    # the explicit link and unlink calls
    %{"task" => unlinked} =
      c |> delete("#{@base}/tasks/#{t["uuid"]}/interactions/#{uuid}") |> json_response(200)

    assert unlinked["interactions"] == []

    %{"task" => relinked} =
      c
      |> post_json("#{@base}/tasks/#{t["uuid"]}/interactions/#{uuid}", %{})
      |> json_response(200)

    assert relinked["interactions"] == [uuid]

    assert %{"error" => %{"code" => "not_found"}} =
             c
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"interaction" => Ecto.UUID.generate()})
             |> json_response(404)

    # from a sub-project, the client's interaction on the parent still links (the lookup walks up);
    # an unknown one is refused before any task is created
    Process.put(:fake_client_root, project.uuid)

    %{"project" => child} =
      c |> post_json("#{@base}/subprojects", %{"name" => "3D editor"}) |> json_response(201)

    %{"task" => in_child} =
      c
      |> post_json(
        "#{@base}/tasks",
        %{"title" => "From the call, below", "project" => child["uuid"], "interaction" => uuid},
        idem()
      )
      |> json_response(201)

    assert in_child["interactions"] == [uuid]

    assert %{"error" => %{"code" => "not_found"}} =
             c
             |> post_json(
               "#{@base}/tasks",
               %{
                 "title" => "Lost",
                 "project" => child["uuid"],
                 "interaction" => Ecto.UUID.generate()
               },
               idem()
             )
             |> json_response(404)

    refute Enum.any?(Projects.list_assignments(child["uuid"]), &(Assignment.label(&1) == "Lost"))

    # the briefing inside the sub-project still shows the parent's client, and the row its link
    {:ok, _, below} = ApiKeys.create(project, %{"name" => "Below"})

    sub_brief =
      conn
      |> api(below)
      |> get("#{@base}/briefing?project=#{child["uuid"]}")
      |> json_response(200)

    assert sub_brief["client"]["project_uuid"] == project.uuid
    assert [%{"subject" => "Call"}] = sub_brief["client"]["interactions"]

    assert Enum.find(sub_brief["tasks"], &(&1["uuid"] == in_child["uuid"]))["interactions"] == [
             uuid
           ]

    Process.delete(:fake_client_root)

    # the client lines need the interactions scope: a key minted now carries it
    {:ok, _, reader} = ApiKeys.create(project, %{"name" => "Client reader"})
    b = conn |> api(reader) |> get("#{@base}/briefing") |> json_response(200)
    assert [%{"subject" => "Call"}] = b["client"]["interactions"]
    assert b["events"] == []
  end

  test "planned events are readable once the extension is on", %{
    conn: conn,
    project: project,
    token: token
  } do
    c = api(conn, token)

    assert %{"error" => %{"code" => "feature_disabled"}} =
             c |> get("#{@base}/events") |> json_response(403)

    {:ok, _} = PhoenixKitProjects.Extensions.enable(project, "events")

    {:ok, event} =
      PhoenixKitProjects.ProjectEvents.create(project, %{
        title: "Review with the client",
        starts_at: DateTime.add(DateTime.utc_now(), 3600),
        all_day: false
      })

    %{"events" => [%{"uuid" => uuid, "title" => "Review with the client"}], "count" => 1} =
      c |> get("#{@base}/events") |> json_response(200)

    assert uuid == event.uuid

    assert %{"event" => %{"uuid" => ^uuid}} =
             c |> get("#{@base}/events/#{uuid}") |> json_response(200)

    assert %{"error" => %{"code" => "not_found"}} =
             c |> get("#{@base}/events/#{Ecto.UUID.generate()}") |> json_response(404)

    # the briefing lists what is coming up
    %{"events" => [%{"uuid" => ^uuid}]} = c |> get("#{@base}/briefing") |> json_response(200)

    assert %{"events" => [%{"cancelled_at" => nil}]} =
             c |> get("#{@base}/events") |> json_response(200)

    # Called off: still listed, marked; no longer coming up.
    {:ok, _} = PhoenixKitProjects.ProjectEvents.cancel(event)

    assert %{"events" => [%{"uuid" => ^uuid, "cancelled_at" => at}]} =
             c |> get("#{@base}/events") |> json_response(200)

    assert {:ok, _, 0} = DateTime.from_iso8601(at)

    assert %{"event" => %{"cancelled_at" => ^at}} =
             c |> get("#{@base}/events/#{uuid}") |> json_response(200)

    assert %{"events" => []} = c |> get("#{@base}/briefing") |> json_response(200)

    # `cancelled=false` leaves it out; `true` is the default; anything else a 422.
    assert %{"events" => [], "count" => 0} =
             c |> get("#{@base}/events?cancelled=false") |> json_response(200)

    assert %{"events" => [%{"uuid" => ^uuid}]} =
             c |> get("#{@base}/events?cancelled=true") |> json_response(200)

    assert %{"error" => %{"code" => "validation_failed"}} =
             c |> get("#{@base}/events?cancelled=no") |> json_response(422)
  end

  test "bad shapes are refused, not dropped: labels, completion, a bad interaction on update",
       %{
         conn: conn,
         project: project,
         token: token
       } do
    c = api(conn, token)
    {:ok, _} = Features.set_flags(project, %{"labels" => true})

    %{"task" => t} =
      c
      |> post_json(
        "#{@base}/tasks",
        %{"title" => "Shapes"},
        idem()
      )
      |> json_response(201)

    long = String.duplicate("x", 61)

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"labels" => _}}} =
             c
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"labels" => [long]})
             |> json_response(422)

    assert %{"error" => %{"code" => "validation_failed"}} =
             c
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{"labels" => "furniture"})
             |> json_response(422)

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"completion" => _}}} =
             c
             |> post_json("#{@base}/subprojects", %{"name" => "Odd", "completion" => "bogus"})
             |> json_response(422)

    # an unknown interaction on update is refused BEFORE the text changes
    assert %{"error" => %{"code" => "not_found"}} =
             c
             |> patch_json("#{@base}/tasks/#{t["uuid"]}", %{
               "title" => "Renamed",
               "interaction" => Ecto.UUID.generate()
             })
             |> json_response(404)

    assert %{"task" => %{"title" => "Shapes"}} =
             c |> get("#{@base}/tasks/#{t["uuid"]}") |> json_response(200)

    # a retry while the first is still running answers 409, never a second task
    {:ok, pending} =
      %ApiIdempotency{}
      |> ApiIdempotency.changeset(%{
        api_key_uuid: elem(ApiKeys.authenticate(token), 1).uuid,
        # stored per project (V24): the header scoped to the key's home
        idempotency_key: Json.idempotency_scope("held", project.uuid),
        status: 0,
        body: %{}
      })
      |> Repo.insert()

    assert pending.status == 0

    # a LIVE first request holds the key's lock (a session of its own)
    holder = IdempotencyHold.hold(pending.api_key_uuid, pending.idempotency_key)

    assert %{"error" => %{"code" => "in_progress"}} =
             c
             |> post_json("#{@base}/tasks", %{"title" => "Twice"}, [{"idempotency-key", "held"}])
             |> json_response(409)

    refute Enum.any?(Projects.list_assignments(project.uuid), &(Assignment.label(&1) == "Twice"))

    # the first request dies: its connection closes, the lock goes, the retry
    # finds a pending row nobody holds and runs the work — once
    IdempotencyHold.release(holder)

    assert %{"task" => %{"title" => "Twice"}} =
             c
             |> post_json("#{@base}/tasks", %{"title" => "Twice"}, [{"idempotency-key", "held"}])
             |> json_response(201)

    assert %{"task" => %{"title" => "Twice"}} =
             replay =
             c
             |> post_json("#{@base}/tasks", %{"title" => "Twice"}, [{"idempotency-key", "held"}])
             |> json_response(201)

    assert replay

    assert Enum.count(Projects.list_assignments(project.uuid), &(Assignment.label(&1) == "Twice")) ==
             1
  end

  test "ledger corrections: own entries under the policy, any for a manager key", %{
    conn: conn,
    project: project,
    token: token,
    token_b: token_b,
    key_b: key_b
  } do
    {:ok, _} = Features.set_flags(project, %{"project_time" => true})
    a = api(conn, token)
    b = api(conn, token_b)

    %{"entry" => e} =
      b |> post_json("#{@base}/time", %{"minutes" => 90}, idem()) |> json_response(201)

    assert %{"entry" => %{"amount" => 9}} =
             b
             |> patch_json("#{@base}/entries/#{e["uuid"]}", %{"minutes" => 9})
             |> json_response(200)

    _ = set_policy(project, %{"amend_own_ledger" => false})

    assert %{"error" => %{"code" => "amend_not_allowed"}} =
             b
             |> patch_json("#{@base}/entries/#{e["uuid"]}", %{"minutes" => 10})
             |> json_response(403)

    # the manager key corrects anyone's
    assert %{"deleted" => _} = a |> delete("#{@base}/entries/#{e["uuid"]}") |> json_response(200)
    assert Ledger.get_entry(e["uuid"]) == nil
    assert key_b.role == "member"

    assert %{"error" => %{"code" => "not_found"}} =
             a |> delete("#{@base}/entries/#{Ecto.UUID.generate()}") |> json_response(404)

    # a tokens entry takes `amount`; a billable row is never erased over the API
    %{"entries" => [tok | _]} =
      b
      |> post_json("#{@base}/usage", %{"tokens" => 900, "estimated" => true}, idem())
      |> json_response(201)

    _ = set_policy(project, %{"amend_own_ledger" => true})

    assert %{"entry" => %{"amount" => 450}} =
             b
             |> patch_json("#{@base}/entries/#{tok["uuid"]}", %{"amount" => 450})
             |> json_response(200)

    {:ok, billable} =
      Ledger.log_time(project.uuid, 30,
        billable: true,
        actor_kind: "user",
        actor_uuid: Ecto.UUID.generate()
      )

    assert %{"error" => %{"code" => "billable_entry"}} =
             a |> delete("#{@base}/entries/#{billable.uuid}") |> json_response(403)
  end
end
