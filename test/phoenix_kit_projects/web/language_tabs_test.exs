defmodule PhoenixKitProjects.Web.LanguageTabsTest do
  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Modules.Languages
  alias PhoenixKitProjects.QueryCounter

  defmodule FormLive do
    @moduledoc false
    use Phoenix.LiveView

    alias PhoenixKitProjects.Web.Components.FormParts

    @impl true
    def mount(_, %{"codes" => codes}, socket) do
      tabs =
        for code <- codes do
          %{code: code, name: code, flag: nil, short_code: code, is_primary: code == "en-US"}
        end

      {:ok, assign(socket, tabs: tabs, title: "")}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <FormParts.words_block id="words" multilang_enabled={true} language_tabs={@tabs} current_lang="en-US">
        <input name="title" value={@title} phx-change="validate" />
      </FormParts.words_block>
      """
    end

    @impl true
    def handle_event("validate", %{"title" => title}, socket),
      do: {:noreply, assign(socket, title: title)}
  end

  test "always show region applies even to the only English tab", %{conn: conn} do
    {:ok, _} = Languages.set_always_show_region(true)
    {:ok, _, html} = live_isolated(conn, FormLive, session: %{"codes" => ~w(en-US et)})
    assert html =~ "English (US)"
    assert html =~ "Eesti"
  end

  test "validating the fields does not reread settings for every language", %{conn: conn} do
    assert validation_queries(conn, ~w(en-US de-DE)) ==
             validation_queries(conn, ~w(en-US de-DE fr-FR es-ES en-GB))
  end

  defp validation_queries(conn, codes) do
    {:ok, view, _} = live_isolated(conn, FormLive, session: %{"codes" => codes})

    {html, count} =
      QueryCounter.count(fn -> render_change(view, "validate", %{"title" => "Updated"}) end)

    assert html =~ ~s(value="Updated")
    count
  end
end
