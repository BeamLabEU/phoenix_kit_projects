defmodule PhoenixKitProjects.Web.ViewGuard do
  @moduledoc false
  # `:view` is asked when a page is opened; this asks it again while the page
  # is open, so that someone who has lost it (taken off their task, a seat
  # removed, the flag switched off) stops reading. The page closes as one that
  # was never theirs: "Project not found.".
  #
  # Only on a project the `assignee_access` flag acts on when the page is
  # opened; elsewhere the page is left as it is. There it is asked before every
  # message and event: a change may happen where this page hears nothing of it
  # (a team's membership, a task in a block that is not open). No polling.

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  alias PhoenixKitProjects.{Authz, Paths, Projects}
  alias PhoenixKitProjects.Schemas.Project
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers

  @doc "Watches the project in `socket.assigns.project`, where the flag acts on it."
  def attach(%{assigns: %{project: %Project{is_template: false} = project}} = socket) do
    if Authz.assignee_access?(project), do: watch(socket), else: socket
  end

  def attach(socket), do: socket

  defp watch(socket) do
    socket
    |> attach_hook(:pkp_view_messages, :handle_info, fn
      {:projects, event, _payload}, socket when event != :project_deleted -> check(socket)
      _message, socket -> {:cont, socket}
    end)
    |> attach_hook(:pkp_view_events, :handle_event, fn _event, _params, socket ->
      check(socket)
    end)
  end

  # A project that is gone is left to the page, which says it was deleted.
  defp check(%{assigns: %{project: %Project{uuid: uuid}}} = socket) do
    scope = socket.assigns[:phoenix_kit_current_scope]

    if Authz.can?(scope, uuid, :view) or is_nil(Projects.get_project(uuid)) do
      {:cont, socket}
    else
      {:halt,
       socket
       |> put_flash(:error, gettext("Project not found."))
       |> WebHelpers.close_or_navigate(Paths.projects())}
    end
  end

  defp check(socket), do: {:cont, socket}
end
