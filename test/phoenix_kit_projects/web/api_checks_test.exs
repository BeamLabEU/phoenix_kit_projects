defmodule PhoenixKitProjects.Web.ApiChecksTest do
  @moduledoc """
  A task's conditions over the API are read only: `checks` on a task, one
  read for a whole list, nothing on a sub-project's row, and no call that
  ticks one.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiKeys, Checks, Projects, QueryCounter}

  @base "/api/projects/v1"
  @table "phoenix_kit_project_assignment_checks"

  setup do
    project = fixture_project()
    {:ok, _} = Projects.start_project(project)

    {:ok, user} =
      Auth.register_user(%{
        email: "api-checks-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    {:ok, _key, token} =
      ApiKeys.create(project, %{"name" => "Reader", "role" => "manager"}, actor_uuid: user.uuid)

    {:ok, project: project, token: token, user: user}
  end

  defp api(conn, token) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json")
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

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

  test "a task lists its conditions: before it starts first, each with its tick", ctx do
    a =
      task!(ctx.project, "Measure", [
        c("finish", "Paid"),
        c("start", "Keys"),
        c("start", "Plan")
      ])

    [keys | _] = Checks.list(a.uuid)
    assert keys.title == "Keys"
    {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)

    %{"task" => task} =
      ctx.conn |> api(ctx.token) |> get("#{@base}/tasks/#{a.uuid}") |> json_response(200)

    assert [
             %{"phase" => "start", "title" => "Keys"} = first,
             %{"phase" => "start", "title" => "Plan", "checked_at" => nil},
             %{"phase" => "finish", "title" => "Paid", "checked_by" => nil}
           ] = task["checks"]

    assert first["uuid"] == keys.uuid
    assert is_binary(first["checked_at"])
    assert first["checked_by"] == ctx.user.uuid
    assert first["checked_by_key"] == nil

    # A manual condition: the system's fields are there, empty (V32).
    assert Map.keys(first) |> Enum.sort() ==
             ~w(check_key checked_at checked_by checked_by_key checked_by_system hint_code mode params phase title uuid)

    assert %{
             "mode" => "manual",
             "check_key" => nil,
             "params" => %{},
             "checked_by_system" => false,
             "hint_code" => nil
           } = first
  end

  test "a step closed as not needed says so: done, but no work done", ctx do
    {:ok, a} =
      ctx.project |> task!("Lift") |> Projects.update_assignment_form(%{"optional" => true})

    done = task!(ctx.project, "Cut")

    read = fn path ->
      ctx.conn |> api(ctx.token) |> get(@base <> path) |> json_response(200)
    end

    assert %{"task" => %{"optional" => true, "skipped" => false}} = read.("/tasks/#{a.uuid}")

    closed = %{status: "done", completed_at: DateTime.utc_now()}
    {:ok, _} = Projects.update_assignment_status(a, Map.put(closed, :skipped, true))
    {:ok, _} = Projects.update_assignment_status(done, closed)

    by_title = Map.new(read.("/tasks")["tasks"], &{&1["title"], &1})
    assert %{"status" => "done", "optional" => true, "skipped" => true} = by_title["Lift"]
    assert %{"status" => "done", "optional" => false, "skipped" => false} = by_title["Cut"]

    done_today = Map.new(read.("/briefing")["done_today"], &{&1["title"], &1["skipped"]})
    assert done_today == %{"Lift" => true, "Cut" => false}
  end

  test "a task with none says an empty list", ctx do
    a = task!(ctx.project, "Plain")

    %{"task" => task} =
      ctx.conn |> api(ctx.token) |> get("#{@base}/tasks/#{a.uuid}") |> json_response(200)

    assert task["checks"] == []
  end

  test "the list carries each task's own, read in one go however many tasks there are", ctx do
    one = task!(ctx.project, "One", [c("start", "A")])
    two = task!(ctx.project, "Two", [c("finish", "B"), c("finish", "C")])
    _none = task!(ctx.project, "Three")

    read = fn ->
      ctx.conn |> api(ctx.token) |> get("#{@base}/tasks") |> json_response(200)
    end

    {%{"tasks" => tasks}, _} = QueryCounter.count(read)
    by_title = Map.new(tasks, &{&1["title"], &1["checks"]})

    assert [%{"title" => "A"}] = by_title["One"]
    assert for(%{"title" => t} <- by_title["Two"], do: t) == ["B", "C"]
    assert by_title["Three"] == []
    assert one.uuid != two.uuid

    reads = fn ->
      QueryCounter.statements(read) |> Enum.count(&String.contains?(&1, @table))
    end

    assert reads.() == 1

    for n <- 1..4, do: task!(ctx.project, "More #{n}", [c("start", "X#{n}")])
    assert reads.() == 1
  end

  test "a sub-project's row has none, and reads none", ctx do
    {:ok, _} = Projects.create_subproject(ctx.project.uuid, %{"name" => "Kid"})

    %{"tasks" => tasks} =
      ctx.conn |> api(ctx.token) |> get("#{@base}/tasks") |> json_response(200)

    assert [%{"kind" => "subproject", "checks" => []}] = tasks
  end

  test "there is no call that ticks a condition", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)

    for path <- ["/checks/#{keys.uuid}/tick", "/tasks/#{a.uuid}/checks/#{keys.uuid}"] do
      conn =
        ctx.conn
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> post("#{@base}#{path}", "{}")

      assert conn.status in [404, 405]
    end

    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end
end
