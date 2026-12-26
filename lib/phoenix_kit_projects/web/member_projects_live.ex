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
  (`Members.accessible_projects/1`: memberships and what their teams,
  departments or site roles grant), and `?open=` resolves against that same
  list — a foreign uuid simply doesn't open.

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
  alias PhoenixKitProjects.L10n
  alias PhoenixKitProjects.Members
  alias PhoenixKitProjects.Schemas.Project
  alias PhoenixKitProjects.Web.PopupHostLive

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:phoenix_kit_current_user]
    PhoenixKitProjects.L10n.put_viewer_zone(user)

    {:ok,
     assign(socket,
       page_title: gettext("My Projects"),
       current_user: user,
       memberships: accessible(user)
     )}
  end

  # The module switched off closes this page with every other surface (the
  # API answers 503, the portal and the admin pages close): core builds the
  # route from `user_dashboard_tabs/0` at compile time and asks nothing at
  # mount, so the page asks itself — on mount and on every navigation, like
  # the membership read it sits in front of. No projects means nothing
  # lists and `?open=` resolves to nothing.
  defp accessible(%{uuid: uuid}) do
    if PhoenixKitProjects.enabled?(), do: Members.accessible_projects(uuid), else: []
  end

  defp accessible(_user), do: []

  @impl true
  def handle_params(params, uri, socket) do
    # Re-query on EVERY navigation (final panel find): the mount-time list
    # goes stale, and a member revoked mid-session must not keep opening
    # the project from the cached assign. This is the authorization
    # boundary — it reads the DB, not memory.
    user = socket.assigns.current_user
    memberships = accessible(user)
    socket = assign(socket, :memberships, memberships)

    open =
      case params["open"] do
        uuid when is_binary(uuid) and uuid != "" ->
          # The gate: resolve against the viewer's own membership list only.
          Enum.find(memberships, fn {p, _role} -> p.uuid == uuid end)

        _ ->
          nil
      end

    {:noreply,
     assign(socket,
       url_path: URI.parse(uri).path,
       open: open,
       page_title:
         case open do
           {p, _} -> Project.localized_name(p, L10n.current_content_lang()) || p.name
           _ -> gettext("My Projects")
         end
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PhoenixKitWeb.Layouts.dashboard {dashboard_assigns(assigns)}>
      <div class="container mx-auto flex flex-col gap-4">
        <%= if @open do %>
          <% {project, _role} = @open %>
          <div>
            <.button variant="ghost" size="sm" class="gap-1" patch={Routes.path("/dashboard/projects")}>
              <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("My Projects")}
            </.button>
          </div>
          {live_render(@socket, PopupHostLive,
            id: "member-project-host-#{project.uuid}",
            session: PhoenixKitProjects.Web.CSP.nested_session(%{
              "pubsub_topic" => "pk_projects:member:#{@current_user.uuid}:#{project.uuid}",
              "current_user_uuid" => @current_user.uuid,
              "locale" => L10n.current_content_lang(),
              "root_view" => %{
                "lv" => "PhoenixKitProjects.Web.ProjectShowLive",
                "session" => %{"id" => project.uuid}
              }
            })
          )}
        <% else %>
          <.page_header
            title={gettext("My Projects")}
            description={gettext("Projects you are a member of.")}
          />

          <.empty_state
            :if={@memberships == []}
            variant="featured"
            icon="hero-briefcase"
            title={gettext("You are not a member of any project yet.")}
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
  defp role_label(other), do: other
end
