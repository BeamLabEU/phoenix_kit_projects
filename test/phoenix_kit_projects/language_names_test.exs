defmodule PhoenixKitProjects.LanguageNamesTest do
  use ExUnit.Case, async: true

  alias PhoenixKitProjects.LanguageNames
  alias PhoenixKitProjects.Web.Components.FormParts

  # Stands in for a core with `Languages.native_display_name/2`.
  defmodule NewCore do
    def native_display_name(lang, opts), do: {:core, lang.code, opts}
  end

  # Stands in for a released core without it.
  defmodule OldCore do
    def get_enabled_languages, do: []
  end

  @en_us %{code: "en-US", name: "English (United States)"}

  describe "LanguageNames" do
    test "asks core's native_display_name/2, passing the options through, when core has it" do
      assert LanguageNames.available?(NewCore)

      assert LanguageNames.native_display_name(NewCore, @en_us, alongside: ["en-GB"]) ==
               {:core, "en-US", [alongside: ["en-GB"]]}
    end

    test "answers nil on a core without it, so the caller keeps its own rule" do
      refute LanguageNames.available?(OldCore)
      refute LanguageNames.available?(Elixir.NoSuchLanguagesModule)
      assert LanguageNames.native_display_name(OldCore, @en_us, []) == nil
    end

    # `always_show_region: true` keeps the region on a new core without a
    # settings read; an old core answers nil.
    test "against the core this suite is built with" do
      name = LanguageNames.native_display_name(@en_us, always_show_region: true)

      if LanguageNames.available?(),
        do: assert(name =~ "("),
        else: assert(is_nil(name))
    end
  end

  describe "FormParts.native_tabs/2 on a core without native_display_name/2" do
    defp tab(code, name), do: %{code: code, name: name, flag: nil, is_primary: false}

    test "names each tab in its own language" do
      tabs = [tab("et", "Estonian"), tab("ru", "Russian"), tab("xx-unknown", "Unknown")]

      assert Enum.map(FormParts.native_tabs(tabs, false), & &1.name) ==
               ["Eesti", "Русский", "Unknown"]
    end

    test "names the region only when two variants of the language are on" do
      lone = FormParts.native_tabs([tab("et", "Estonian"), tab("en-US", "English (US)")], false)
      assert Enum.map(lone, & &1.name) == ["Eesti", "English"]

      both =
        FormParts.native_tabs([tab("en-US", "English (US)"), tab("en-GB", "English (UK)")], false)

      assert Enum.all?(both, &(&1.name =~ "("))
    end

    test "leaves a value that is not a list alone" do
      assert FormParts.native_tabs(nil, false) == nil
    end
  end
end
