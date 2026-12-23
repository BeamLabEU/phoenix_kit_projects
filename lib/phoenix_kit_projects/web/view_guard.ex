defmodule PhoenixKitProjects.Web.ViewGuard do
  @moduledoc false
  # `:view` is asked when a page is opened; this asks it again while the page
  # is open, so that someone who has lost it (taken off their task, a seat
  # removed, the flag switched off) stops reading. The page closes as one that
  # was never theirs: "Project not found.".
  #
  # Only where the `assignee_access` flag acts on the page's project — when
  # the page is opened, or once a change to the project itself says it now
  # does; elsewhere the page is left as it is. There it is asked before every
  # message and event: a change may happen where this page hears nothing of it
  # (a team's membership, a task in a block that is not open). No polling.

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  alias PhoenixKitProjects.{Authz, Paths, Projects}
  alias PhoenixKitProjects.Schemas.Project
  alias PhoenixKitProjects.Web.Helpers, as: WebHelpers

  # What a project says when its own flag may have changed.
  @flag_signals [:project_updated, :project_features_changed, :project_modules_changed]

  @doc "Watches the project in `socket.assigns.project` (never a template)."
  def attach(%{assigns: %{project: %Project{is_template: false} = project}} = socket) do
    socket
    |> assign(:pkp_view_watched, Authz.assignee_access?(project))
    |> attach_hook(:pkp_view_messages, :handle_info, fn
      {:projects, event, _payload}, socket when event != :project_deleted ->
        socket |> rewatch(event) |> check_watched()

      _message, socket ->
        {:cont, socket}
    end)
    |> attach_hook(:pkp_view_events, :handle_event, fn _event, _params, socket ->
      check_watched(socket)
    end)
  end

  def attach(socket), do: socket

  # No project: the page refused itself and dropped it.
  defp rewatch(
         %{assigns: %{pkp_view_watched: false, project: %Project{} = project}} = socket,
         event
       )
       when event in @flag_signals,
       do: assign(socket, :pkp_view_watched, Authz.assignee_access?(project.uuid))

  defp rewatch(socket, _event), do: socket

  defp check_watched(%{assigns: %{pkp_view_watched: true}} = socket), do: check(socket)
  defp check_watched(socket), do: {:cont, socket}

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
