defmodule PhoenixKitProjects.LanguageNames do
  @moduledoc """
  Core's naming of an enabled language, when the running core has it.

  A newer core names a language through
  `PhoenixKit.Modules.Languages.native_display_name/2`: `"Deutsch"` while
  `de-DE` is the only German enabled, `"Deutsch (Deutschland)"` beside
  `de-AT`, and always with its region when the site's "Always show the
  language region" setting is on. An older core lacks it; then
  `available?/0` is `false`, `native_display_name/2` returns `nil`, and the
  caller keeps its own rule. The check is made at run time, so the module
  builds and works against either core.

  Only the shown name changes; codes and stored values never do.
  """

  @languages PhoenixKit.Modules.Languages

  @doc "Whether the running core names languages itself."
  @spec available?() :: boolean()
  def available?, do: available?(@languages)

  @doc false
  # `languages` is the module to ask: core's, or a stand-in in tests.
  @spec available?(module()) :: boolean()
  def available?(languages) do
    Code.ensure_loaded?(languages) and function_exported?(languages, :native_display_name, 2)
  end

  @doc """
  The name `lang` (a `%Language{}`, a map with `:code` and `:name`, or a code)
  calls itself, by core's rule; `opts` go to core (`:alongside`,
  `:always_show_region`). `nil` on a core without the function.
  """
  @spec native_display_name(map() | String.t(), keyword()) :: String.t() | nil
  def native_display_name(lang, opts \\ []), do: native_display_name(@languages, lang, opts)

  @doc false
  @spec native_display_name(module(), map() | String.t(), keyword()) :: String.t() | nil
  def native_display_name(languages, lang, opts) do
    if available?(languages) do
      # `apply/3`: a released core lacks the function, and a direct call
      # would warn at compile time there.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(languages, :native_display_name, [lang, opts])
    end
  end
end
