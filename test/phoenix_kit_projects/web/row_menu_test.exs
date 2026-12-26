defmodule PhoenixKitProjects.Web.RowMenuTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import PhoenixKitProjects.Web.Components.RowMenu

  test "the button of a ⋮ menu is named in the reader's language, or as the page says" do
    name = fn locale, assigns ->
      Gettext.with_locale(PhoenixKitProjects.Gettext, locale, fn ->
        ~H|<.row_menu id="m" {@given}><li>x</li></.row_menu>|
        |> rendered_to_string()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-row-menu-trigger]")
        |> LazyHTML.attribute("aria-label")
      end)
    end

    assert name.("ru", %{given: %{}}) == ["Действия"]
    assert name.("et", %{given: %{}}) == ["Toimingud"]
    assert name.("ru", %{given: %{label: "Other"}}) == ["Other"]
  end
end
