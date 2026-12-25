defmodule PhoenixKitProjects.Web.WriteGate do
  @moduledoc """
  Re-checks the write right of a form or a list on every write event,
  against the scope the socket holds when the event arrives.

  A form checked once at mount keeps its page open after a role loses the
  grant (core swaps the narrower scope in, but nothing re-asks), so a save
  sent after the revoke would still write. The page declares
  `on_mount(PhoenixKitProjects.Web.WriteGate)` and exports:

    * `write_events/0` — the event names that write;
    * `write_allowed?/1` — the right its mount needed for the record it
      holds, re-read from the database and the live scope.

  The hook halts those events with "You don't have permission to do that
  here." when `write_allowed?/1` answers false, and fails closed when it is
  missing or raises. Writes that do not arrive as events (a timer, an
  internal `handle_event/3` call) must ask `write_allowed?/1` themselves.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  @doc false
  def on_mount(:default, _params, _session, socket) do
    {:cont, Phoenix.LiveView.attach_hook(socket, :projects_write_gate, :handle_event, &gate/3)}
  end

  @doc false
  def gate(event, _params, %{view: view} = socket) do
    if event in view.write_events() and not allowed?(socket) do
      {:halt, refuse(socket)}
    else
      {:cont, socket}
    end
  end

  @doc """
  Halts every later event, bar leaving, on a refused page: a scripted
  client can stay on it after the host took it off the screen. A second
  refusal (a reload) seals it again; `unseal/1` lifts it.
  """
  def seal(socket) do
    socket
    |> Phoenix.LiveView.detach_hook(:projects_sealed, :handle_event)
    |> Phoenix.LiveView.attach_hook(:projects_sealed, :handle_event, fn
      event, _params, socket when event in ~w(cancel close) -> {:cont, socket}
      _event, _params, socket -> {:halt, socket}
    end)
  end

  @doc "Lifts `seal/1`: the right that was missing is back."
  def unseal(socket),
    do: Phoenix.LiveView.detach_hook(socket, :projects_sealed, :handle_event)

  @doc "Puts the refusal flash on `socket`."
  def refuse(socket) do
    Phoenix.LiveView.put_flash(
      socket,
      :error,
      gettext("You don't have permission to do that here.")
    )
  end

  @doc "Asks the form's `write_allowed?/1`, failing closed."
  def allowed?(%{view: view} = socket) do
    function_exported?(view, :write_allowed?, 1) and view.write_allowed?(socket)
  rescue
    _ -> false
  end
end
