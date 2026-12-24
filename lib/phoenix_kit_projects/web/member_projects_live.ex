defmodule PhoenixKitProjects.Web.MemberProjectsLive do
  @moduledoc """
  The member-facing projects surface — **My Projects** on the user
  dashboard (`/dashboard/projects`), the non-admin doorway into the hub.

  Registered via `user_dashboard_tabs/0` with a `live_view`, so core's
  authenticated route table generates the route (no admin permission
  involved — the page runs in the `:phoenix_kit_authenticated`
  live_session like My Orders / My Tickets).

  ## What this page gates, and what it does not

  This page decides which project opens: it lists the viewer's own
  (`Members.listed_projects/1`: memberships, what their teams, departments
  or site roles grant, and the trees they have a task in), and `?open=`
  resolves against that list or a block inside one of its entries — a
  foreign uuid simply doesn't open.

  It is not the boundary for what happens inside. The embedded project page
  can open any page on the embeddable list, with a session its client can
  edit (only the identity and routing keys are the host's). So every
  embeddable page asks its own rights, at mount and at each event, of the
  viewer's scope (`Authz`): what a page lists or writes must be refused
  there, not here.

  ## Opening a project

  `?open=<uuid>` (patch, deep-linkable) swaps the list for the full
  project page: `PopupHostLive` with `ProjectShowLive` as the root view,
  so everything the project page opens (task forms, gantt, calendar)
  stacks in modals via the emit contract — no admin routes touched.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitWeb.LayoutHelpers, only: [dashboard_assigns: 1]
  import PhoenixKitProjects.Web.Components.PageHeader, only: [page_header: 1]

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitProjects.{Authz, L10n, Members, Projects}
  alias PhoenixKitProjects.Schemas.Project
  alias PhoenixKitProjects.Web.{Crumbs, PopupHostLive}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:phoenix_kit_current_user]
    PhoenixKitProjects.L10n.put_viewer_zone(user)

    {:ok,
     assign(socket,
       page_title: gettext("My Projects"),
       current_user: user,
       memberships: (user && Members.listed_projects(user.uuid)) || []
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    # Re-query on EVERY navigation (final panel find): the mount-time list
    # goes stale, and a member revoked mid-session must not keep opening
    # the project from the cached assign. This is the authorization
    # boundary — it reads the DB, not memory.
    user = socket.assigns.current_user
    memberships = (user && Members.listed_projects(user.uuid)) || []
    socket = assign(socket, :memberships, memberships)

    open =
      case params["open"] do
        uuid when is_binary(uuid) and uuid != "" -> open_entry(socket, memberships, uuid)
        _ -> nil
      end

    {:noreply,
     assign(socket,
       url_path: URI.parse(uri).path,
       open: open,
       above: above(socket, memberships, open),
       open_task: params["task"],
       page_title:
         case open do
           {p, _} -> Project.localized_name(p, L10n.current_content_lang()) || p.name
           _ -> gettext("My Projects")
         end
     )}
  end

  # The gate: a listed project, or a sub-project of one that the viewer may
  # view (a block inside it).
  defp open_entry(socket, listed, uuid) do
    Enum.find(listed, fn {p, _role} -> p.uuid == uuid end) || nested_entry(socket, listed, uuid)
  end

  defp nested_entry(socket, listed, uuid) do
    with {:ok, _} <- Ecto.UUID.cast(uuid),
         %Project{is_template: false, archived_at: nil} = project <- Projects.get_project(uuid),
         above = MapSet.new(Projects.parent_chain(uuid), & &1.uuid),
         {_, role} <- Enum.find(listed, fn {p, _} -> MapSet.member?(above, p.uuid) end),
         true <- Authz.can?(socket.assigns[:phoenix_kit_current_scope], project, :view) do
      {project, role}
    else
      _ -> nil
    end
  end

  # The projects the open block is part of that the viewer may view, the top
  # one first, each `{name, uuid to link to or nil}`: only the top of the tree
  # is a link, and only when the viewer may open it.
  defp above(_socket, _listed, nil), do: []

  defp above(socket, listed, {project, _role}) do
    lang = L10n.current_content_lang()

    top =
      case Projects.parent_chain(project.uuid) do
        [%{uuid: uuid} | _] -> open_entry(socket, listed, uuid) && uuid
        [] -> nil
      end

    project
    |> Crumbs.viewable_chain(socket.assigns[:phoenix_kit_current_scope])
    |> Enum.map(&{Project.localized_name(&1, lang) || &1.name, if(&1.uuid == top, do: top)})
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PhoenixKitWeb.Layouts.dashboard {dashboard_assigns(assigns)}>
      <div class="container mx-auto flex flex-col gap-4">
        <%= if @open do %>
          <% {project, _role} = @open %>
          <div class="flex flex-wrap items-center gap-x-1 min-w-0">
            <.button variant="ghost" size="sm" class="gap-1" patch={Routes.path("/dashboard/projects")}>
              <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("My Projects")}
            </.button>
            <nav :if={@above != []} id="member-project-above" class="text-sm text-base-content/70 min-w-0">
              <span :for={{name, uuid} <- @above} class="[overflow-wrap:anywhere]">
                <span aria-hidden="true" class="px-1">/</span>
                <.link :if={uuid} patch={Routes.path("/dashboard/projects") <> "?open=#{uuid}"} class="link">
                  {name}
                </.link>
                <span :if={!uuid}>{name}</span>
              </span>
            </nav>
          </div>
          {live_render(@socket, PopupHostLive,
            id: "member-project-host-#{project.uuid}",
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "pubsub_topic" => "pk_projects:member:#{@current_user.uuid}:#{project.uuid}",
              "current_user_uuid" => @current_user.uuid,
              "locale" => L10n.current_content_lang(),
              "root_view" => %{
                "lv" => "PhoenixKitProjects.Web.ProjectShowLive",
                "session" => %{"id" => project.uuid, "task" => @open_task}
              }
            })
          )}
        <% else %>
          <.page_header
            title={gettext("My Projects")}
            description={gettext("Projects you are a member of or have a task in.")}
          />

          <.empty_state
            :if={@memberships == []}
            variant="featured"
            icon="hero-briefcase"
            title={gettext("You have no projects yet.")}
          />

          <div class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
            <.link
              :for={{project, role} <- @memberships}
              patch={Routes.path("/dashboard/projects") <> "?open=#{project.uuid}"}
              class="card border border-base-200 bg-base-100 transition-shadow hover:shadow-md"
            >
              <div class="card-body gap-2 py-4">
                <div class="flex items-start justify-between gap-2">
                  <h2 class="card-title text-base">{Project.localized_name(project, L10n.current_content_lang()) || project.name}</h2>
                  <span class="badge badge-ghost badge-sm shrink-0">{role_label(role)}</span>
                </div>
                <% description = PhoenixKitProjects.Web.Components.RichText.one_line(Project.localized_description(project, L10n.current_content_lang())) %>
                <p :if={description} class="truncate text-sm opacity-60">
                  {description}
                </p>
              </div>
            </.link>
          </div>
        <% end %>
      </div>
    </PhoenixKitWeb.Layouts.dashboard>
    """
  end

  defp role_label("owner"), do: gettext("owner")
  defp role_label("manager"), do: gettext("manager")
  defp role_label("member"), do: gettext("member")
  defp role_label("viewer"), do: gettext("viewer")
  defp role_label("assignee"), do: gettext("assignee")
  defp role_label(other), do: other
end
