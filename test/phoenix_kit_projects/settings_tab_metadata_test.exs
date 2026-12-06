defmodule PhoenixKitProjects.SettingsTabMetadataTest do
  @moduledoc """
  The settings tab's `metadata`, which core's Settings overview (3.11) lists
  and searches: every label it shows is a msgid of this module's catalogue
  (the overview translates through the tab's `gettext_backend`, so a label the
  catalogue lacks reads English in every language), and every `:tab` is a tab
  `ProjectsSettingsLive` has (`?tab=` with an unknown id opens the first tab).
  """
  use ExUnit.Case, async: true

  @pot File.read!("priv/gettext/default.pot")
  @page File.read!("lib/phoenix_kit_projects/web/projects_settings_live.ex")

  setup do
    [tab] = PhoenixKitProjects.settings_tabs()
    {:ok, metadata: tab.metadata}
  end

  test "describes the page and its tabs", %{metadata: metadata} do
    assert is_binary(metadata.description)
    assert [_ | _] = metadata.search
  end

  test "every label and the description are msgids of the catalogue", %{metadata: metadata} do
    for msgid <- [metadata.description | Enum.map(metadata.search, & &1.label)] do
      assert @pot =~ ~s(msgid "#{msgid}"), "#{inspect(msgid)} is not in priv/gettext/default.pot"
    end
  end

  test "every group names a tab the page has", %{metadata: metadata} do
    for %{tab: tab} <- metadata.search do
      assert @page =~ ~s(%{id: "#{tab}"), "the settings page has no #{inspect(tab)} tab"
    end
  end
end
