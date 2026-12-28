defmodule PhoenixKitProjects.Web.ApiRefusedTest do
  @moduledoc """
  A move the conditions or the strict order stop is a 409 `refused` over the
  API, with the reasons as data and the written words in `message`; the
  agent ticks nothing by itself. A refusal is not a failed write: the
  history gets no line for it. Each refusal has its twin that goes through.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiKeys, Checks, Features, Outline, Projects, TaskConversion}
  alias PhoenixKitProjects.Schemas.ApiIdempotency
  alias PhoenixKitProjects.Test.{FakeCheckProvider, Repo}

  @base "/api/projects/v1"

  setup do
    project = fixture_project()
    {:ok, _} = Projects.start_project(project)

    {:ok, user} =
      Auth.register_user(%{
        email: "refused-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    user = PhoenixKitProjects.Test.Access.grant_projects!(user)

    {:ok, _key, token} =
      ApiKeys.create(
        project,
        %{"name" => "Runner", "role" => "member", "scopes" => ["tasks:read", "status:write"]},
        actor_uuid: user.uuid
      )

    {:ok, project: project, token: token, user: user}
  end

  defp task!(project, title, checks \\ []) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => "todo"},
        checks: checks
      )

    a
  end

  defp post_to(conn, token, path) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post("#{@base}#{path}", "{}")
  end

  defp failed_entries(uuid),
    do: Enum.filter(list_activities(), &(&1.resource_uuid == uuid and &1.mode == "failed"))

  test "a task that went to another project while it was being closed: 409 conflict", ctx do
    paid = %{"phase" => "finish", "mode" => "system", "check_key" => "host.paid"}
    parent = task!(ctx.project, "Fit")
    a = task!(ctx.project, "Cut", [])
    {:ok, _} = Outline.move(a, parent.uuid, :last)

    # The application is asked between the read and the write.
    FakeCheckProvider.install(fn questions ->
      {:ok, _} = TaskConversion.to_subproject(Projects.get_assignment(parent.uuid))
      FakeCheckProvider.yes(questions)
    end)

    {:ok, _} = Checks.replace(a, [Map.put(paid, "title", "Paid")], system_rights?: true)

    body = ctx.conn |> post_to(ctx.token, "/tasks/#{a.uuid}/complete") |> json_response(409)
    assert %{"error" => %{"code" => "conflict"}} = body
    assert %{status: "todo", project_uuid: moved_to} = Projects.get_assignment(a.uuid)
    assert moved_to != ctx.project.uuid
  end

  test "start: 409 refused with the conditions as data, then 200 once they are ticked", ctx do
    a = task!(ctx.project, "Measure", [%{"phase" => "start", "title" => "Keys"}])

    body = ctx.conn |> post_to(ctx.token, "/tasks/#{a.uuid}/start") |> json_response(409)
    assert %{"error" => %{"code" => "refused", "message" => message, "details" => details}} = body
    assert message =~ "Keys"

    assert [%{"kind" => "check", "title" => "Keys", "phase" => "start", "uuid" => check}] =
             details["reasons"]

    assert is_binary(check)
    assert Projects.get_assignment(a.uuid).status == "todo"
    assert failed_entries(a.uuid) == []

    for c <- Checks.list(a.uuid), do: {:ok, _} = Checks.tick(c.uuid, assignment_uuid: a.uuid)

    assert %{"task" => %{"status" => "in_progress"}} =
             ctx.conn |> post_to(ctx.token, "/tasks/#{a.uuid}/start") |> json_response(200)
  end

  test "a refusal is not kept under an Idempotency-Key; the answer that follows is", ctx do
    a = task!(ctx.project, "Measure", [%{"phase" => "start", "title" => "Keys"}])
    conn = put_req_header(ctx.conn, "idempotency-key", "start-#{a.uuid}")

    assert conn |> post_to(ctx.token, "/tasks/#{a.uuid}/start") |> json_response(409)
    assert Repo.aggregate(ApiIdempotency, :count) == 0

    for c <- Checks.list(a.uuid), do: {:ok, _} = Checks.tick(c.uuid, assignment_uuid: a.uuid)

    started = post_to(conn, ctx.token, "/tasks/#{a.uuid}/start")
    assert %{"task" => %{"status" => "in_progress"}} = json_response(started, 200)
    assert get_resp_header(started, "idempotent-replayed") == []

    again = post_to(conn, ctx.token, "/tasks/#{a.uuid}/start")
    assert %{"task" => %{"status" => "in_progress"}} = json_response(again, 200)
    assert get_resp_header(again, "idempotent-replayed") == ["true"]
  end

  test "complete: both kinds are named, and a jump from todo is judged", ctx do
    a =
      task!(ctx.project, "Measure", [
        %{"phase" => "start", "title" => "Keys"},
        %{"phase" => "finish", "title" => "Paid"}
      ])

    body = ctx.conn |> post_to(ctx.token, "/tasks/#{a.uuid}/complete") |> json_response(409)
    titles = for %{"title" => t} <- body["error"]["details"]["reasons"], do: t
    assert Enum.sort(titles) == ["Keys", "Paid"]
  end

  test "under the strict order: an order reason names the task to close first", ctx do
    {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
    a = task!(ctx.project, "First")
    b = task!(ctx.project, "Second")
    {:ok, _} = Projects.add_dependency(b.uuid, a.uuid)

    body = ctx.conn |> post_to(ctx.token, "/tasks/#{b.uuid}/start") |> json_response(409)

    assert [%{"kind" => "order", "uuid" => uuid, "label" => "First"}] =
             body["error"]["details"]["reasons"]

    assert uuid == a.uuid

    assert %{"task" => %{"status" => "done"}} =
             ctx.conn |> post_to(ctx.token, "/tasks/#{a.uuid}/complete") |> json_response(200)

    assert %{"task" => %{"status" => "in_progress"}} =
             ctx.conn |> post_to(ctx.token, "/tasks/#{b.uuid}/start") |> json_response(200)
  end

  describe "a blocker in a project above" do
    setup ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      gate = task!(ctx.project, "Gate")

      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(ctx.project.uuid, %{"name" => "Kid"})

      {:ok, _} = Projects.start_project(child)
      inner = task!(child, "Inner")
      {:ok, _} = Projects.add_dependency(link.uuid, gate.uuid)

      {:ok, _key, kid_token} =
        ApiKeys.create(
          child,
          %{
            "name" => "Kid runner",
            "role" => "member",
            "scopes" => ["tasks:read", "status:write"]
          },
          actor_uuid: ctx.user.uuid
        )

      {:ok, child: child, gate: gate, inner: inner, kid_token: kid_token}
    end

    test "a key that reaches the project above is told which task to close", ctx do
      body =
        ctx.conn |> post_to(ctx.token, "/tasks/#{ctx.inner.uuid}/start") |> json_response(409)

      assert [%{"kind" => "order", "uuid" => uuid, "label" => "Gate", "project_uuid" => project}] =
               body["error"]["details"]["reasons"]

      assert uuid == ctx.gate.uuid
      assert project == ctx.project.uuid
      assert body["error"]["message"] =~ "Gate"
    end

    test "a key that does not reach it is told where, and neither the title nor the uuid", ctx do
      body =
        ctx.conn |> post_to(ctx.kid_token, "/tasks/#{ctx.inner.uuid}/start") |> json_response(409)

      assert [reason] = body["error"]["details"]["reasons"]
      assert reason == %{"kind" => "order", "project_uuid" => ctx.project.uuid}

      message = body["error"]["message"]
      assert message =~ "outside this project"
      refute message =~ "Gate"
      refute inspect(body) =~ ctx.gate.uuid
      assert Projects.get_assignment(ctx.inner.uuid).status == "todo"
    end

    test "a key that may not read tasks above is told no more than one that is not there", ctx do
      {:ok, key, token} =
        ApiKeys.create(
          ctx.child,
          %{"name" => "Events", "role" => "member", "scopes" => ["tasks:read", "status:write"]},
          actor_uuid: ctx.user.uuid
        )

      {:ok, _} = ApiKeys.put_grant(key, ctx.project.uuid, %{"scopes" => ["events:read"]})

      body = ctx.conn |> post_to(token, "/tasks/#{ctx.inner.uuid}/start") |> json_response(409)

      assert body["error"]["details"]["reasons"] ==
               [%{"kind" => "order", "project_uuid" => ctx.project.uuid}]

      refute body["error"]["message"] =~ "Gate"
    end
  end

  test "a sub-project the key cannot reach is not named when its row is in the way", ctx do
    {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})

    {:ok, %{assignment: link}} =
      Projects.create_subproject(ctx.project.uuid, %{"name" => "Secret block"})

    b = task!(ctx.project, "After")
    {:ok, _} = Projects.add_dependency(b.uuid, link.uuid)

    # The twin: a key that covers the sub-projects is told.
    named = ctx.conn |> post_to(ctx.token, "/tasks/#{b.uuid}/start") |> json_response(409)
    assert named["error"]["message"] =~ "Secret block"

    {:ok, _key, token} =
      ApiKeys.create(
        ctx.project,
        %{
          "name" => "Here only",
          "role" => "member",
          "scopes" => ["tasks:read", "status:write"],
          "inherit" => false
        },
        actor_uuid: ctx.user.uuid
      )

    assert ctx.conn
           |> put_req_header("authorization", "Bearer #{token}")
           |> get("#{@base}/tasks/#{link.uuid}")
           |> json_response(404)

    body = ctx.conn |> post_to(token, "/tasks/#{b.uuid}/start") |> json_response(409)

    assert body["error"]["details"]["reasons"] ==
             [%{"kind" => "order", "project_uuid" => ctx.project.uuid}]

    refute inspect(body) =~ "Secret block"
    refute inspect(body) =~ link.uuid
  end

  test "under the strict order a waiting step is not released before its turn", ctx do
    {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
    a = task!(ctx.project, "First")
    b = task!(ctx.project, "Second")
    {:ok, _} = Projects.add_dependency(b.uuid, a.uuid)
    {:ok, _} = Projects.update_assignment_status(b, %{status: "waiting"})
    before = length(list_activities())

    body = ctx.conn |> release(ctx.token, b) |> json_response(409)
    assert %{"code" => "refused", "message" => message, "details" => details} = body["error"]
    assert message =~ "First"
    assert [%{"kind" => "order", "label" => "First"}] = details["reasons"]
    assert Projects.get_assignment(b.uuid).status == "waiting"
    assert length(list_activities()) == before

    # The twin: without the flag it is.
    {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => false})

    assert %{"task" => %{"status" => "todo"}} =
             ctx.conn |> release(ctx.token, b) |> json_response(200)
  end

  defp release(conn, token, a) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post("#{@base}/tasks/#{a.uuid}/transition", JSON.encode!(%{"status" => "todo"}))
  end

  test "a reopen is never refused", ctx do
    a = task!(ctx.project, "Measure", [%{"phase" => "finish", "title" => "Paid"}])

    {1, _} =
      Repo.update_all(
        from(x in PhoenixKitProjects.Schemas.Assignment, where: x.uuid == ^a.uuid),
        set: [status: "done"]
      )

    assert %{"task" => %{"status" => "todo"}} =
             ctx.conn |> post_to(ctx.token, "/tasks/#{a.uuid}/reopen") |> json_response(200)
  end

  describe "many lines at once" do
    defp batch(conn, token, lines) do
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
      |> post("#{@base}/tasks/batch", JSON.encode!(%{"lines" => lines}))
      |> json_response(201)
    end

    defp manager_token(ctx) do
      {:ok, _key, token} =
        ApiKeys.create(ctx.project, %{"name" => "Boss", "role" => "manager"},
          actor_uuid: ctx.user.uuid
        )

      token
    end

    test "a line sent done is made waiting under the strict order", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      token = manager_token(ctx)

      %{"tasks" => [task]} = batch(ctx.conn, token, [%{"text" => "Ready", "done" => true}])
      assert task["status"] == "waiting"
    end

    test "the twin: without the flag the same line is done", ctx do
      token = manager_token(ctx)
      %{"tasks" => [task]} = batch(ctx.conn, token, [%{"text" => "Ready", "done" => true}])
      assert task["status"] == "done"
    end
  end
end
