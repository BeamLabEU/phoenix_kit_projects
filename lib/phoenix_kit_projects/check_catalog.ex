defmodule PhoenixKitProjects.CheckCatalog do
  @moduledoc """
  The checks an application declares for the conditions the system answers
  (`check_key`): what they are, whether the site switched them on, and how a
  condition for one is described (its text and its parameters).

  ## Declaring checks

  A module — this one's host, a PhoenixKit module, or a module named in

      config :phoenix_kit_projects, extension_providers: [MyApp.ProjectChecks]

  — declares them with `phoenix_kit_project_checks/0`, a list of maps:

      %{
        key: "host.paid_at_least",       # unique; on a duplicate the first wins
        name: "Paid at least N %",       # the label, as the declaration words it
        description: "…",
        title: "Paid at least %{percent} %",   # the condition's text; `%{k}` is a param
        params: [%{key: "percent", type: :integer, min: 1, max: 100, default: 100, label: "Percent"}],
        answer: {MyApp.ProjectChecks, :answer},        # answer/1, in batches
        hint_text: {MyApp.ProjectChecks, :hint_text},  # hint_text/1: a code to a text
        translate: {MyApp.ProjectChecks, :translate}   # translate/1: a text to the viewer's language
      }

  `params[].type` is `:integer`, `:string` (at most 100 characters) or
  `:select` (`options: [{value, label}]`). `answer`, `hint_text` and
  `translate` (the last two optional) are checked with `function_exported?/3`;
  a map that is not right is dropped with a warning. A module declaring checks needs no
  `phoenix_kit_project_extensions/0`.

  `answer/1` is **pure** — it reads nothing of the calling process (no
  locale, no session) — and takes a batch:

      answer([%{ref: 1, key: "host.paid_at_least", params: %{"percent" => 50},
                root_project_uuid: uuid, project_uuid: uuid}])
      #=> %{1 => {:ok, true} | {:ok, false, hint_code} | {:error, term}}

  `hint_code` is a string of at most 64 characters of `[a-z0-9_]`; the host
  decides what is safe to put in a code. `hint_text/1` turns a code into a
  text, in the process of whoever looks at it (so in their locale); it is
  called under a `rescue`, and a failure shows "The check did not confirm".

  ## Translating the texts

  The texts in a declaration — `name`, `description`, `title`, a param's
  `label` and a select's option labels — are **raw**: the catalog is built once
  and remembered for everyone, so a text translated while it is built would
  keep the language of whoever built it first. A check that wants them shown in
  the viewer's language declares `translate: {Module, :fun}`; `fun/1` takes one
  of the check's own texts and returns it in the locale of the calling process.
  It is called where a text is shown — `list/0` and `describe/1` return the
  texts passed through it, in the process of whoever reads them — never when
  the catalog is built. `get/1` stays raw (the system's own asking reads it).

  `title` holds `%{param}` holes that the module fills **after** the
  translation: the host must return them untouched (`"Makstud vähemalt
  %{percent} %"`). `translate/1` runs under a `rescue`; when it fails, or
  returns something that is not a text, the raw texts of that check stay, and
  one warning is logged for the call. Without `translate` the raw texts are
  what is shown.

  ## The catalog

  Memoized in `:persistent_term` under a key of its own;
  `Extensions.Registry.refresh/0` rebuilds both catalogs. **A provider that
  raises is not cached**: the catalog is then `degraded?` — it holds what the
  other providers said, is not remembered, and the next call asks again. A key
  that is not in a degraded catalog is `:unavailable`, not `:undeclared`.

  ## Where a check stands (`state/1`)

    * `:enabled` — declared and switched on: the system is asked;
    * `:disabled` — declared, not switched on (the default);
    * `:undeclared` — the application no longer declares it (healthy catalog);
    * `:unavailable` — the list of checks could not be had just now.

  A check is switched on per site (`set_enabled/2`, the setting
  `projects_check_enabled:<key>`), only by a key of the catalog.

  ## The override

  `config :phoenix_kit_projects, :check_catalog, Module` replaces `state/1`
  and `describe/1` (the two callbacks of this module's behaviour) for the
  tests of the conditions' writes; nothing sets it in a host.
  """

  require Logger
  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Settings
  alias PhoenixKit.Settings.Setting
  alias PhoenixKitProjects.Extensions.Registry
  alias PhoenixKitProjects.Schemas.AssignmentCheck

  @pt_key {__MODULE__, :catalog}
  @degraded_key {__MODULE__, :degraded}
  @degraded_ttl_ms 5_000
  @provider_callback :phoenix_kit_project_checks
  @setting_prefix "projects_check_enabled:"
  @types [:integer, :string, :select]
  @host_unavailable "host_unavailable"

  @typedoc "Where a check stands."
  @type state :: :enabled | :disabled | :undeclared | :unavailable

  @typedoc """
  A declared check: `title` is the condition's text with `%{param}` holes,
  `params` its parameters.
  """
  @type description :: %{
          required(:title) => String.t(),
          required(:params) => [map()]
        }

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

  @callback state(String.t()) :: state()
  @callback describe(String.t()) :: {:ok, description()} | :error

  # ── The catalog ─────────────────────────────────────────────────────

  @doc """
  The catalog: memoized when healthy; a degraded one is kept only for a few
  seconds (`:check_catalog_degraded_ttl_ms`, 5 s), so a page does not run every
  provider — and log its failure — once per condition, and the next call after
  that asks the providers again.
  """
  @spec catalog() :: catalog()
  def catalog do
    case :persistent_term.get(@pt_key, :miss) do
      :miss -> degraded_or_refresh()
      catalog -> catalog
    end
  end

  defp degraded_ttl,
    do:
      Application.get_env(:phoenix_kit_projects, :check_catalog_degraded_ttl_ms, @degraded_ttl_ms)

  defp degraded_or_refresh do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@degraded_key, nil) do
      {at, catalog} -> if now - at < degraded_ttl(), do: catalog, else: refresh()
      nil -> refresh()
    end
  end

  @doc "Rebuild the catalog from every provider; a degraded one is not kept."
  @spec refresh() :: catalog()
  def refresh do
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
    catalog = %{checks: checks, degraded?: failed != [], failed: failed}

    if catalog.degraded? do
      :persistent_term.erase(@pt_key)

      :persistent_term.put(@degraded_key, {System.monotonic_time(:millisecond), catalog})
    else
      :persistent_term.erase(@degraded_key)
      :persistent_term.put(@pt_key, catalog)
    end

    catalog
  end

  @doc """
  The declared checks, by name: the texts translated for the calling process
  (see "Translating the texts"), sorted by the translated name.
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

  @doc """
  The keys switched on that the catalog does not hold: a check no longer
  declared, or of a provider that is failing — what the settings page must
  still be able to switch off. One read of the settings.
  """
  @spec orphan_enabled_keys() :: [String.t()]
  def orphan_enabled_keys do
    declared = catalog().checks
    pattern = String.replace(@setting_prefix, "_", "\\_") <> "%"

    from(s in Setting,
      where: like(s.key, ^pattern) and s.value == "true",
      select: s.key
    )
    |> RepoHelper.repo().all()
    |> Enum.map(&String.replace_prefix(&1, @setting_prefix, ""))
    |> Enum.reject(&Map.has_key?(declared, &1))
    |> Enum.sort()
  end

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
      |> put_options(type, p[:options])
    else
      :error
    end
  end

  defp param(_other), do: :error

  defp put_if(map, key, value, fun), do: if(fun.(value), do: Map.put(map, key, value), else: map)

  defp put_default(map, nil), do: map
  defp put_default(map, value), do: Map.put(map, :default, value)

  defp put_options(map, :select, [_ | _] = options) do
    if Enum.all?(options, &match?({_value, _label}, &1)),
      do: {:ok, Map.put(map, :options, options)},
      else: :error
  end

  defp put_options(_map, :select, _options), do: :error
  defp put_options(map, _type, _options), do: {:ok, map}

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
    case override() do
      nil -> real_state(key)
      mod -> mod.state(key)
    end
  end

  defp real_state(key) do
    %{checks: checks, degraded?: degraded?} = catalog()

    cond do
      Map.has_key?(checks, key) -> if(enabled?(key), do: :enabled, else: :disabled)
      degraded? -> :unavailable
      true -> :undeclared
    end
  end

  @doc "How the check `key` is described, when it is declared."
  @spec describe(String.t()) :: {:ok, description()} | :error
  def describe(key) when is_binary(key) do
    case override() do
      nil ->
        case get(key) do
          nil -> :error
          check -> described(check)
        end

      mod ->
        mod.describe(key)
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
    case override() do
      nil ->
        with check when not is_nil(check) <- get(key),
             {%{title: title}, false} <- localize(check) do
          {:ok, title}
        else
          _ -> :error
        end

      mod ->
        with {:ok, %{title: title}} <- mod.describe(key), do: {:ok, title}
    end
  end

  defp override, do: Application.get_env(:phoenix_kit_projects, :check_catalog)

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

  defp localize_param(param, m, f) do
    param
    |> Map.update!(:label, &tr!(m, f, &1, param.key))
    |> then(fn
      %{options: options} = p ->
        %{p | options: Enum.map(options, fn {value, label} -> {value, tr!(m, f, label)} end)}

      p ->
        p
    end)
  end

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
      {:enabled, code} when is_binary(code) -> hint_text(Map.get(reason, :check_key), code)
      {:enabled, nil} -> gettext("Waiting for the system's check")
      {:disabled, _} -> gettext("The check is switched off")
      {:undeclared, _} -> gettext("The check is not offered any more")
      {:unavailable, _} -> gettext("The check is not available just now")
      _ -> nil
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
    if code == @host_unavailable,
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
