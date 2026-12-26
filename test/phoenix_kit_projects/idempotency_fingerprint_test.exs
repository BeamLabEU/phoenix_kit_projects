defmodule PhoenixKitProjects.IdempotencyFingerprintTest do
  @moduledoc """
  An `Idempotency-Key` is bound to the request it was first used for (V32
  `request_hash`, decision D10 of 2026-12-26). The same header with a
  DIFFERENT request is refused with 409 `idempotency_key_reused` and runs
  nothing; before, it replayed the first request's answer, so an agent that
  posted 30 minutes and then 45 under one key was told 45 went through.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{ApiKeys, Features, Ledger}
  alias PhoenixKitProjects.Schemas.ApiIdempotency
  alias PhoenixKitProjects.Web.Api.Json

  @base "/api/projects/v1"

  setup do
    project = fixture_project(%{"name" => "Fingerprint #{System.unique_integer([:positive])}"})
    {:ok, key, _} = ApiKeys.create(project, %{"name" => "k"})
    counter = :counters.new(1, [])

    fun = fn ->
      :counters.add(counter, 1, 1)
      {201, %{"n" => :counters.get(counter, 1)}}
    end

    %{project: project, key: key, fun: fun, counter: counter}
  end

  defp row(key, header),
    do:
      PhoenixKit.RepoHelper.repo().get_by(ApiIdempotency,
        api_key_uuid: key.uuid,
        idempotency_key: header
      )

  defp pending!(key, header, hash, hours_ago) do
    PhoenixKit.RepoHelper.repo().insert_all(ApiIdempotency, [
      %{
        api_key_uuid: key.uuid,
        idempotency_key: header,
        status: 0,
        body: %{},
        request_hash: hash,
        inserted_at:
          DateTime.utc_now()
          |> DateTime.add(-hours_ago * 3600, :second)
          |> DateTime.truncate(:second)
      }
    ])
  end

  describe "ApiKeys.idempotent/4" do
    test "the same request under the same header is replayed", %{key: key, fun: fun} do
      assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "h", fun, "aaa")
      assert {:replay, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "h", fun, "aaa")
      assert row(key, "h").request_hash == "aaa"
    end

    test "another request under the same header is refused and runs nothing",
         %{key: key, fun: fun, counter: counter} do
      assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "h", fun, "aaa")

      assert {:ok, 409, %{error: %{code: "idempotency_key_reused", details: details}}} =
               ApiKeys.idempotent(key, "h", fun, "bbb")

      assert is_binary(details.first_request_at)
      assert :counters.get(counter, 1) == 1
      # the first answer is still what the first request's retry gets
      assert {:replay, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "h", fun, "aaa")
    end

    test "a row stored before V32 (no hash) replays as before", %{key: key, fun: fun} do
      assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "legacy", fun)
      assert row(key, "legacy").request_hash == nil
      assert {:replay, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "legacy", fun, "anything")
    end

    test "a dead request's reservation is taken over only by the same request",
         %{key: key, fun: fun, counter: counter} do
      pending!(key, "dead", "aaa", 0)

      assert {:ok, 409, %{error: %{code: "idempotency_key_reused"}}} =
               ApiKeys.idempotent(key, "dead", fun, "bbb")

      assert :counters.get(counter, 1) == 0
      assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "dead", fun, "aaa")
    end

    test "a dead reservation past the window binds its header no more", %{key: key, fun: fun} do
      pending!(key, "stale", "aaa", 100)
      assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "stale", fun, "bbb")
      assert row(key, "stale").request_hash == "bbb"
    end

    test "a taken-over reservation starts its window again and takes the hash it lacked",
         %{key: key, fun: fun} do
      pending!(key, "old", nil, 100)

      assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "old", fun, "aaa")
      stored = row(key, "old")
      assert stored.request_hash == "aaa"
      assert DateTime.diff(DateTime.utc_now(), stored.inserted_at) < 60
      # kept, not pruned at the next call
      assert {:replay, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "old", fun, "aaa")
    end
  end

  describe "Json.request_hash/1" do
    defp conn_for(method, path, body, query \\ %{}),
      do: %Plug.Conn{method: method, request_path: path, body_params: body, query_params: query}

    test "key order does not count; a value, the path, the method or the query does" do
      a = Json.request_hash(conn_for("POST", "/time", %{"minutes" => 30, "note" => "x"}))
      assert a == Json.request_hash(conn_for("POST", "/time", %{"note" => "x", "minutes" => 30}))
      assert is_binary(a) and byte_size(a) == 64

      refute a == Json.request_hash(conn_for("POST", "/time", %{"minutes" => 45, "note" => "x"}))

      refute a ==
               Json.request_hash(conn_for("POST", "/time", %{"minutes" => "30", "note" => "x"}))

      refute a == Json.request_hash(conn_for("POST", "/usage", %{"minutes" => 30, "note" => "x"}))
      refute a == Json.request_hash(conn_for("PATCH", "/time", %{"minutes" => 30, "note" => "x"}))

      refute a ==
               Json.request_hash(
                 conn_for("POST", "/time", %{"minutes" => 30, "note" => "x"}, %{"project" => "B"})
               )
    end

    test "an unparsed body hashes as an empty one rather than failing" do
      assert is_binary(
               Json.request_hash(
                 conn_for("POST", "/time", %Plug.Conn.Unfetched{aspect: :body_params})
               )
             )
    end
  end

  describe "over the API" do
    setup %{project: project} do
      {:ok, _} = Features.set_flags(project, %{"project_time" => true})

      {:ok, user} =
        Auth.register_user(%{
          email: "fp-#{System.unique_integer([:positive])}@example.com",
          password: "ValidPassword123!"
        })

      {:ok, _key, token} =
        ApiKeys.create(project, %{"name" => "Agent", "role" => "manager"}, actor_uuid: user.uuid)

      %{token: token}
    end

    defp post_time(conn, token, minutes) do
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("accept", "application/json")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("idempotency-key", "turn-7-time")
      |> post("#{@base}/time", JSON.encode!(%{"minutes" => minutes}))
    end

    test "30 minutes then 45 under one key: the 45 is refused, never answered as recorded",
         %{conn: conn, token: token, project: project} do
      assert %{"entry" => %{"uuid" => uuid}} = conn |> post_time(token, 30) |> json_response(201)

      second = post_time(build_conn(), token, 45)
      assert %{"error" => %{"code" => "idempotency_key_reused"}} = json_response(second, 409)
      assert get_resp_header(second, "idempotent-replayed") == []

      # a true retry still gets the first answer
      replay = post_time(build_conn(), token, 30)
      assert %{"entry" => %{"uuid" => ^uuid}} = json_response(replay, 201)
      assert get_resp_header(replay, "idempotent-replayed") == ["true"]

      assert [%{uuid: ^uuid}] = Ledger.list_entries(project.uuid)
    end
  end
end
