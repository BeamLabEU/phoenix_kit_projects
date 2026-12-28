defmodule PhoenixKitProjects.Test.FakeCheckCatalog do
  @moduledoc """
  An application that declares `host.paid` (an integer percent) and puts each
  test's checks where it wants them, for the tests of the writes of
  conditions: `use_catalog/1` installs it for one test with the states of the
  checks, through the real catalog and its settings.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias PhoenixKitProjects.CheckCatalog

  @doc """
  Uses this catalog for the test, with `states` (`%{key => state}`); a key
  not there is in `opts[:default]` (`:undeclared` unless told).
  """
  def use_catalog(states, opts \\ []) do
    previous = Application.fetch_env(:phoenix_kit_projects, :extension_providers)

    Application.put_env(
      :phoenix_kit_projects,
      :fake_check_default,
      Keyword.get(opts, :default, :undeclared)
    )

    set_states(states)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_projects, :fake_check_states)
      Application.delete_env(:phoenix_kit_projects, :fake_check_default)

      case previous do
        {:ok, value} -> Application.put_env(:phoenix_kit_projects, :extension_providers, value)
        :error -> Application.delete_env(:phoenix_kit_projects, :extension_providers)
      end

      CheckCatalog.refresh()
    end)
  end

  @doc "Changes the states in the middle of a test."
  def set_states(states) do
    Application.put_env(:phoenix_kit_projects, :fake_check_states, states)
    Application.put_env(:phoenix_kit_projects, :extension_providers, [__MODULE__])
    CheckCatalog.refresh()

    for key <- keys(), state(key) in [:enabled, :disabled] do
      {:ok, _} = CheckCatalog.set_enabled(key, state(key) == :enabled)
    end

    :ok
  end

  def phoenix_kit_project_checks do
    for key <- keys(), state(key) != :undeclared do
      %{
        key: key,
        name: key,
        title: "Paid at least %{percent} %",
        params: [%{key: "percent", type: :integer, min: 1, max: 100, default: 100}],
        answer: {__MODULE__, :answer}
      }
    end
  end

  def answer(_questions), do: %{}

  defp keys do
    states = Application.get_env(:phoenix_kit_projects, :fake_check_states, %{})
    Enum.uniq(["host.paid" | Map.keys(states)])
  end

  defp state(key) do
    states = Application.get_env(:phoenix_kit_projects, :fake_check_states, %{})
    default = Application.get_env(:phoenix_kit_projects, :fake_check_default, :undeclared)
    Map.get(states, key, default)
  end
end
