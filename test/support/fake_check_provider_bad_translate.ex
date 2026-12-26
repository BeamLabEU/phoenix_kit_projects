defmodule PhoenixKitProjects.Test.FakeCheckProviderBadTranslate do
  @moduledoc """
  An application whose check names a `translate` the module does not export,
  for the catalog tests: the check is dropped, with a warning.
  """

  def phoenix_kit_project_checks do
    [
      %{
        key: "host.bad_translate",
        title: "Bad",
        params: [],
        answer: {__MODULE__, :answer},
        translate: {__MODULE__, :missing}
      }
    ]
  end

  def answer(questions), do: Map.new(questions, &{&1.ref, {:ok, true}})
end
