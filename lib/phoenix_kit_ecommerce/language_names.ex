defmodule PhoenixKitEcommerce.LanguageNames do
  @moduledoc """
  The name to show for an enabled language.

  A newer core names a language through
  `PhoenixKit.Modules.Languages.display_name/2`: `"English"` while `en-US` is
  the only English enabled, `"English (United States)"` beside `en-GB`, and
  always with its region when the site's "Always show the language region"
  setting is on. A core without that function keeps the language's own name
  (`lang.name`), as before. The check is made at run time, so the module
  builds and works against either core.

  Only the shown name changes; codes and stored values never do.
  """

  @languages PhoenixKit.Modules.Languages

  @doc """
  The display name of `lang` (a `%Language{}` or a map with `:code` and
  `:name`). `opts` go to core's `display_name/2` (`:alongside`,
  `:always_show_region`, `:native`) and are ignored on an older core.
  """
  @spec display_name(map(), keyword()) :: String.t() | nil
  def display_name(lang, opts \\ []), do: display_name(@languages, lang, opts)

  @doc false
  # `languages` is the module to ask: core's, or a stand-in in tests.
  @spec display_name(module(), map(), keyword()) :: String.t() | nil
  def display_name(languages, lang, opts) do
    if core_display_name?(languages) do
      # `apply/3`: a released core lacks the function, and a direct call
      # would warn at compile time there.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(languages, :display_name, [lang, opts])
    else
      Map.get(lang, :name) || Map.get(lang, :code)
    end
  end

  @doc """
  Whether the running core names languages itself (`display_name/2`), so a
  caller with its own older naming rule knows when to keep it.
  """
  @spec available?() :: boolean()
  def available?, do: core_display_name?(@languages)

  @doc false
  @spec available?(module()) :: boolean()
  def available?(languages), do: core_display_name?(languages)

  defp core_display_name?(languages) do
    Code.ensure_loaded?(languages) and function_exported?(languages, :display_name, 2)
  end
end
