defmodule PhoenixKitProjects.Test.FakeCheckCatalog do
  @moduledoc """
  A stand-in for the catalog of the checks an application declares
  (`PhoenixKitProjects.CheckCatalog`), for the tests of the writes of
  conditions: `use_catalog/1` switches it on for one test and puts the
  states of the checks; `host.paid` is described (an integer percent),
  `host.kind` too (a select and a string).
  """

  @behaviour PhoenixKitProjects.CheckCatalog

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Uses this catalog for the test, with `states` (`%{key => state}`); a key
  not there is in `opts[:default]` (`:undeclared` unless told). The checks
  are described (`host.paid`, `host.kind`) only with `described: true`.
  """
  def use_catalog(states, opts \\ []) do
    Application.put_env(:phoenix_kit_projects, :check_catalog, __MODULE__)

    Application.put_env(
      :phoenix_kit_projects,
      :fake_check_default,
      Keyword.get(opts, :default, :undeclared)
    )

    Application.put_env(
      :phoenix_kit_projects,
      :fake_check_described,
      Keyword.get(opts, :described, false)
    )

    set_states(states)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_projects, :check_catalog)
      Application.delete_env(:phoenix_kit_projects, :fake_check_states)
      Application.delete_env(:phoenix_kit_projects, :fake_check_default)
      Application.delete_env(:phoenix_kit_projects, :fake_check_described)
    end)
  end

  @doc "Changes the states in the middle of a test."
  def set_states(states),
    do: Application.put_env(:phoenix_kit_projects, :fake_check_states, states)

  @impl true
  def state(key) do
    states = Application.get_env(:phoenix_kit_projects, :fake_check_states, %{})
    default = Application.get_env(:phoenix_kit_projects, :fake_check_default, :undeclared)
    Map.get(states, key, default)
  end

  @impl true
  def describe(key) do
    if Application.get_env(:phoenix_kit_projects, :fake_check_described, false),
      do: described(key),
      else: :error
  end

  defp described("host.paid") do
    {:ok,
     %{
       title: "Paid at least %{percent} %",
       params: [%{key: "percent", type: :integer, min: 1, max: 100, default: 100}]
     }}
  end

  defp described("host.kind") do
    {:ok,
     %{
       title: "Kind %{kind} with %{note}",
       params: [
         %{key: "kind", type: :select, options: [{"a", "A"}, {"b", "B"}]},
         %{key: "note", type: :string}
       ]
     }}
  end

  defp described(_key), do: :error
end
