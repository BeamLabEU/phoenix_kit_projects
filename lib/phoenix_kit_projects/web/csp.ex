defmodule PhoenixKitProjects.Web.CSP do
  @moduledoc """
  The host's Content-Security-Policy nonce for the inline `<style>` tags this
  module renders, and for the `<style>` and `<script>` of its Leaf editor
  (`Web.Components.DescriptionEditor`), read from core's `PhoenixKitWeb.CSP`.

  Core has had `PhoenixKitWeb.CSP` since 3.10.0, inside this module's floor
  (3.11.0), so every function here is a plain call into it. The module stays
  the one door the templates use: `csp_inline_tags_test.exs` looks for these
  call forms, and a host without a nonce policy gets `nil` (HEEx renders no
  attribute) and `""`.

      <style nonce={PhoenixKitProjects.Web.CSP.nonce(:style)}>
      "<style\#{PhoenixKitProjects.Web.CSP.attr(:style)}>…</style>"

  A nested LiveView (`live_render/3`) is a process of its own: its parent
  passes the session through `nested_session/1`, and the child restores the
  nonce with core's `on_mount` (`use PhoenixKitWeb, :live_view` has it) or,
  for a view on bare `Phoenix.LiveView`, `on_mount(PhoenixKitProjects.Web.CSP)`.

  Inline event handlers (`onclick="…"`) cannot take a nonce: the module
  renders none. `test/phoenix_kit_projects/web/csp_inline_tags_test.exs`
  enforces both rules.
  """

  alias PhoenixKitWeb.CSP, as: Core

  @type kind :: :script | :style

  @doc "The page's nonce for `kind`, or `nil` (no nonce policy on this page)."
  @spec nonce(kind) :: String.t() | nil
  def nonce(kind) when kind in [:script, :style], do: Core.nonce(kind)

  @doc ~S' nonce="…" (with the leading space) for a tag written as a string, or "".'
  @spec attr(kind) :: String.t()
  def attr(kind) when kind in [:script, :style] do
    case nonce(kind) do
      value when is_binary(value) and value != "" -> ~s( nonce="#{Plug.HTML.html_escape(value)}")
      _ -> ""
    end
  end

  @doc "The session of a nested LiveView with the page's nonces added."
  @spec nested_session(map) :: map
  def nested_session(session) when is_map(session), do: Core.nested_session(session)

  @doc "The `session:` of a live session of this module: the page's nonces."
  @spec live_session(Plug.Conn.t()) :: map
  def live_session(%Plug.Conn{} = conn), do: Core.live_session(conn)

  @doc false
  def on_mount(_arg, params, session, socket),
    do: Core.on_mount(:default, params, session, socket)
end
