defmodule PhoenixKitProjects.IdempotencyRetentionTest do
  @moduledoc """
  A stored Idempotency-Key answer is replayed for `ApiKeys.retention_hours/0`
  (72 h); past that the row is dropped and the same header runs as a new
  request. The rows were kept for ever before, so a key reused weeks later
  answered with the first request's response.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query

  alias PhoenixKitProjects.ApiKeys
  alias PhoenixKitProjects.Schemas.ApiIdempotency

  setup do
    project = fixture_project(%{"name" => "Retention #{System.unique_integer([:positive])}"})
    {:ok, key, _} = ApiKeys.create(project, %{"name" => "k"})
    counter = :counters.new(1, [])

    fun = fn ->
      :counters.add(counter, 1, 1)
      {201, %{"n" => :counters.get(counter, 1)}}
    end

    %{key: key, fun: fun}
  end

  defp age!(key, header, hours) do
    from(i in ApiIdempotency, where: i.api_key_uuid == ^key.uuid and i.idempotency_key == ^header)
    |> PhoenixKit.RepoHelper.repo().update_all(
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -hours * 3600, :second)]
    )
  end

  test "the window is 72 hours" do
    assert ApiKeys.retention_hours() == 72
  end

  test "an answer stored inside the window is still replayed", %{key: key, fun: fun} do
    assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "inside", fun)
    age!(key, "inside", 71)
    assert {:replay, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "inside", fun)
  end

  test "an answer stored past the window is not replayed: the request runs as new",
       %{key: key, fun: fun} do
    assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "old", fun)
    age!(key, "old", 73)

    assert {:ok, 201, %{"n" => 2}} = ApiKeys.idempotent(key, "old", fun)
    # …and is stored again, replayed from now on.
    assert {:replay, 201, %{"n" => 2}} = ApiKeys.idempotent(key, "old", fun)
  end

  # Expired answers are deleted only on that API key's next write (no sweep:
  # deleting is left as it is). Whether or not the delete happened, an
  # expired answer must never be replayed.
  test "an expired answer still in the table is not replayed", %{key: key, fun: fun} do
    repo = PhoenixKit.RepoHelper.repo()
    assert {:ok, 201, %{"n" => 1}} = ApiKeys.idempotent(key, "kept", fun)
    age!(key, "kept", 73)

    # The prune does not get to the row (rolled back with the test).
    repo.query!("""
    CREATE FUNCTION pk_test_keep_idempotency() RETURNS trigger AS $$
    BEGIN RETURN NULL; END $$ LANGUAGE plpgsql
    """)

    repo.query!("""
    CREATE TRIGGER pk_test_keep_idempotency BEFORE DELETE ON phoenix_kit_project_api_idempotency
    FOR EACH ROW EXECUTE FUNCTION pk_test_keep_idempotency()
    """)

    assert {:ok, 201, %{"n" => 2}} = ApiKeys.idempotent(key, "kept", fun)
    assert {:replay, 201, %{"n" => 2}} = ApiKeys.idempotent(key, "kept", fun)
  end

  test "a pending reservation is never pruned, however old", %{key: key, fun: fun} do
    PhoenixKit.RepoHelper.repo().insert_all(ApiIdempotency, [
      %{api_key_uuid: key.uuid, idempotency_key: "pending", status: 0, body: %{}}
    ])

    age!(key, "pending", 100)
    assert {:ok, 201, _} = ApiKeys.idempotent(key, "other", fun)

    assert PhoenixKit.RepoHelper.repo().get_by(ApiIdempotency,
             api_key_uuid: key.uuid,
             idempotency_key: "pending"
           )
  end
end
