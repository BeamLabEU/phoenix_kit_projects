defmodule PhoenixKitProjects.CheckCatalog do
  @moduledoc """
  The checks an application declares for the conditions the system answers
  (`check_key`): what they are, whether the site switched them on, and how a
  condition for one is described.

  A module — the host, a PhoenixKit module, or one listed in
  `config :phoenix_kit_projects, extension_providers: [MyApp.ProjectChecks]`
  — declares them with `phoenix_kit_project_checks/0`, a list of maps:

      %{
        key: "host.paid_at_least",             # unique; on a duplicate the first wins
        name: "Paid at least N %",
        description: "…",                      # optional
        title: "Paid at least %{percent} %",   # the condition's text; `%{k}` is a param
        params: [%{key: "percent", type: :integer, min: 1, max: 100, default: 100, label: "Percent"}],
        answer: {MyApp.ProjectChecks, :answer},        # answer/1, pure, in batches
        hint_text: {MyApp.ProjectChecks, :hint_text},  # optional: a code to a text
        translate: {MyApp.ProjectChecks, :translate}   # optional: a text in the viewer's language
      }

  A map that is not right is dropped with a warning. The declared texts are
  **raw** (the catalog is built once for everyone); `translate/1` is applied
  where a text is shown (`list/0`, `describe/1`; `get/1` stays raw) and must
  keep the title's `%{param}` holes, else the check is shown as declared.

  The catalog is memoized in `:persistent_term`; `Extensions.Registry.refresh/0`
  rebuilds it. While a provider raises it is **degraded**: remembered for 5 s
  only, and a key it lacks is `:unavailable`, not `:undeclared`. A check is off until the
  site switches it on (`set_enabled/2`). `state/1` says where one stands.

  ## Host contract

  A condition has a `mode` (`manual` | `system` | `system_or_manual`) and, for
  the last two, a `check_key` the application declares. Settings → Checks, where
  the site switches each check on, appears once at least one is declared. When
  the host is asked is in `PhoenixKitProjects.SystemChecks`. What a host has to
  do:

    1. **Declare** `phoenix_kit_project_checks/0` (the shape above; the only
       param type is `:integer`). A check is off until the site switches it on.

    2. **Answer**: `answer/1` is **pure**: it gets a batch and reads nothing of
       the calling process. It runs in a task of
       `PhoenixKitProjects.AskSupervisor`, 3 s per batch. An API `transition`
       with an `Idempotency-Key` holds a pool connection for the whole
       question, so do not depend on a second one.

           # [%{ref: 1, key: "host.paid_at_least", params: %{"percent" => 50},
           #    root_project_uuid: uuid, project_uuid: uuid}, …]
           %{1 => {:ok, true}}   # {:ok, false, "awaiting"} | {:error, term}

       The hint code (`[a-z0-9_]`, ≤ 64) is all the module stores and the API
       shows; `hint_text/1` words it, in the viewer's process.

    3. **Supervisors**: `PhoenixKitProjects.children/0` returns
       `AskSupervisor` and `SignalSupervisor`. A host that does not collect
       module children starts them itself; without them nothing is asked.
       While the host is not heard (also when it is down or slow) a standing
       tick stays and a never-ticked `system` condition stays open: nobody can
       tick it by hand while its check is switched on.

    4. **Signal** what a check reads changing:
       `PhoenixKitProjects.SystemChecks.data_changed(project_uuid | [uuid])`,
       **after the commit**.
  """

  require Logger
  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKit.Settings
  alias PhoenixKitProjects.Extensions.Registry
  alias PhoenixKitProjects.Schemas.AssignmentCheck

  @pt_key {__MODULE__, :catalog}
  # `{catalog, built_at}` of a degraded one. The catalog is asked for every
  # condition drawn: without the pause each of them would call every provider
  # and log its failure again.
  @degraded_key {__MODULE__, :degraded}
  @degraded_pause :timer.seconds(5)
  @provider_callback :phoenix_kit_project_checks
  @setting_prefix "projects_check_enabled:"
  @types [:integer]

  @typedoc "Where a check stands."
  @type state :: :enabled | :disabled | :undeclared | :unavailable

  @typedoc "A declared check, normalized."
  @type check :: %{
          key: String.t(),
          name: String.t(),
          description: String.t() | nil,
          title: String.t(),
          params: [map()],
          answer: {module(), atom()},
          hint_text: {module(), atom()} | nil,
          translate: {module(), atom()} | nil,
          source: module()
        }

  @type catalog :: %{
          checks: %{String.t() => check()},
          degraded?: boolean(),
          failed: [module()]
        }

  # ── The catalog ─────────────────────────────────────────────────────

  @doc "The catalog: memoized when healthy, built anew every 5 s while a provider fails."
  @spec catalog() :: catalog()
  def catalog, do: kept() || refresh()

  @doc "Rebuild the catalog from every provider now; a degraded one is kept for a moment only."
  @spec refresh() :: catalog()
  def refresh do
    catalog = build()

    if catalog.degraded? do
      :persistent_term.erase(@pt_key)
      :persistent_term.put(@degraded_key, {catalog, System.monotonic_time(:millisecond)})
    else
      :persistent_term.put(@pt_key, catalog)
      :persistent_term.erase(@degraded_key)
    end

    catalog
  end

  defp kept, do: :persistent_term.get(@pt_key, nil) || kept_degraded()

  defp kept_degraded do
    with {catalog, built_at} <- :persistent_term.get(@degraded_key, nil) do
      if System.monotonic_time(:millisecond) - built_at < @degraded_pause, do: catalog
    end
  end

  @doc """
  Whether any provider declares a check, or one failed to say. Keeps nothing
  it built: it is also asked while the application is still coming up, and
  a list read then must not stay.
  """
  @spec declared?() :: boolean()
  def declared? do
    catalog = kept() || build()
    catalog.checks != %{} or catalog.degraded?
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  defp build do
    {lists, failed_results} =
      Registry.candidate_modules()
      |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, @provider_callback, 0)))
      |> Enum.map(&declared/1)
      |> Enum.split_with(&match?({:ok, _, _}, &1))

    checks =
      lists
      |> Enum.flat_map(fn {:ok, module, list} -> Enum.flat_map(list, &normalize(&1, module)) end)
      |> Enum.reduce(%{}, fn check, acc ->
        if Map.has_key?(acc, check.key) do
          Logger.warning(
            "[Projects.CheckCatalog] Duplicate check key #{inspect(check.key)} from " <>
              "#{inspect(check.source)} — keeping the first one."
          )

          acc
        else
          Map.put(acc, check.key, check)
        end
      end)

    failed = for {:error, module} <- failed_results, do: module
    %{checks: checks, degraded?: failed != [], failed: failed}
  end

  @doc """
  The declared checks, by name: the texts translated for the calling process
  (the moduledoc), sorted by the translated name.
  """
  @spec list() :: [check()]
  def list do
    localized = catalog().checks |> Map.values() |> Enum.map(&localize/1)

    warn_untranslated(for {check, true} <- localized, do: check.key)
    localized |> Enum.map(&elem(&1, 0)) |> Enum.sort_by(&{&1.name, &1.key})
  end

  @doc "One declared check, its texts raw (not translated)."
  @spec get(String.t()) :: check() | nil
  def get(key) when is_binary(key), do: Map.get(catalog().checks, key)

  @doc "The applications whose list of checks could not be had (they raised) in the last build."
  @spec failed_sources() :: [module()]
  def failed_sources, do: catalog().failed

  @doc "Whether the list of checks could not be had (a provider raised)."
  @spec degraded?() :: boolean()
  def degraded?, do: catalog().degraded?

  defp declared(module) do
    {:ok, module, List.wrap(apply(module, @provider_callback, []))}
  rescue
    e ->
      Logger.warning(
        "[Projects.CheckCatalog] #{inspect(module)}.#{@provider_callback}/0 raised: " <>
          Exception.message(e)
      )

      {:error, module}
  catch
    kind, reason ->
      Logger.warning(
        "[Projects.CheckCatalog] #{inspect(module)}.#{@provider_callback}/0 #{kind}: " <>
          inspect(reason)
      )

      {:error, module}
  end

  # ── Normalizing a check's map ───────────────────────────────────────

  defp normalize(map, source) when is_map(map) do
    with {:ok, key} <- fetch_key(map),
         {:ok, title} <- fetch_text(map, :title),
         {:ok, params} <- fetch_params(map),
         {:ok, answer} <- fetch_callback(map, :answer, true),
         {:ok, hint_text} <- fetch_callback(map, :hint_text, false),
         {:ok, translate} <- fetch_callback(map, :translate, false) do
      [
        %{
          key: key,
          name: text_or(map[:name], key),
          description: if(is_binary(map[:description]), do: map[:description]),
          title: title,
          params: params,
          answer: answer,
          hint_text: hint_text,
          translate: translate,
          source: source
        }
      ]
    else
      {:error, reason} ->
        Logger.warning(
          "[Projects.CheckCatalog] Dropping invalid check #{inspect(map[:key])} from " <>
            "#{inspect(source)}: #{inspect(reason)}"
        )

        []
    end
  end

  defp normalize(other, source) do
    Logger.warning(
      "[Projects.CheckCatalog] Dropping a check from #{inspect(source)}: not a map (#{inspect(other)})"
    )

    []
  end

  defp fetch_key(%{key: key}) when is_binary(key) do
    key = String.trim(key)

    if key != "" and String.length(key) <= AssignmentCheck.key_max(),
      do: {:ok, key},
      else: {:error, :bad_key}
  end

  defp fetch_key(_map), do: {:error, :bad_key}

  defp fetch_text(map, field) do
    case Map.get(map, field) do
      text when is_binary(text) and text != "" -> {:ok, text}
      _ -> {:error, {:bad, field}}
    end
  end

  defp text_or(text, _default) when is_binary(text) and text != "", do: text
  defp text_or(_text, default), do: default

  defp fetch_params(map) do
    map
    |> Map.get(:params, [])
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn param, {:ok, acc} ->
      case param(param) do
        {:ok, p} -> {:cont, {:ok, [p | acc]}}
        :error -> {:halt, {:error, {:bad_param, param}}}
      end
    end)
    |> case do
      {:ok, list} -> unique_params(Enum.reverse(list))
      error -> error
    end
  end

  defp unique_params(list) do
    if length(Enum.uniq_by(list, & &1.key)) == length(list),
      do: {:ok, list},
      else: {:error, :duplicate_param}
  end

  defp param(%{key: key, type: type} = p) when type in @types do
    key = if is_atom(key), do: Atom.to_string(key), else: key

    if is_binary(key) and key != "" do
      %{key: key, type: type, label: text_or(p[:label], key)}
      |> put_if(:min, p[:min], &is_integer/1)
      |> put_if(:max, p[:max], &is_integer/1)
      |> put_default(p[:default])
      |> then(&{:ok, &1})
    else
      :error
    end
  end

  defp param(_other), do: :error

  defp put_if(map, key, value, fun), do: if(fun.(value), do: Map.put(map, key, value), else: map)

  defp put_default(map, nil), do: map
  defp put_default(map, value), do: Map.put(map, :default, value)

  defp fetch_callback(map, field, required?) do
    case Map.get(map, field) do
      nil when not required? ->
        {:ok, nil}

      {m, f} when is_atom(m) and is_atom(f) ->
        if Code.ensure_loaded?(m) and function_exported?(m, f, 1),
          do: {:ok, {m, f}},
          else: {:error, {:not_exported, field}}

      _ ->
        {:error, {:bad, field}}
    end
  end

  # ── Where a check stands, how it is described ───────────────────────

  @doc "Where the check `key` stands."
  @spec state(String.t()) :: state()
  def state(key) when is_binary(key) do
    %{checks: checks, degraded?: degraded?} = catalog()

    cond do
      Map.has_key?(checks, key) -> if(enabled?(key), do: :enabled, else: :disabled)
      degraded? -> :unavailable
      true -> :undeclared
    end
  end

  @doc "How the check `key` is described, when it is declared."
  @spec describe(String.t()) :: {:ok, %{title: String.t(), params: [map()]}} | :error
  def describe(key) when is_binary(key) do
    case get(key) do
      nil -> :error
      check -> described(check)
    end
  end

  defp described(check) do
    {%{title: title, params: params}, failed?} = localize(check)
    if failed?, do: warn_untranslated([check.key])
    {:ok, %{title: title, params: params}}
  end

  @doc false
  # The title of the check `key` in the reader's language, its `%{param}`
  # holes unfilled; `:error` when the check is not declared or its
  # translation failed (the caller then keeps what was stored).
  def title_template(key) when is_binary(key) do
    with check when not is_nil(check) <- get(key),
         {%{title: title}, false} <- localize(check) do
      {:ok, title}
    else
      _ -> :error
    end
  end

  # ── Translating a check's texts ─────────────────────────────────────

  # `{check, failed?}`: the check's texts through its `translate` in the
  # calling process. The first text that cannot be translated gives the whole
  # check back raw — half a check in two languages is worse than one in the
  # declared one — and `failed?` is true.
  defp localize(%{translate: nil} = check), do: {check, false}

  defp localize(%{translate: {m, f}} = check) do
    {%{
       check
       | name: tr!(m, f, check.name, check.key),
         description: if(check.description, do: tr!(m, f, check.description)),
         title: tr_title!(m, f, check.title),
         params: Enum.map(check.params, &localize_param(&1, m, f))
     }, false}
  catch
    :untranslated -> {check, true}
  end

  defp localize_param(param, m, f),
    do: Map.update!(param, :label, &tr!(m, f, &1, param.key))

  # The title's holes are filled after the translation: a translation that
  # loses one, or brings one of its own, would be stored (`Checks.derive/1`)
  # broken for everyone — it is a failed translation.
  defp tr_title!(m, f, title) do
    translated = tr!(m, f, title)
    if holes(translated) == holes(title), do: translated, else: throw(:untranslated)
  end

  defp holes(text), do: ~r/%\{(\w+)\}/ |> Regex.scan(text, capture: :all_but_first) |> Enum.sort()

  # A text that was no more than the key stands for "no text declared", and an
  # empty text has nothing to translate: neither is sent to the host.
  defp tr!(m, f, text, key \\ nil)
  defp tr!(_m, _f, text, key) when text == key, do: text
  defp tr!(_m, _f, "", _key), do: ""

  defp tr!(m, f, text, _key) when is_binary(text) do
    case apply(m, f, [text]) do
      translated when is_binary(translated) and translated != "" -> translated
      _ -> throw(:untranslated)
    end
  catch
    _kind, _reason -> throw(:untranslated)
  end

  defp tr!(_m, _f, other, _key), do: other

  defp warn_untranslated([]), do: :ok

  defp warn_untranslated(keys) do
    Logger.warning(
      "[Projects.CheckCatalog] translate/1 failed for #{inspect(keys)} — showing the declared texts"
    )
  end

  # ── Switching on ────────────────────────────────────────────────────

  @doc "Whether the site switched the check on (off unless it did)."
  @spec enabled?(String.t()) :: boolean()
  def enabled?(key) when is_binary(key),
    do: Settings.get_boolean_setting(@setting_prefix <> key, false)

  @doc """
  The keys of the declared checks that are switched on: all the answers one
  cached read gives.
  """
  @spec enabled_keys() :: [String.t()]
  def enabled_keys do
    keys = Map.keys(catalog().checks)

    if keys == [] do
      []
    else
      values = Settings.get_settings_cached(Enum.map(keys, &(@setting_prefix <> &1)))
      Enum.filter(keys, &(Map.get(values, @setting_prefix <> &1) == "true"))
    end
  end

  @doc "Whether any declared check is switched on — a cheap read, for the pages."
  @spec any_enabled?() :: boolean()
  def any_enabled?, do: enabled_keys() != []

  @doc """
  Switches a check of the catalog on or off for the site. Switching **off** is
  allowed for any key (a check that is no longer declared, or whose provider is
  failing, is exactly the one to switch off); switching **on** needs a key the
  catalog holds, else `{:error, :unknown_check}`.

  Nothing here asks for a right or writes the history: the caller checks that
  the person may change the module's settings (`Authz.settings?/1`) and logs
  the change.
  """
  @spec set_enabled(String.t(), boolean()) :: {:ok, term()} | {:error, :unknown_check | term()}
  def set_enabled(key, false) when is_binary(key),
    do: Settings.update_boolean_setting_with_module(@setting_prefix <> key, false, "projects")

  def set_enabled(key, true) when is_binary(key) do
    if Map.has_key?(catalog().checks, key),
      do: Settings.update_boolean_setting_with_module(@setting_prefix <> key, true, "projects"),
      else: {:error, :unknown_check}
  end

  # ── Hints ───────────────────────────────────────────────────────────

  @doc """
  What a refused condition (`Gate`'s `:check` reason) says of the system: the
  host's text for its code, or where the check stands — waiting, switched off,
  not offered, not available. `nil` for a manual condition. In the process of
  the viewer, so in their locale.
  """
  @spec reason_text(map()) :: String.t() | nil
  def reason_text(%{mode: mode} = reason) when mode != "manual" do
    case {Map.get(reason, :check_state), Map.get(reason, :hint_code)} do
      {:enabled, code} when is_binary(code) ->
        hint_text(Map.get(reason, :check_key), code)

      {:enabled, nil} ->
        gettext("Waiting for the system's check")

      {:disabled, _} ->
        gettext("The check is switched off: tick the condition by hand")

      {:undeclared, _} ->
        gettext("The check is not offered any more")

      {:unavailable, _} ->
        gettext("The check is not available just now")

      _ ->
        nil
    end
  end

  def reason_text(_reason), do: nil

  @doc """
  The text of a hint code of the check `key`, in the locale of the process
  that asks (the viewer's). The host's `hint_text/1` runs under a rescue: a
  failure — or a code it does not know — says the check did not confirm.
  The module's own code for a host that did not answer is told by the module.
  """
  @spec hint_text(String.t() | nil, String.t()) :: String.t()
  def hint_text(key, code) when is_binary(code) do
    if code == AssignmentCheck.host_unavailable(),
      do: gettext("The check is not available just now"),
      else: host_text(key, code)
  end

  defp host_text(key, code) do
    with %{hint_text: {m, f}} <- if(is_binary(key), do: get(key)),
         text when is_binary(text) and text != "" <- apply(m, f, [code]) do
      text
    else
      _ -> gettext("The check did not confirm")
    end
  rescue
    e ->
      Logger.warning(
        "[Projects.CheckCatalog] hint_text for #{inspect(key)} raised: #{Exception.message(e)}"
      )

      gettext("The check did not confirm")
  catch
    kind, reason ->
      Logger.warning(
        "[Projects.CheckCatalog] hint_text for #{inspect(key)} #{kind}: #{inspect(reason)}"
      )

      gettext("The check did not confirm")
  end
end
