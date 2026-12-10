defmodule PhoenixKitProjects.Web.Crumbs do
  @moduledoc """
  The admin header's breadcrumb trail for this module's pages — one place
  for the rules, so every LiveView reads the same way (panel round with
  codex/grok/zai, 2026-09-05):

      Admin Panel / Projects / …                      every page of the module
      Admin Panel / Projects / Tasks / New task        subtab pages: subtab label as the crumb
      Admin Panel / Projects / Test / Files            sub-pages are crumbs, not "Test · Files"
      Admin Panel / Projects / Parent / Child          sub-projects show their parent chain
      Admin Panel / Projects / Test / Add task         "Add" attaches to the project crumb…
      Admin Panel / Projects / Tasks / New task        …"New" creates a standalone record
      Admin Panel / Projects / Parent / Child          edit of Child: no record crumb, the leaf is its name
      Admin Panel / Projects / Tasks / Measure         edit of the library task Measure

  An edit page (core's admin-header-trail guide, 2026-12-10): the trail
  stops at the record's parent, the header shows the record's name
  (`page_heading`, linked to the record's page when it has one), and the
  browser tab reads "Edit <name>" (`page_title`) — see `edit_titles/2`.

  The trail is core's contract (core's `dev_docs/guides/2026-09-25-admin-
  header-trail.md`): `page_section` (+ `page_section_path`) is the module
  tab, `page_crumbs` the linked middle, `page_title` the plain leaf
  (`page_heading` on an edit page) — never a trail of its own. The
  project's List/Board/Timeline/Calendar tabs are views of one place and
  never appear. Crumb labels reuse the subtab labels verbatim so the
  trail mirrors the sidebar.

  Known limit of the core contract, not fixed here: `page_title` is also
  the browser tab title, so a short leaf ("Files") makes a weak tab
  title. A form opened in a drawer has no trail at all, so its in-form
  heading names the record (`heading`, see `Web.Helpers.keep_host_title/1`).
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitProjects.Web.Components.RefChip, only: [ref_chip: 1]

  alias PhoenixKitProjects.{Authz, L10n, Paths, Projects}
  alias PhoenixKitProjects.Schemas.Project

  @doc "The assigns every page of the module starts from: the Projects section."
  @spec section() :: keyword()
  def section, do: [page_section: gettext("Projects"), page_section_path: Paths.projects()]

  @doc "The Tasks subtab as a crumb."
  @spec tasks() :: map()
  def tasks, do: %{label: gettext("Tasks"), path: Paths.tasks()}

  @doc "The Templates subtab as a crumb."
  @spec templates() :: map()
  def templates, do: %{label: gettext("Templates"), path: Paths.templates()}

  @doc """
  A project (or template) as crumbs: the ancestors the viewer may see,
  root first, then the project itself — every one linked. `lang` picks
  the localized name. `scope` is the viewer: an ancestor the viewer holds
  no `:view` on is left out of the trail (its name is information about a
  project this reader was refused — the module answers such a project as
  "not found", and the trail must not say otherwise; the sweep, 2026-09-05).
  A nil scope sees no ancestors.
  """
  @spec project(Project.t(), String.t() | nil, term()) :: [map()]
  def project(%Project{is_template: true} = template, lang, _scope) do
    [
      templates(),
      %{label: Project.localized_name(template, lang), path: Paths.template(template.uuid)}
    ]
  end

  def project(%Project{} = project, lang, scope) do
    (viewable_chain(project, scope) ++ [project])
    |> Enum.map(&%{label: Project.localized_name(&1, lang), path: Paths.project(&1)})
  end

  @doc """
  Section + the project's crumbs, ready to `assign/2` before `page_title`.
  `extra` are crumbs below the project — a record of the project that the
  page is about (an assignment's task as text, a linked sub-project with
  its path), so an edit page's trail is the record's trail plus the
  record.
  """
  @spec under_project(Project.t(), term(), [map()]) :: keyword()
  def under_project(%Project{} = project, scope, extra \\ []) do
    section() ++
      [
        page_crumbs: project(project, L10n.current_content_lang(), scope) ++ extra,
        page_toolbar: key_toolbar(project),
        page_project_key: project.key
      ]
  end

  # The project's key in the header of its sub-pages (Edit, Members, Files,
  # Activity…), as on the project page itself, where it sits beside the
  # name: core's `page_toolbar` value for it, drawn from the page's
  # `:page_project_key` assign. A crumb is text only, so the key follows
  # the trail. Nil for a template, which has no key to show.
  defp key_toolbar(%Project{is_template: false, key: key}) when is_binary(key) and key != "",
    do: {__MODULE__, :key_chip}

  defp key_toolbar(_project), do: nil

  @doc false
  def key_chip(assigns) do
    ~H"""
    <.ref_chip ref={assigns[:page_project_key]} size="md" />
    """
  end

  @doc "Section + one subtab crumb (`:tasks` | `:templates`)."
  @spec under(:tasks | :templates) :: keyword()
  def under(:tasks), do: section() ++ [page_crumbs: [tasks()]]
  def under(:templates), do: section() ++ [page_crumbs: [templates()]]

  @doc """
  The trail of a project's (or template's) edit form: `above_project/2`
  — the record itself is not a crumb, the header names it — plus the
  project's key in the toolbar, as on its other sub-pages.
  """
  @spec edit_project(Project.t(), term()) :: keyword()
  def edit_project(%Project{} = project, scope) do
    above_project(project, scope) ++
      [page_toolbar: key_toolbar(project), page_project_key: project.key]
  end

  @doc """
  The titles of an edit page, ready to `assign/2`: the header shows the
  record's `name` (`page_heading`), a link to the record's own page when
  `path` is given; the browser tab and the drawer's in-form `heading` read
  "Edit <name>". A blank name reads "Untitled" in both, never "Edit ".
  """
  @spec edit_titles(String.t() | nil, String.t() | nil) :: keyword()
  def edit_titles(name, path \\ nil) do
    name = if is_binary(name) and String.trim(name) != "", do: name, else: gettext("Untitled")
    title = gettext("Edit %{name}", name: name)

    [page_title: title, heading: title, page_heading: name, page_heading_path: path]
  end

  @doc "Section + the project's crumbs MINUS the project itself (for the project page, whose title is the name)."
  @spec above_project(Project.t(), term()) :: keyword()
  def above_project(%Project{is_template: true}, _scope),
    do: section() ++ [page_crumbs: [templates()]]

  def above_project(%Project{} = project, scope) do
    lang = L10n.current_content_lang()

    section() ++
      [
        page_crumbs:
          project
          |> viewable_chain(scope)
          |> Enum.map(&%{label: Project.localized_name(&1, lang), path: Paths.project(&1)})
      ]
  end

  defp viewable_chain(%Project{uuid: uuid}, scope) do
    uuid
    |> Projects.parent_chain()
    |> Enum.filter(&Authz.can?(scope, &1, :view))
  end
end
