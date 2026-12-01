defmodule PhoenixKitProjects.Web.CSPInlineTagsTest do
  @moduledoc """
  The module works under a host's nonce Content-Security-Policy: every inline
  `<script>` / `<style>` it renders carries the nonce
  (`PhoenixKitProjects.Web.CSP`), it renders no inline event handler (no nonce
  covers an attribute), and every `<style>` its JS creates is stamped before
  it joins the document. The Leaf editor renders a `<style>` and `<script>` of
  its own, so every render of it is handed both nonces; what a rendered editor
  carries is `PhoenixKitProjects.Web.LeafCSPTest`. Modelled on core's
  `csp_inline_tags_test.exs`.
  """
  use ExUnit.Case, async: true

  alias PhoenixKitProjects.Web.CSP

  @bundles ~w(phoenix_kit_projects.js phoenix_kit_projects_drafts.js)
  @doc_heredoc ~r/@(?:moduledoc|doc|typedoc)\s+(?:~[sS])?"""\n.*?\n\s*"""/s

  # No deliberate exemptions: the module renders no e-mail body and no cached
  # document. A file that only handles such tags as text would be listed here
  # with the reason.
  @exempt []

  @tag_opening ~r/<(script|style)\b[^>]*>/s

  # The opening tag of a component that may render Leaf, up to its own `>`: a
  # value in `{…}` (braces nested) or in quotes may hold a `>`, and a render
  # with an inner block must not borrow the attributes of what is inside it.
  @component_tag ~r/<(?:\.live_component|(?:Leaf)?\.leaf_editor)(?![\w.])(?:(\{(?:[^{}]++|(?1))*+\})|"[^"]*+"|[^>{}"])*+>/

  test "no inline <script> or <style> in lib/ is written without a nonce" do
    offenders =
      for path <- Path.wildcard("lib/**/*.{ex,heex}"),
          path not in @exempt,
          {opening, number} <- tag_openings(path),
          not String.contains?(opening, "src="),
          not (opening =~ "CSP.nonce(" or opening =~ "CSP.attr("),
          do: "#{path}:#{number}"

    assert offenders == [],
           "inline tags without `nonce={PhoenixKitProjects.Web.CSP.nonce(kind)}`:\n" <>
             Enum.join(offenders, "\n")
  end

  test "the scan sees the tags the module renders, in HEEx and in a string" do
    assert Enum.any?(
             tag_openings("lib/phoenix_kit_projects/web/components/viz_palette.ex"),
             fn {opening, _} -> opening =~ "<style" and opening =~ "CSP.nonce(:style)" end
           )

    assert Enum.any?(
             tag_openings("lib/phoenix_kit_projects/calendar_display.ex"),
             fn {opening, _} -> opening =~ "<style" and opening =~ "CSP.attr(:style)" end
           )
  end

  # Leaf renders an inline `<style>` and `<script>` of its own, which the check
  # above cannot see (they are in the dependency): each render of it hands over
  # both nonces.
  test "every Leaf editor rendered in lib/ is given both nonces" do
    sources =
      for path <- Path.wildcard("lib/**/*.{ex,heex}"),
          do: {path, path |> File.read!() |> markup_source()}

    renders = for {path, source} <- sources, tag <- leaf_renders(source), do: {path, tag}

    assert renders != [], "no Leaf render found: the pattern no longer matches the sources"

    # A render the tag pattern cannot read is still mentioned: it must not
    # pass unchecked.
    mentions = sources |> Enum.map(fn {_, source} -> leaf_mentions(source) end) |> Enum.sum()

    assert mentions == length(renders),
           "#{mentions} mentions of a Leaf editor in lib/, #{length(renders)} of them read as renders"

    offenders = for {path, tag} <- renders, not both_nonces?(tag), do: path

    assert offenders == [],
           "Leaf without `script_nonce` and `style_nonce`: " <> inspect(offenders)
  end

  test "the Leaf pattern matches what it is meant to" do
    assert [_] = leaf_renders(~s(<.live_component\n  id="a"\n  module={Leaf}\n/>))
    assert [_] = leaf_renders(~s(<.leaf_editor id="a" />))
    assert [_] = leaf_renders(~s(<Leaf.leaf_editor id="a" />))
    assert [] = leaf_renders(~s(<.live_component module={Other} id="a" />))
    assert [] = leaf_renders(~s(<.live_component module={Other} />\n<p module={Leaf} />))

    # A `>` inside a value does not end the tag.
    assert [tag] =
             leaf_renders(~s|<.live_component a={fn x -> %{y: x} end} b=">" module={Leaf} />|)

    assert String.ends_with?(tag, "module={Leaf} />")

    # Whitespace around `=` and inside the braces does not hide a render.
    assert [_] = leaf_renders(~s|<.live_component module = { Leaf } />|)
    assert leaf_mentions(~s|<.live_component module = { Leaf } />|) == 1
    refute both_nonces?(hd(leaf_renders(~s|<.live_component module = { Leaf } />|)))

    # What the pattern cannot read is still counted; a closing tag is not.
    unread = ~s(<.live_component id='a>b' module={Leaf} />)
    assert leaf_renders(unread) == []
    assert leaf_mentions(unread) == 1
    assert leaf_mentions("<.leaf_editor>x</.leaf_editor>") == 1
    assert leaf_mentions("<Leaf.leaf_editor>x</Leaf.leaf_editor>") == 1
  end

  # A render with an inner block ends at its own `>`, whatever the elements
  # inside carry.
  test "only a Leaf render's own attributes count" do
    nonces =
      "script_nonce={PhoenixKitProjects.Web.CSP.nonce(:script)} " <>
        "style_nonce={PhoenixKitProjects.Web.CSP.nonce(:style)}"

    block = "<.live_component module={Leaf}>\n  <x #{nonces} />\n</.live_component>"

    assert [tag] = leaf_renders(block)
    refute both_nonces?(tag)
    assert [tag] = leaf_renders("<.live_component module={Leaf} #{nonces}>x</.live_component>")
    assert both_nonces?(tag)

    # A later attribute on the same line cannot supply the script nonce.
    refute both_nonces?(
             "<.live_component module={Leaf} script_nonce={nil} other={CSP.nonce(:script)} " <>
               "style_nonce={CSP.nonce(:style)} />"
           )

    # Spaced attribute syntax still reads.
    assert both_nonces?(
             "<.live_component module={Leaf} script_nonce = {CSP.nonce(:script)} " <>
               "style_nonce = {CSP.nonce(:style)} />"
           )
  end

  # `nonce={…}` is HEEx. In a plain string it is rendered as written.
  test "a `nonce={…}` attribute in an .ex file sits inside a ~H template" do
    offenders =
      for path <- Path.wildcard("lib/**/*.ex"),
          lines = path |> File.read!() |> code_lines(),
          {line, number} <- lines,
          line =~ "nonce={PhoenixKitProjects.Web.CSP",
          not in_heex?(lines, number),
          do: "#{path}:#{number}"

    assert offenders == [],
           "write `<style\#{PhoenixKitProjects.Web.CSP.attr(:style)}>` in a plain string:\n" <>
             Enum.join(offenders, "\n")
  end

  @events ~w(click dblclick change input submit reset invalid select focus blur focusin focusout
             keydown keyup keypress load error scroll wheel resize toggle contextmenu copy cut
             paste drop) ++
            ~w(mousedown mouseup mouseover mouseout mousemove mouseenter mouseleave) ++
            ~w(touchstart touchend touchmove pointerdown pointerup pointermove) ++
            ~w(dragstart dragend dragover dragenter dragleave animationend transitionend)
  @handler Regex.compile!("\\son[a-z]+=[\"'{]|\\son(?:#{Enum.join(@events, "|")})\\s*=\\s*[\"'{]")
  @js_url ~r/\b(?:href|src|action|formaction)\s*=\s*["'{]\s*["']?\s*javascript:/i

  test "no markup in lib/ carries an inline event handler" do
    offenders =
      for path <- Path.wildcard("lib/**/*.{ex,heex}"),
          {line, number} <- path |> File.read!() |> code_lines(),
          not (line =~ ~r/^\s*(#|iex>|\.\.\.>)/),
          line =~ @handler or line =~ @js_url,
          do: "#{path}:#{number}"

    assert offenders == [],
           "inline handlers (no nonce covers them; use a `phx-` binding, a hook, or a " <>
             "`data-pkp-*` attribute handled in phoenix_kit_projects.js):\n" <>
             Enum.join(offenders, "\n")
  end

  test "the handler pattern catches what it is for" do
    assert ~S|<button onclick="window.print()">| =~ @handler
    assert ~s(<img onerror={@x}>) =~ @handler
    assert ~S|<a href="javascript:void(0)">| =~ @js_url
    refute ~s(<button phx-click="go" data-pkp-print>) =~ @handler
  end

  test "the JS builds no markup with an inline event handler" do
    offenders =
      for file <- @bundles,
          {line, number} <- bundle_lines(file),
          not (line =~ ~r{^\s*(//|\*|/\*)}),
          line =~ ~r/\son[a-z]+=\\?["']/ or line =~ ~r/["'`]\s*javascript:/i,
          do: "#{file}:#{number}"

    assert offenders == [], Enum.join(offenders, "\n")
  end

  test "every <style>/<script> the JS creates is stamped, and none is written as a string" do
    offenders =
      for file <- @bundles,
          {line, number} <- bundle_lines(file),
          not (line =~ ~r{^\s*(//|\*|/\*)}),
          problem = element_problem(line),
          do: "#{file}:#{number} #{problem}"

    assert offenders == [], Enum.join(offenders, "\n")
  end

  defp element_problem(line) do
    cond do
      line =~ ~r/createElement\(["']style["']\)/ and
          not (line =~ ~r/adoptStyle\(document\.createElement\(["']style["']\)\)/) ->
        "creates a <style> without `adoptStyle(…)`"

      line =~ ~r/createElement\(["']script["']\)/ ->
        "creates a <script>"

      line =~ ~r/["'`]<(style|script)\b/ ->
        "builds a <style>/<script> tag as a string"

      true ->
        nil
    end
  end

  describe "PhoenixKitProjects.Web.CSP" do
    # Whatever core is installed (the published one has no `PhoenixKitWeb.CSP`),
    # a page with no nonce renders as it always did.
    test "with no nonce on the page: no attribute, the session untouched" do
      assert CSP.nonce(:style) == nil
      assert CSP.nonce(:script) == nil
      assert CSP.attr(:style) == ""
      assert CSP.nested_session(%{"id" => "x"}) == %{"id" => "x"}
      assert CSP.on_mount(:default, %{}, %{}, :socket) == {:cont, :socket}

      assert String.starts_with?(PhoenixKitProjects.CalendarDisplay.loading_style(), "<style>")
    end

    test "with core's CSP support: the page's nonce reaches the tags and a nested view" do
      if Code.ensure_loaded?(PhoenixKitWeb.CSP) do
        session = %{"phoenix_kit_csp_nonces" => %{"style" => "st-1", "script" => "sc-1"}}
        assert CSP.on_mount(:default, %{}, session, :socket) == {:cont, :socket}

        assert CSP.nonce(:style) == "st-1"
        assert CSP.nonce(:script) == "sc-1"
        assert CSP.attr(:style) == ~s( nonce="st-1")
        assert CSP.nested_session(%{"id" => "x"}) == Map.put(session, "id", "x")

        assert String.starts_with?(
                 PhoenixKitProjects.CalendarDisplay.loading_style(),
                 ~s(<style nonce="st-1">)
               )
      end
    end
  end

  # Whitespace-tolerant: a render written `module = { Leaf }` is a render too,
  # and must not pass unchecked (or be invisible to the mention count).
  @leaf_module ~r/\smodule\s*=\s*\{\s*Leaf\s*\}/

  defp leaf_renders(source) do
    for [tag | _] <- Regex.scan(@component_tag, source),
        tag =~ "leaf_editor" or tag =~ @leaf_module,
        do: tag
  end

  defp leaf_mentions(source) do
    source = String.replace(source, ~r{</[\w.]*leaf_editor\s*>}, "")
    length(Regex.scan(~r/module\s*=\s*\{\s*Leaf\s*\}|(?<!\w)leaf_editor(?!\w)/, source))
  end

  defp both_nonces?(tag) do
    tag =~ ~r/\sscript_nonce\s*=\s*\{[^{}]*CSP\.nonce\(:script\)/ and
      tag =~ ~r/\sstyle_nonce\s*=\s*\{[^{}]*CSP\.nonce\(:style\)/
  end

  defp bundle_lines(file) do
    "priv/static/assets/#{file}" |> File.read!() |> String.split("\n") |> Enum.with_index(1)
  end

  defp in_heex?(lines, number) do
    lines
    |> Enum.take(number - 1)
    |> Enum.reverse()
    |> Enum.find(fn {line, _} -> line =~ ~s(""") end)
    |> case do
      {opener, _} -> opener =~ ~s(~H""")
      nil -> false
    end
  end

  defp tag_openings(path) do
    source = path |> File.read!() |> markup_source()

    for [{start, length}] <- Regex.scan(@tag_opening, source, return: :index, capture: :first) do
      line = source |> binary_part(0, start) |> String.split("\n") |> length()
      {binary_part(source, start, length), line}
    end
  end

  # The source with what is not markup blanked, line numbers kept:
  # documentation, HEEx comments and Elixir comment lines.
  defp markup_source(source) do
    blank = fn text -> String.replace(text, ~r/[^\n]/, "") end

    source
    |> then(&Regex.replace(@doc_heredoc, &1, blank))
    |> then(&Regex.replace(~r/@(?:moduledoc|doc|typedoc)\s+"[^"\n]*"/, &1, blank))
    |> then(&Regex.replace(~r/<%!--.*?--%>/s, &1, blank))
    |> then(&Regex.replace(~r/^[ \t]*#[^\n]*$/m, &1, ""))
  end

  defp code_lines(source) do
    @doc_heredoc
    |> Regex.replace(source, fn doc -> String.replace(doc, ~r/[^\n]/, "") end)
    |> String.split("\n")
    |> Enum.with_index(1)
  end
end
