defmodule PhoenixKitProjects.Test.Hooks do
  @moduledoc """
  `on_mount` hooks used by the LiveView test endpoint.

  Production runs LiveViews inside `live_session :phoenix_kit_admin`,
  which is configured by core `phoenix_kit` to populate
  `socket.assigns[:phoenix_kit_current_scope]` and
  `socket.assigns[:phoenix_kit_current_user]` from the host app's
  authentication. Our test endpoint doesn't load core's hooks, so
  this module replicates the same effect by pulling scope data from
  the test session.

  Tests set scope via `LiveCase.put_test_scope/2` (which calls
  `Plug.Test.init_test_session/2`); the `:assign_scope` hook below
  reads it back and mirrors it onto socket assigns.
  """

  import Phoenix.Component, only: [assign: 3]

  alias PhoenixKit.Modules.Languages

  @doc """
  `on_mount` callback. Reads `"phoenix_kit_test_scope"` from session
  and assigns `:phoenix_kit_current_scope` /
  `:phoenix_kit_current_user` onto the socket. No-op when session has
  no scope (LiveView mounts with the same nil-scope state production
  sees for logged-out users).
  """
  def on_mount(:assign_scope, _params, session, socket) do
    # The page language, as production's locale hook sets it from a `/fr/…`
    # URL — `LiveCase.with_request_locale/2` puts it in the session.
    with %{"pk_test_request_locale" => dialect} when is_binary(dialect) <- session do
      Languages.put_request_locale(dialect)
    end

    socket = put_page(socket, session["pk_test_page"])

    case Map.get(session, "phoenix_kit_test_scope") do
      nil ->
        {:cont, socket}

      %{user: user} = scope ->
        socket =
          socket
          |> assign(:phoenix_kit_current_scope, scope)
          |> assign(:phoenix_kit_current_user, user)

        {:cont, socket}
    end
  end

  # What core's own hooks settle on a page beside the scope: its language, and
  # the layout of an admin page.
  defp put_page(socket, %{} = page) do
    socket =
      if locale = page["locale"],
        do: assign(socket, :current_locale_base, locale),
        else: socket

    if page["admin_layout"],
      do: put_in(socket.private[:live_layout], {PhoenixKitWeb.Layouts, :admin}),
      else: socket
  end

  defp put_page(socket, _none), do: socket
end
