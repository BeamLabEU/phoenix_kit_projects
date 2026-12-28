defmodule PhoenixKitProjects.Test.FakeCheckProviderSecond do
  @moduledoc """
  A second application declaring checks, for the catalog tests: one key the
  first one declares too (the first declaration wins), one of its own, and one
  that is wrong (an `answer` the module does not export).
  """

  def phoenix_kit_project_checks do
    [
      %{
        key: "host.paid",
        title: "Another paid",
        params: [],
        answer: {__MODULE__, :answer}
      },
      %{key: "host.second", title: "Second", params: [], answer: {__MODULE__, :answer}},
      %{key: "host.nothing_exported", title: "Nope", params: [], answer: {__MODULE__, :missing}}
    ]
  end

  def answer(questions), do: Map.new(questions, &{&1.ref, {:ok, true}})
end
