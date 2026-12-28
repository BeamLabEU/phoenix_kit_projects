defmodule PhoenixKitProjects.Web.InsertBlock do
  @moduledoc """
  Inserting a block into a project or a template from the project page: who
  may, which templates the window offers, and the window.

  A block is a copy of a root template that becomes a sub-project of the
  page's project (`Projects.insert_template_copy/3`). The rights are the
  page's own to ask — `Projects` writes with none, as for `create_subproject/3`:

    * into a **template**: the projects module (`Authz.can_use_templates?/1`),
      as adding a sub-project to a template in the form;
    * into a **project**: `:create_tasks` in it *and* the module — choosing is
      reading and copying the template library, as creating a project from a
      template.

  The page asks `button?/2` (`allowed?/2` and a project that takes tasks) for
  the button, and `allowed?/2` again, with the project read afresh, in each of
  its two events.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]
  import PhoenixKitWeb.Components.Core.Modal, only: [modal: 1]

  alias PhoenixKitProjects.{Authz, Errors, Handoffs, L10n, Projects}
  alias PhoenixKitProjects.Schemas.Project

  @typedoc "One template of the window."
  @type item :: %{uuid: binary(), name: String.t()}

  @doc "May `scope` insert a block into `target`?"
  @spec allowed?(term(), Project.t() | nil) :: boolean()
  def allowed?(scope, %Project{is_template: true}), do: Authz.can_use_templates?(scope)

  def allowed?(scope, %Project{} = project),
    do: Authz.can?(scope, project, :create_tasks) and Authz.can_use_templates?(scope)

  def allowed?(_scope, _target), do: false

  @doc """
  Whether the page draws the button: `allowed?/2`, and a target that takes
  tasks — an archived one refuses (`insert_template_copy/3`'s
  `:parent_archived`), so the button is not offered there.
  """
  @spec button?(term(), Project.t() | nil) :: boolean()
  def button?(scope, %Project{archived_at: nil} = target), do: allowed?(scope, target)
  def button?(_scope, _target), do: false

  @doc """
  The templates the window offers for `target`, by the name the window shows
  (the viewer's language): the root templates
  that are not archived, without the target and what it is part of (a
  template cannot be put into itself). Whether a block fits by depth is
  `insert_template_copy/3`'s to say.
  """
  @spec candidates(Project.t()) :: [item()]
  def candidates(%Project{} = target) do
    out = if target.is_template, do: [target.uuid | ancestors(target)], else: []

    lang = L10n.current_content_lang()

    Projects.list_templates(sort_by: :name)
    |> Enum.filter(&(is_nil(&1.archived_at) and &1.uuid not in out))
    |> Enum.map(fn template ->
      %{uuid: template.uuid, name: Project.localized_name(template, lang) || template.name}
    end)
    |> Enum.sort_by(&sort_key(&1.name))
  end

  # By the letter without its mark ("Õun" among the O's), then without case:
  # the NFD form of a letter is the letter and its combining marks.
  defp sort_key(name) do
    name
    |> :unicode.characters_to_nfd_binary()
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
  end

  defp ancestors(%Project{uuid: uuid}), do: uuid |> Projects.parent_chain() |> Enum.map(& &1.uuid)

  @doc """
  What the window opens with. `waits`: how the copy's steps begin — every one
  is copied as waiting. Where the turn passes by itself the block's start lets
  the first ones go (`Handoffs.release_first/1`), elsewhere a person does; a
  template runs nothing (`nil`).
  """
  @spec state(Project.t()) :: %{
          items: [item()],
          error: nil,
          waits: :start | :person | nil
        }
  def state(%Project{} = target),
    do: %{items: candidates(target), error: nil, waits: waits(target)}

  defp waits(%Project{is_template: true}), do: nil
  defp waits(target), do: if(Handoffs.passes?(target), do: :start, else: :person)

  @doc "What a refusal of `insert_template_copy/3` says."
  @spec error_text(term()) :: String.t()
  def error_text(%Ecto.Changeset{}), do: gettext("Could not insert the block.")
  def error_text(reason) when is_atom(reason), do: Errors.message(reason)
  def error_text(_other), do: gettext("Could not insert the block.")

  # ── The button ──────────────────────────────────────────────────────

  attr(:id, :string, required: true)
  attr(:class, :string, default: "btn btn-outline btn-sm gap-1 max-sm:min-h-11")

  @doc "The button that opens the window; the page draws it only where `button?/2` holds."
  def insert_button(assigns) do
    ~H"""
    <button type="button" id={@id} phx-click="insert_block_open" class={@class}>
      <.icon name="hero-square-3-stack-3d" class="w-4 h-4" /> {gettext("Insert a block")}
    </button>
    """
  end

  # ── The window ──────────────────────────────────────────────────────

  attr(:id, :string, default: "insert-block", doc: "prefixes every DOM id of the window")
  attr(:state, :map, required: true, doc: "`state/1`, with `error: String.t()` once refused")

  @doc """
  The window: a search over the templates already loaded (the browser filters
  them, `ListFilter`; the server hears nothing while typing), each with its
  Insert button.
  """
  def window(assigns) do
    ~H"""
    <.modal
      show
      on_close="insert_block_close"
      id={"#{@id}-modal"}
      max_width="lg"
      placement={:end}
    >
      <:title>
        <.icon name="hero-square-3-stack-3d" class="w-5 h-5 text-primary" /> {gettext("Insert a block")}
      </:title>
      <p class="text-sm text-base-content/70">
        {gettext("A copy of the template becomes a sub-project here. The template itself stays as it is.")}
      </p>
      <p id={"#{@id}-note"} class="mt-1 text-sm text-base-content/70">
        <%= case @state.waits do %>
          <% :start -> %>
            {gettext("The first steps of the copy wait until the block is started.")}
          <% :person -> %>
            {gettext("The steps of the copy wait until somebody lets them go.")}
          <% nil -> %>
        <% end %>
        {gettext("Files, deadlines and own dates are not copied.")}
      </p>

      <div
        :if={@state.error}
        id={"#{@id}-error"}
        role="alert"
        class="alert alert-error alert-soft mt-3 py-2 text-sm"
      >
        <.icon name="hero-exclamation-circle" class="w-5 h-5 shrink-0" />
        <span>{@state.error}</span>
      </div>

      <p :if={@state.items == []} id={"#{@id}-none"} class="mt-4 text-sm text-base-content/60">
        {gettext("There are no templates to insert.")}
      </p>

      <div :if={@state.items != []} class="mt-3">
        <label class="input input-sm w-full min-h-11">
          <.icon name="hero-magnifying-glass" class="w-4 h-4 opacity-50" />
          <input
            id={"#{@id}-search"}
            type="search"
            phx-hook="ListFilter"
            data-filter-list={"##{@id}-list"}
            placeholder={gettext("Search templates...")}
            aria-label={gettext("Search templates...")}
            autocomplete="off"
            class="grow"
          />
        </label>

        <ul id={"#{@id}-list"} class="mt-2 flex flex-col divide-y divide-base-200">
          <li
            :for={item <- @state.items}
            id={"#{@id}-row-#{item.uuid}"}
            data-filter-text={item.name}
            class="flex flex-wrap items-center gap-x-3 gap-y-1 py-2 min-h-11"
          >
            <span class="min-w-0 flex-1 basis-40 text-sm font-medium [overflow-wrap:anywhere]">
              {item.name}
            </span>
            <button
              type="button"
              id={"#{@id}-pick-#{item.uuid}"}
              phx-click="insert_block"
              phx-value-template={item.uuid}
              phx-disable-with={gettext("Inserting…")}
              class="btn btn-primary btn-sm min-h-11 sm:min-h-8"
            >
              {gettext("Insert")}
            </button>
          </li>
          <li
            data-filter-empty
            id={"#{@id}-empty"}
            class="hidden py-3 text-sm text-base-content/60"
          >
            {gettext("No templates match.")}
          </li>
        </ul>
      </div>
      <%!-- On a phone the window covers the screen: there is no backdrop to
           tap and no Esc, so it needs a button to leave without inserting. --%>
      <:actions>
        <button
          type="button"
          id={"#{@id}-close"}
          phx-click="insert_block_close"
          class="btn btn-ghost max-sm:min-h-11"
        >
          {gettext("Close")}
        </button>
      </:actions>
    </.modal>
    """
  end
end
