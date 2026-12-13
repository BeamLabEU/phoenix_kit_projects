defmodule PhoenixKitProjects.Web.RichTextRenderTest do
  @moduledoc """
  A description reads on the page as it did in the editor: Leaf (0.15) writes
  `~~struck~~`, tables and empty lines (one more newline than the blank line
  between two paragraphs), and `RichText` draws them as Leaf does
  (`Leaf.Markdown.to_html/2`), with the sanitiser still in front.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias PhoenixKitProjects.Web.Components.RichText

  test "strikethrough is struck; a lone tilde stays a tilde" do
    html = RichText.to_html("A ~~gone~~ word, about ~5 minutes")
    assert html =~ "<del>gone</del>"
    assert html =~ "about ~5 minutes"
  end

  test "a table the editor wrote is a table" do
    html = RichText.to_html("| Room | Hours |\n|---|---:|\n| Kitchen | 4 |")
    assert html =~ "<table>"
    assert html =~ "<th>Room</th>"
    assert html =~ ~s(<td align="right">4</td>)
  end

  test "table headers respect the editor's column alignment" do
    html =
      render_component(&RichText.rich_text/1,
        text: "| Room | Material | Hours |\n|---|:---:|---:|\n| Kitchen | Oak | 4 |"
      )

    assert html =~ ~s(<th align="center">Material</th>)
    assert html =~ ~s(<th align="right">Hours</th>)
    refute html =~ "[&amp;_th]:text-left"
  end

  test "an empty line is an empty paragraph, never folded into the gap" do
    html = RichText.to_html("First\n\n\nSecond")
    assert html =~ ~r{<p>First</p>\s*<p><br></p>\s*<p>Second</p>}

    # One blank line is only the gap between two paragraphs, as before.
    refute RichText.to_html("First\n\nSecond") =~ "<br>"
  end

  test "plain text keeps its fast path and its line breaks" do
    assert RichText.plain?("Two\nlines")
    refute RichText.plain?("First\n\n\nSecond")
    assert RichText.to_html("Two\nlines") == "<p>Two<br>\nlines</p>"
  end

  test "the sanitiser still runs: no script, no pinned box" do
    html =
      RichText.to_html(
        ~s[~~x~~ <script>alert(1)</script><div style="position:fixed" class="fixed inset-0">y</div>]
      )

    refute html =~ "<script"
    refute html =~ "position:fixed"
    refute html =~ "inset-0"
    assert html =~ "<del>x</del>"
  end
end
