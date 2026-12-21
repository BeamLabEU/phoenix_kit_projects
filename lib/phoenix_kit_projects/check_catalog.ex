defmodule PhoenixKitProjects.CheckCatalog do
  @moduledoc """
  What the module knows about a check an application declares for the
  conditions the system answers (`check_key`): whether it is switched on
  (`state/1`) and how it is described (`describe/1`: the text the condition
  gets and the parameters it takes).

  The writes of conditions (`PhoenixKitProjects.Checks`) ask this module and
  nothing else, so what stands behind it can change without them noticing.
  It answers through the module named in
  `config :phoenix_kit_projects, :check_catalog` (a module with the two
  functions below). With none configured it answers for a catalog nobody
  has filled yet, and so closed: every check is `:undeclared`, none is
  described — so no new condition can be made for a check, and a condition
  a check was made for is ticked by a person like a `system_or_manual` one.

  The states: `:enabled` (the system is asked), `:disabled` (declared, not
  switched on), `:undeclared` (the application no longer declares it) and
  `:unavailable` (the list of checks could not be had just now).
  """

  @typedoc "Where a check stands."
  @type state :: :enabled | :disabled | :undeclared | :unavailable

  @typedoc """
  A declared check: `title` is the condition's text with `%{param}` holes,
  `params` its parameters (`type` is `:integer`, `:string` or `:select`).
  """
  @type description :: %{
          required(:title) => String.t(),
          required(:params) => [map()]
        }

  @callback state(String.t()) :: state()
  @callback describe(String.t()) :: {:ok, description()} | :error

  @doc "Where the check `key` stands."
  @spec state(String.t()) :: state()
  def state(key) when is_binary(key) do
    case impl() do
      nil -> :undeclared
      mod -> mod.state(key)
    end
  end

  @doc "How the check `key` is described, when it is declared."
  @spec describe(String.t()) :: {:ok, description()} | :error
  def describe(key) when is_binary(key) do
    case impl() do
      nil -> :error
      mod -> mod.describe(key)
    end
  end

  defp impl, do: Application.get_env(:phoenix_kit_projects, :check_catalog)
end
