defmodule PhoenixKitProjects.Test.FakeCheckProvider do
  @moduledoc """
  A stand-in for an application that declares checks
  (`phoenix_kit_project_checks/0`, `answer/1`, `hint_text/1`), for the tests
  of `PhoenixKitProjects.SystemChecks` and the catalog.

  `install/1` puts it among the providers (`extension_providers`), rebuilds
  the catalog and switches the checks on; its `answer/1` runs the function the
  test gave (`fn questions -> %{ref => answer} end`) — in the task the module
  asks from — and the test that installed it gets `{:asked, questions}` for
  every batch. `uninstall` runs on the test's exit.

  Keys: `host.paid` (an integer `percent`, 1..100, default 100) and
  `host.kind` (an integer `level`, 1..3, with no default).

  `translate/1` answers in the language of the calling process: Estonian when
  the process holds `Process.put(:fake_locale, "et")`, the declared texts
  otherwise. `set_translate(:raise | :bad | :eat_holes)` makes it fail (the last one drops
  a title's `%{param}` holes), for every process. `:fake_provider_description`
  (application env, then `CheckCatalog.refresh/0`) changes what `host.paid`
  declares as its description.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias PhoenixKitProjects.CheckCatalog

  @keys ["host.paid", "host.kind"]

  @doc "Installs the provider with `fun`; `opts`: `enable: [keys]` (default all), `degraded: true`."
  def install(fun \\ &yes/1, opts \\ []) do
    Application.put_env(:phoenix_kit_projects, :fake_provider_fun, fun)
    Application.put_env(:phoenix_kit_projects, :fake_provider_notify, self())
    Application.put_env(:phoenix_kit_projects, :fake_provider_degraded, opts[:degraded] == true)
    previous = Application.fetch_env(:phoenix_kit_projects, :extension_providers)
    Application.put_env(:phoenix_kit_projects, :extension_providers, [__MODULE__])
    CheckCatalog.refresh()

    enable = Keyword.get(opts, :enable, @keys)
    for key <- enable, do: {:ok, _} = CheckCatalog.set_enabled(key, true)

    on_exit(fn ->
      for key <- enable, do: CheckCatalog.set_enabled(key, false)
      Application.delete_env(:phoenix_kit_projects, :fake_provider_fun)
      Application.delete_env(:phoenix_kit_projects, :fake_provider_notify)
      Application.delete_env(:phoenix_kit_projects, :fake_provider_degraded)
      Application.delete_env(:phoenix_kit_projects, :fake_provider_translate)
      Application.delete_env(:phoenix_kit_projects, :fake_provider_description)

      case previous do
        {:ok, value} -> Application.put_env(:phoenix_kit_projects, :extension_providers, value)
        :error -> Application.delete_env(:phoenix_kit_projects, :extension_providers)
      end

      CheckCatalog.refresh()
    end)

    :ok
  end

  @doc "Changes what the provider answers in the middle of a test."
  def set_fun(fun), do: Application.put_env(:phoenix_kit_projects, :fake_provider_fun, fun)

  @doc "Makes the provider raise (or stop raising) when it is asked what it declares."
  def set_degraded(value) when is_boolean(value),
    do: Application.put_env(:phoenix_kit_projects, :fake_provider_degraded, value)

  @doc "Lets the pause between two builds of a degraded catalog be over."
  def end_pause do
    key = {CheckCatalog, :degraded}

    with {catalog, _built_at} <- :persistent_term.get(key, nil) do
      long_ago = System.monotonic_time(:millisecond) - :timer.hours(1)
      :persistent_term.put(key, {catalog, long_ago})
    end

    :ok
  end

  @doc "An answer: yes to every question."
  def yes(questions), do: Map.new(questions, &{&1.ref, {:ok, true}})

  @doc "An answer: no to every question, with `code`."
  def no(code \\ "awaiting"),
    do: fn questions -> Map.new(questions, &{&1.ref, {:ok, false, code}}) end

  def phoenix_kit_project_checks do
    if pid = Application.get_env(:phoenix_kit_projects, :fake_provider_notify),
      do: send(pid, :provider_asked_what_it_declares)

    if Application.get_env(:phoenix_kit_projects, :fake_provider_degraded, false),
      do: raise("the host cannot say what it checks")

    [
      %{
        key: "host.paid",
        name: "Paid at least N %",
        description:
          Application.get_env(
            :phoenix_kit_projects,
            :fake_provider_description,
            "The share paid."
          ),
        title: "Paid at least %{percent} %",
        params: [
          %{key: "percent", type: :integer, min: 1, max: 100, default: 100, label: "Percent"}
        ],
        answer: {__MODULE__, :answer},
        hint_text: {__MODULE__, :hint_text},
        translate: {__MODULE__, :translate}
      },
      %{
        key: "host.kind",
        name: "Kind",
        title: "Kind %{level}",
        params: [%{key: "level", type: :integer, min: 1, max: 3}],
        answer: {__MODULE__, :answer},
        hint_text: {__MODULE__, :hint_text},
        translate: {__MODULE__, :translate}
      },
      # A param type the module does not know — dropped, with a warning.
      %{
        key: "host.choice",
        name: "Choice",
        title: "Choice %{kind}",
        params: [%{key: "kind", type: :select, options: [{"a", "A"}]}],
        answer: {__MODULE__, :answer}
      },
      # Not right: no `answer` — dropped, with a warning.
      %{key: "host.broken", title: "Broken", params: []}
    ]
  end

  def answer(questions) do
    # Whoever installed the provider hears every batch it is asked.
    if pid = Application.get_env(:phoenix_kit_projects, :fake_provider_notify),
      do: send(pid, {:asked, questions})

    fun = Application.get_env(:phoenix_kit_projects, :fake_provider_fun, &yes/1)
    fun.(questions)
  end

  @et %{
    "Paid at least N %" => "Makstud vähemalt N %",
    "The share paid." => "Makstud osa.",
    "Paid at least %{percent} %" => "Makstud vähemalt %{percent} %",
    "Percent" => "Protsent",
    "Kind" => "Liik",
    "Kind %{level}" => "Liik %{level}"
  }

  @doc "Makes `translate/1` fail (`:raise` raises, `:bad` returns no text, `:eat_holes` drops the holes); `nil` heals it."
  def set_translate(nil),
    do: Application.delete_env(:phoenix_kit_projects, :fake_provider_translate)

  def set_translate(mode),
    do: Application.put_env(:phoenix_kit_projects, :fake_provider_translate, mode)

  def translate(text) do
    case Application.get_env(:phoenix_kit_projects, :fake_provider_translate) do
      :raise -> raise "no words for #{text}"
      :bad -> :not_a_text
      :eat_holes -> String.replace(text, ~r/%\{\w+\}/, "")
      nil -> if Process.get(:fake_locale) == "et", do: Map.get(@et, text, text), else: text
    end
  end

  def hint_text("awaiting"), do: "Awaiting payment"
  def hint_text("boom"), do: raise("no text")
  def hint_text(_code), do: nil
end
