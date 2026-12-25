defmodule PhoenixKitProjects.Web.ViewGuard do
  @moduledoc false
  # `:view` is asked when a page is opened, and by the page itself each time a
  # message makes it read its project again. This asks it before every click
  # as well, so that someone who has lost it (taken off their task, a seat
  # removed, the flag switched off) is refused even where the page heard
  # nothing of the change: a team's membership, a task in a block that is not
  # open. No polling: until the next click or message the page stays as it is.
  #
  # Only where the `assignee_access` flag acts on the page's project — when
  # the page is opened, or once a change to the project itself says it now
  # does; elsewhere the page is left as it is.
  #
  # What it refuses, the page's own `refuse` closes, as any other refusal
  # (`WebHelpers.close_refused/3`). A component's events and messages do not
  # come through here: a refused page holds no component.

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4]

  alias PhoenixKitProjects.{Authz, Projects}
  alias PhoenixKitProjects.Schemas.Project

  # What a project says when its own flag may have changed.
  @flag_signals [:project_updated, :project_features_changed, :project_modules_changed]

  @doc """
  Watches the project in `socket.assigns.project` (never a template);
  `refuse` closes the page for somebody who may not view it any more.
  """
  def attach(%{assigns: %{project: %Project{is_template: false} = project}} = socket, refuse) do
    socket
    |> assign(:pkp_view_watched, Authz.assignee_access?(project))
    |> attach_hook(:pkp_view_messages, :handle_info, fn
      # A click in the window over the page, sent on to it.
      {:projects, :intent, _payload}, socket -> check(socket, refuse)
      {:projects, event, _payload}, socket -> {:cont, rewatch(socket, event)}
      _message, socket -> {:cont, socket}
    end)
    |> attach_hook(:pkp_view_events, :handle_event, fn _event, _params, socket ->
      check(socket, refuse)
    end)
  end

  def attach(socket, _refuse), do: socket

  defp rewatch(
         %{assigns: %{pkp_view_watched: false, project: %Project{} = project}} = socket,
         event
       )
       when event in @flag_signals,
       do: assign(socket, :pkp_view_watched, Authz.assignee_access?(project.uuid))

  defp rewatch(socket, _event), do: socket

  # Refused already: the seal answers.
  defp check(%{assigns: %{refused?: true}} = socket, _refuse), do: {:cont, socket}

  # A project that is gone is left to the page, which says it was deleted.
  defp check(
         %{assigns: %{pkp_view_watched: true, project: %Project{uuid: uuid}}} = socket,
         refuse
       ) do
    if Authz.can?(socket.assigns[:phoenix_kit_current_scope], uuid, :view) or
         is_nil(Projects.get_project(uuid)),
       do: {:cont, socket},
       else: {:halt, refuse.(socket)}
  end

  defp check(socket, _refuse), do: {:cont, socket}
end
