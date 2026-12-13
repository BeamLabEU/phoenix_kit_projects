defmodule PhoenixKitProjects.Web.CrumbsEditTitlesTest do
  @moduledoc """
  An edit page's titles (`Crumbs.edit_titles/2`): the header names the
  record, the browser tab and the drawer's heading read "Edit <name>", and
  an embedded form drops the header assigns with `page_title`
  (`Helpers.keep_host_title/1`). Pure: no database.
  """

  use ExUnit.Case, async: true

  alias PhoenixKitProjects.Web.Crumbs
  alias PhoenixKitProjects.Web.Helpers

  test "names the record, linked when a path is given" do
    assert Crumbs.edit_titles("  Kitchen\n", "/admin/projects/ACME") == [
             page_title: "Edit Kitchen",
             heading: "Edit Kitchen",
             page_heading: "Kitchen",
             page_heading_path: "/admin/projects/ACME"
           ]

    assert Crumbs.edit_titles("Measure")[:page_heading_path] == nil
  end

  test "a blank name reads Untitled, never \"Edit \"" do
    for name <- [nil, "", "   "] do
      titles = Crumbs.edit_titles(name)
      assert titles[:page_heading] == "Untitled"
      assert titles[:page_title] == "Edit Untitled"
    end
  end

  defp socket(assigns),
    do: %Phoenix.LiveView.Socket{assigns: Map.merge(%{__changed__: %{}}, assigns)}

  test "an embedded form keeps the heading and drops the page's header assigns" do
    titles = Map.new(Crumbs.edit_titles("Measure", "/x"))

    embedded = Helpers.keep_host_title(socket(Map.put(titles, :embed_mode, :emit)))
    assert embedded.assigns.heading == "Edit Measure"
    assert embedded.assigns.page_title == nil
    assert embedded.assigns.page_heading == nil
    assert embedded.assigns.page_heading_path == nil

    page = Helpers.keep_host_title(socket(Map.put(titles, :embed_mode, :navigate)))
    assert page.assigns.page_title == "Edit Measure"
    assert page.assigns.page_heading == "Measure"
    assert page.assigns.page_heading_path == "/x"
  end
end
