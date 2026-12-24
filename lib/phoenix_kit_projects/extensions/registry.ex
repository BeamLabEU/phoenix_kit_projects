defmodule PhoenixKitProjects.Extensions.Registry do
  @moduledoc """
  Discovers and caches the project-extension catalog.

  The catalog is the union of every PhoenixKit module defining
  `phoenix_kit_project_extensions/0` (see
  `PhoenixKitProjects.Extensions.Extension` for the contract). **This module's
  own `PhoenixKitProjects` is one such provider** — the built-in Tasks
  extension and the hub-side bridge descriptors (for modules that don't
  self-declare, e.g. comments) ship through the same entry point, no
  special-cased path.

  Host apps contribute providers without being PhoenixKit modules:

      config :phoenix_kit_projects, extension_providers: [MyApp.ProjectExtensions]

  A provider may also say where a notice should lead, when the module's own
  page is not where its readers work:

      @spec phoenix_kit_project_notice_path(
              root_project :: PhoenixKitProjects.Schemas.Project.t(),
              assignment :: PhoenixKitProjects.Schemas.Assignment.t() | nil,
              recipient :: PhoenixKit.Users.Auth.User.t() | nil
            ) :: String.t() | nil
      def phoenix_kit_project_notice_path(root_project, assignment, recipient)

  `root_project` is the top of the tree the notice is about (also for a task
  inside its blocks); `assignment` is nil for a notice about a project;
  `recipient` is who the notice is for (nil when unknown), so the answer can
  be a page that person may open. The
  first provider to answer replaces the link of the notice, nothing else in
  it. The answer must be a path of this site (`/…`, not `//…`). No export,
  nil, a raise, an answer that takes longer than a second or anything else
  leaves the module's own link (for a recipient without the `projects`
  permission, the project on My Projects). It is asked once per recipient, with the
  recipient's Gettext locale set, in a process of its own that is not linked
  to the writer.

  The catalog structure is memoized in `:persistent_term` (the dashboards
  Registry pattern). Module **enablement** and **permission** are re-checked
  live on every read; a newly installed provider or changed descriptor needs
  `refresh/0` (this module calls it on its own enable).
  """

  require Logger

  alias PhoenixKit.Users.Auth.Scope
  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKitProjects.Extensions.Extension

  @pt_key {__MODULE__, :catalog}
  @provider_callback :phoenix_kit_project_extensions

  @doc "The full extension catalog, keyed by extension key. Memoized."
  @spec catalog() :: %{String.t() => Extension.t()}
  def catalog do
    case :persistent_term.get(@pt_key, :miss) do
      :miss -> refresh()
      catalog -> catalog
    end
  end

  @doc "All catalog extensions, stable order (built-ins first, then by name)."
  @spec list() :: [Extension.t()]
  def list do
    catalog()
    |> Map.values()
    |> Enum.sort_by(&{&1.source != PhoenixKitProjects, &1.name})
  end

  @doc "Look up one extension type by key."
  @spec get(String.t()) :: Extension.t() | nil
  def get(key) when is_binary(key), do: Map.get(catalog(), key)

  @doc """
  Catalog extensions OFFERABLE right now: the backing site module (if any)
  is enabled. This is the availability half of the gate; per-scope
  permission is checked separately via `visible_for_scope?/2` because the
  Modules panel wants to show unavailable extensions greyed-out rather than
  hidden.
  """
  @spec list_available() :: [Extension.t()]
  def list_available do
    Enum.filter(list(), &available?/1)
  end

  @doc "Whether the extension's backing site module (if any) is enabled."
  @spec available?(Extension.t()) :: boolean()
  def available?(%Extension{module_key: nil}), do: true
  def available?(%Extension{module_key: key}), do: module_enabled?(key)

  # Extension categories — what JOB the extension does for a project, which
  # is what someone scanning the list is actually looking for. Grouping by
  # provenance instead (built-in vs installed module) was the panel's
  # unanimous anti-pattern: nobody hunting for "publish documents" thinks
  # about which package supplied it.
  #
  # A descriptor may declare its own `category`; these are the fallbacks for
  # the catalog as it stands, so sibling modules opt in whenever they like
  # without a breaking contract change. Anything unrecognized lands in
  # "more" rather than disappearing.
  # Labels are catalog data (see `Web.Helpers.translate_catalog/1`).
  @category_labels [
    {"collaborate", gettext_noop("Working together")},
    {"documents", gettext_noop("Files & documents")},
    {"clients", gettext_noop("Clients & public access")},
    {"data", gettext_noop("Data & dashboards")},
    {"more", gettext_noop("More")}
  ]

  @category_fallback %{
    "discussions" => "collaborate",
    "whiteboards" => "collaborate",
    "events" => "collaborate",
    "files" => "documents",
    "publishing_docs" => "documents",
    "document_creator_docs" => "documents",
    "portal" => "clients",
    "crm_client" => "clients",
    "billing_customer" => "clients",
    "dashboards_board" => "data",
    "entities_data" => "data",
    "locations_sites" => "data"
  }

  @doc "Category keys with display labels, in scan order."
  @spec categories() :: [{String.t(), String.t()}]
  def categories, do: @category_labels

  @doc """
  The category an extension belongs to: its declared `category` when it
  names a known one, else the built-in fallback for its key, else "more".
  """
  @spec category_of(Extension.t()) :: String.t()
  def category_of(%Extension{key: key, category: declared}) do
    known = Enum.map(@category_labels, &elem(&1, 0))

    if declared in known,
      do: declared,
      else: Map.get(@category_fallback, key, "more")
  end

  @doc """
  Extensions grouped for display: `[{category_key, label, [extension]}]`,
  in scan order, with empty categories dropped.
  """
  @spec group_by_category([Extension.t()]) :: [{String.t(), String.t(), [Extension.t()]}]
  def group_by_category(extensions) do
    grouped = Enum.group_by(extensions, &category_of/1)

    for {key, label} <- @category_labels,
        members = Map.get(grouped, key, []),
        members != [],
        do: {key, label, members}
  end

  @doc """
  Whether a scope may SEE this extension's contributed surface. The
  required permission resolves `permission` → `module_key` → the hub's
  own `"projects"` — so a tab re-exporting a SIBLING module's data
  (CRM/entities/publishing) requires that module's permission, exactly
  what the descriptor comments promise, while hub-owned built-ins ride
  the projects permission the viewer already holds (final panel, Grok:
  the gate existed but nothing consulted module_key, so any projects
  viewer could read linked sibling data through a tab). Fail-closed on
  a nil scope.
  """
  @spec visible_for_scope?(Extension.t(), Scope.t() | nil) :: boolean()
  def visible_for_scope?(%Extension{}, nil), do: false

  def visible_for_scope?(%Extension{} = ext, scope) do
    available?(ext) and has_access?(scope, ext.permission || ext.module_key || "projects")
  end

  @doc "Rebuild the catalog from every discovered provider and re-cache it."
  @spec refresh() :: %{String.t() => Extension.t()}
  def refresh do
    catalog =
      provider_modules()
      |> Enum.flat_map(fn module ->
        module
        |> safe_extensions()
        |> Enum.flat_map(&normalize(&1, module))
      end)
      |> Enum.reduce(%{}, fn ext, acc ->
        if Map.has_key?(acc, ext.key) do
          Logger.warning(
            "[Projects.Extensions] Duplicate extension key #{inspect(ext.key)} from " <>
              "#{inspect(ext.source)} — keeping the first registered one."
          )

          acc
        else
          Map.put(acc, ext.key, ext)
        end
      end)

    :persistent_term.put(@pt_key, catalog)
    # The checks the providers declare are a catalog of their own, rebuilt
    # with this one.
    PhoenixKitProjects.CheckCatalog.refresh()
    catalog
  end

  # ── Discovery ──────────────────────────────────────────────────────

  defp provider_modules do
    candidate_modules()
    # ensure_loaded BEFORE function_exported? — the latter never loads, so a
    # cold VM (first refresh before anything touched a provider module) would
    # silently drop every provider, our own included, and cache an empty
    # catalog. Caught by the panel LV tests running first under one seed.
    |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, @provider_callback, 0)))
  end

  @doc false
  # Every module that may declare something to the hub — this one, the
  # registered PhoenixKit modules and the host's `extension_providers` —
  # before any filter: each catalog (extensions, checks) keeps its own.
  @spec candidate_modules() :: [module()]
  def candidate_modules do
    discovered =
      if Code.ensure_loaded?(PhoenixKit.ModuleRegistry) do
        PhoenixKit.ModuleRegistry.all_modules()
      else
        []
      end

    Enum.uniq([PhoenixKitProjects | discovered] ++ config_providers())
  rescue
    e ->
      Logger.warning("[Projects.Extensions] Provider discovery failed: #{Exception.message(e)}")
      [PhoenixKitProjects]
  end

  @doc false
  # The host's `extension_providers`, those that load.
  @spec config_providers() :: [module()]
  def config_providers do
    :phoenix_kit_projects
    |> Application.get_env(:extension_providers, [])
    |> List.wrap()
    |> Enum.filter(&(is_atom(&1) and Code.ensure_loaded?(&1)))
  end

  defp safe_extensions(module) do
    List.wrap(apply(module, @provider_callback, []))
  rescue
    e ->
      Logger.warning(
        "[Projects.Extensions] #{inspect(module)}.#{@provider_callback}/0 raised: " <>
          Exception.message(e)
      )

      []
  catch
    kind, reason ->
      Logger.warning(
        "[Projects.Extensions] #{inspect(module)}.#{@provider_callback}/0 #{kind}: " <>
          inspect(reason)
      )

      []
  end

  defp normalize(map, source) do
    case Extension.from_map(map, source) do
      {:ok, ext} ->
        [ext]

      {:error, reason} ->
        Logger.warning(
          "[Projects.Extensions] Dropping invalid extension from #{inspect(source)}: " <>
            inspect(reason)
        )

        []
    end
  end

  defp module_enabled?(module_key) do
    if Code.ensure_loaded?(PhoenixKit.ModuleRegistry) do
      case PhoenixKit.ModuleRegistry.get_by_key(module_key) do
        nil -> false
        module -> module.enabled?()
      end
    else
      false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp has_access?(scope, permission_key) do
    Scope.has_module_access?(scope, permission_key)
  rescue
    _ -> false
  end
end
