defmodule PhoenixKitEcommerce.LanguageNamesTest do
  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.LanguageNames

  # Stands in for a core with `Languages.display_name/2`.
  defmodule NewCore do
    def display_name(lang, opts), do: {:core, lang.code, opts}
  end

  # Stands in for a released core without it.
  defmodule OldCore do
    def get_enabled_languages, do: []
  end

  @en_us %{code: "en-US", name: "English (United States)"}

  describe "display_name/3" do
    test "asks core's display_name/2, passing the options through, when core has it" do
      assert LanguageNames.display_name(NewCore, @en_us, alongside: ["en-GB"]) ==
               {:core, "en-US", [alongside: ["en-GB"]]}
    end

    test "keeps the language's own name on a core without display_name/2" do
      assert LanguageNames.display_name(OldCore, @en_us, []) == "English (United States)"
    end

    test "falls back to the code when an old core's language has no name" do
      assert LanguageNames.display_name(OldCore, %{code: "xx", name: nil}, []) == "xx"
    end

    test "keeps the name when the languages module is not loaded at all" do
      assert LanguageNames.display_name(Elixir.NoSuchLanguagesModule, @en_us, []) ==
               "English (United States)"
    end
  end

  describe "available?/1" do
    test "true for a core with display_name/2, false without it" do
      assert LanguageNames.available?(NewCore)
      refute LanguageNames.available?(OldCore)
      refute LanguageNames.available?(Elixir.NoSuchLanguagesModule)
    end
  end

  describe "translation tab labels on a core without display_name/2" do
    alias PhoenixKitEcommerce.Web.Components.TranslationTabs

    test "keep the component's own rule: the region is dropped" do
      langs = [@en_us, %{code: "en-GB", name: "English (United Kingdom)"}]
      assert TranslationTabs.tab_name(@en_us, langs, false) == "English"
    end

    test "a name that is just the code shows the code upper-cased" do
      lang = %{code: "xx", name: nil}
      assert TranslationTabs.tab_name(lang, [lang], false) == "XX"
    end
  end

  describe "translation tab labels on a core that names languages itself" do
    alias PhoenixKitEcommerce.Web.Components.TranslationTabs

    # Both variants are listed, so a new core keeps the regions too, and the
    # component's own rule must not drop them.
    test "keep the name as core gave it" do
      langs = [@en_us, %{code: "en-GB", name: "English (United Kingdom)"}]
      assert TranslationTabs.tab_name(@en_us, langs, true) == "English (United States)"
    end

    test "a name that is just the code shows the code upper-cased" do
      lang = %{code: "xx", name: nil}
      assert TranslationTabs.tab_name(lang, [lang], true) == "XX"
    end
  end

  describe "display_name/2 against the core this suite is built with" do
    # `always_show_region: true` keeps the region on a new core without a
    # settings read; an old core keeps the name as it is. Both give the full name.
    test "a forced region gives the full name on either core" do
      assert LanguageNames.display_name(@en_us, always_show_region: true) ==
               "English (United States)"
    end
  end
end
