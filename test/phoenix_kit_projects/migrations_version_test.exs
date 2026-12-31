defmodule PhoenixKitProjects.MigrationsVersionTest do
  @moduledoc """
  How the chain reads its installed version, through core's
  `PhoenixKit.Migrations.ModuleChain`: a missing table, each marker form, and a
  table without a marker. These are the answers the module's own reader gave
  before it moved to core, so an installed site reads the same version.
  """
  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKit.Migrations.ModuleChain
  alias PhoenixKitProjects.Migrations.Schema, as: Chain
  alias PhoenixKitProjects.Test.Repo, as: VersionRepo

  @moduletag :integration

  defmodule UnreachableRepo do
    @moduledoc false
    def query(_sql, _params, _opts \\ []),
      do: {:error, %DBConnection.ConnectionError{message: "connection refused"}}
  end

  @prefix "pk_mc_version_test"
  @table "phoenix_kit_projects"

  setup do
    VersionRepo.query!("CREATE SCHEMA #{@prefix}")
    :ok
  end

  defp create_version_table(comment) do
    VersionRepo.query!("CREATE TABLE #{@prefix}.#{@table} (id integer)")

    if comment do
      VersionRepo.query!("COMMENT ON TABLE #{@prefix}.#{@table} IS '#{comment}'")
    end
  end

  test "a schema without the version table reads 0" do
    assert Chain.migrated_version_runtime(prefix: @prefix) == 0
    assert Chain.migrated_version_runtime(%{prefix: @prefix}) == 0
  end

  for {comment, expected} <- [
        {nil, 1},
        {"pkp_schema:33", 33},
        {"pkp_schema:2", 2},
        {"pkp_schema:x", 1},
        {"pkp_schema:33 ", 1},
        {"33", 1},
        {"not a version", 1}
      ] do
    test "a version table commented #{inspect(comment)} reads #{expected}" do
      create_version_table(unquote(comment))
      assert Chain.migrated_version_runtime(prefix: @prefix) == unquote(expected)
    end
  end

  test "the test database's own install reads the current version" do
    assert Chain.migrated_version_runtime() == Chain.current_version()
  end

  # 0 means "not installed", which `mix phoenix_kit.update` answers with a
  # migration whose rollback drops the tables.
  test "a database that cannot be read raises, never 0" do
    repo = Application.fetch_env!(:phoenix_kit, :repo)
    on_exit(fn -> Application.put_env(:phoenix_kit, :repo, repo) end)
    Application.put_env(:phoenix_kit, :repo, UnreachableRepo)

    assert_raise ModuleChain.UnreadableError, ~r/connection refused/, fn ->
      Chain.migrated_version_runtime(prefix: "public")
    end
  end

  test "an invalid prefix raises instead of reading 0" do
    assert_raise ArgumentError, fn -> Chain.migrated_version_runtime(prefix: "bad prefix") end
  end
end
