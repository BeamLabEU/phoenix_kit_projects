defmodule PhoenixKitProjects.Web.Components.RichText do
  @moduledoc """
  A description as it was written in the Leaf editor: formatted — bold,
  lists, links, images — with its `@` and `#` mentions resolved for the
  viewer as `<.mention_text>` resolves them (a link, a lock, or the label).

      <.rich_text text={Assignment.localized_description(a, lang)} scope={@phoenix_kit_current_scope} />
      <.rich_text text={…} scope={…} compact />   <%!-- a row or a card: smaller, clamped --%>

  The markdown is rendered as the editor draws it (`Leaf.Markdown.to_html/2`:
  MDEx with strikethrough and tables, an empty line kept as an empty
  paragraph, a lone tilde left a tilde), with hard line breaks, so a
  description written before the editor — plain text with newlines — reads
  exactly as it did, and sanitised by MDEx's allow-list: the text is
  whatever the person typed, so nothing it carries is trusted.
  Mentions are taken out before the render and put back after it, each as
  `<.mention_text>` draws it, so a token's brackets never reach markdown.
  The text's own pictures (`pkfile:` references, `InlineImages`) are
  resolved first, for the viewer.
  """

  use Phoenix.Component

  import Phoenix.HTML, only: [raw: 1]

  alias Phoenix.HTML.Safe
  alias PhoenixKit.Mentions
  alias PhoenixKit.Mentions.Token
  alias PhoenixKitProjects.InlineImages
  alias PhoenixKitWeb.Components.Core.MentionText

  # MDEx's allow-list keeps `class` and `style` on `div`, `span`, `code`
  # and `pre`: a writer could pin a `position:fixed` box (or the host's
  # `fixed inset-0` classes) over every viewer's page, a sign-in look-alike
  # on the task list. A description styles nothing, so both come off.
  @render_opts [
    render: [hardbreaks: true, unsafe: true],
    sanitize:
      Keyword.put(
        MDEx.Document.default_sanitize_options(),
        :rm_tag_attributes,
        Map.new(~w(div span code pre), &{&1, ~w(class style)})
      )
  ]

  attr(:text, :string, default: nil)
  attr(:scope, :any, default: nil, doc: "the viewer — decides what each mention resolves to")

  attr(:holder, :any,
    default: nil,
    doc: "the record the text belongs to — whose pictures it shows (`InlineImages`)"
  )

  attr(:urls, :map,
    default: nil,
    doc: "pictures already read for a list (`InlineImages.urls_for/3`), so a row reads none"
  )

  attr(:compact, :boolean,
    default: false,
    doc: "smaller text and three lines at most (rows, cards)"
  )

  attr(:allow_request, :boolean, default: true)
  attr(:class, :any, default: nil)

  def rich_text(%{text: text} = assigns) when text in [nil, ""], do: ~H""

  def rich_text(assigns) do
    assigns =
      assign(
        assigns,
        :html,
        to_html(assigns.text, assigns.scope, assigns.allow_request, assigns.holder, assigns.urls)
      )

    ~H"""
    <div class={[
      "pk-rich-text max-w-none break-words",
      "[&_p]:my-1 [&_p:first-child]:mt-0 [&_p:last-child]:mb-0",
      "[&_ul]:list-disc [&_ul]:pl-5 [&_ol]:list-decimal [&_ol]:pl-5 [&_li]:my-0.5",
      "[&_a]:link [&_a]:link-primary [&_strong]:font-semibold",
      "[&_code]:bg-base-200 [&_code]:px-1 [&_code]:rounded",
      "[&_blockquote]:border-l-2 [&_blockquote]:border-base-300 [&_blockquote]:pl-3",
      "[&_table]:my-1 [&_table]:block [&_table]:max-w-full [&_table]:overflow-x-auto [&_table]:border-collapse",
      # Leaf's column alignment applies to headers as well as cells.
      "[&_th]:font-semibold [&_th:not([align])]:text-left",
      "[&_th]:border [&_td]:border [&_th]:border-base-300 [&_td]:border-base-300",
      "[&_th]:px-2 [&_td]:px-2 [&_th]:py-0.5 [&_td]:py-0.5",
      # The editor saves a picture with its own `width`/`height`; a cap on
      # one side alone squashed it (the boss's 2026-10-31 photo), so the
      # height always follows the width, and a row lets the width follow
      # its height cap instead.
      "[&_img]:max-w-full [&_img]:h-auto [&_img]:object-contain [&_img]:rounded-box [&_img]:my-1",
      @compact && "text-sm line-clamp-3 [&_img]:max-h-24 [&_img]:w-auto",
      @class
    ]}>
      {raw(@html)}
    </div>
    """
  end

  @doc """
  The text as sanitised HTML with its mentions drawn for `scope`. Blank
  text is `""`; a text the renderer refuses comes back escaped.
  """
  @spec to_html(String.t() | nil, term(), boolean(), term(), map() | nil) :: String.t()
  def to_html(text, scope \\ nil, allow_request \\ true, holder \\ nil, urls \\ nil)
  def to_html(text, _scope, _allow, _holder, _urls) when text in [nil, ""], do: ""

  def to_html(text, scope, allow_request, holder, urls) when is_binary(text) do
    # The description's own pictures are kept by file (`pkfile:`): each
    # becomes an address this viewer may open, or is left out.
    text = InlineImages.resolve(text, scope, holder: holder, urls: urls || %{})
    pieces = Token.split(text)
    tokens = for %Token{} = t <- pieces, do: t

    # A fresh nonce per render: the placeholders are put back into HTML
    # the sanitiser already passed, so one the writer could type (into a
    # link or an image address) would splice a mention's markup into an
    # attribute.
    nonce = 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

    {markdown, _n} =
      Enum.map_reduce(pieces, 0, fn
        %Token{}, n -> {placeholder(nonce, n), n + 1}
        piece, n -> {piece, n}
      end)

    html = render_markdown(IO.iodata_to_binary(markdown), text)

    if tokens == [],
      do: html,
      else: put_mentions(html, tokens, nonce, text, scope, allow_request)
  end

  def to_html(_text, _scope, _allow, _holder, _urls), do: ""

  # Most descriptions are a line or two of plain words, drawn on every row
  # of a list and again on each change: those are put in paragraphs here,
  # as the renderer would (`plain_html/1`), and only text that could mean
  # something to markdown goes through MDEx and its sanitiser.
  defp render_markdown(markdown, text) do
    if plain?(markdown) do
      plain_html(markdown)
    else
      case Leaf.Markdown.to_html(markdown, @render_opts) do
        {:ok, html} -> html
        {:error, _} -> text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
      end
    end
  end

  # Nothing markdown or HTML reads: no markup character, no line starting
  # or ending in white space (indented code, hard breaks), no `1.` list, and
  # no empty line beyond the one between two paragraphs (the editor's way of
  # writing an empty line, which only `Leaf.Markdown` draws).
  @markup ~r/[\\`*_\[\]()!#<>&~|=+\-:\r]|(?:^|\n)[ \t]|[ \t](?:\n|$)|(?:^|\n)\d+\.|\n\n\n/

  # A link's target, with one level of parentheses inside (`Foo_(bar)`).
  @link_target "[^()\\s]*(?:\\([^()\\s]*\\)[^()\\s]*)*"

  @doc """
  A description as one line of plain text, for a list's cell or a tooltip:
  a mention reads as its name (`@Anna`), a link as its text, and pictures,
  markdown marks and line breaks are gone. Max, 2026-11-27: the projects
  list showed `@[user:…|maxdon2001]`. Nil for nothing to show.
  """
  @spec one_line(String.t() | nil) :: String.t() | nil
  def one_line(nil), do: nil

  def one_line(markdown) when is_binary(markdown) do
    # Mentions and code spans are set aside and put back as they are, so no
    # markdown rule below can touch a label or code (codex, 2026-11-27:
    # `Alice__Ops` lost its underscores, a code span its comparison).
    {text, kept} = set_aside(markdown)

    text
    |> String.replace(~r/!\[[^\]]*\]\(#{@link_target}\)/u, "")
    |> String.replace(~r/\[([^\]]*)\]\(#{@link_target}\)/u, "\\1")
    |> String.replace(~r/<((?:https?|mailto):[^>\s]+)>/u, "\\1")
    |> String.replace(~r/<\/?[a-zA-Z][^>]*>/u, " ")
    |> String.replace(~r/(?m)^\s{0,3}(?:\#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)/u, "")
    # Emphasis only as a pair around text: `foo__bar`, `2**3`, `*.ex` stay.
    |> String.replace(~r/(\*\*|__|~~)(?=\S)(.+?)(?<=\S)\1/u, "\\2")
    |> String.replace(~r/(?<![\w*])\*(?=\S)([^*\n]+?)(?<=\S)\*(?![\w*])/u, "\\1")
    |> String.replace(~r/(?<!\w)_(?=\S)([^_\n]+?)(?<=\S)_(?!\w)/u, "\\1")
    |> put_back(kept)
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> case do
      "" -> nil
      line -> line
    end
  end

  # Each mention becomes its name, each code span its text, behind a
  # numbered marker. Escape a literal marker prefix in ordinary text.
  defp set_aside(markdown) do
    {text, kept} =
      ~r/`[^`\n]+`/u
      |> Regex.split(markdown, include_captures: true)
      |> Enum.map_reduce(%{}, &set_aside_piece/2)

    {Enum.join(text), kept}
  end

  defp set_aside_piece("`" <> rest = piece, acc) when byte_size(piece) > 2 do
    if String.ends_with?(rest, "`"),
      do: hold(String.slice(rest, 0..-2//1), acc),
      else: set_aside_mentions(piece, acc)
  end

  defp set_aside_piece(piece, acc), do: set_aside_mentions(piece, acc)

  defp set_aside_mentions(piece, acc) do
    {pieces, acc} =
      piece
      |> Token.split()
      |> Enum.map_reduce(acc, fn
        %Token{kind: :user, label: label}, acc -> hold("@" <> label, acc)
        %Token{label: label}, acc -> hold(label, acc)
        text, acc -> {String.replace(text, <<0>>, <<0, ?L>>), acc}
      end)

    {Enum.join(pieces), acc}
  end

  defp hold(text, kept) do
    key = Integer.to_string(map_size(kept))
    {<<0>> <> key <> "X", Map.put(kept, key, text)}
  end

  defp put_back(text, kept) do
    Regex.replace(~r/\x00(?:L|(\d+)X)/, text, fn
      _, "" -> <<0>>
      _, key -> Map.fetch!(kept, key)
    end)
  end

  @doc false
  @spec plain?(String.t()) :: boolean()
  def plain?(markdown), do: not Regex.match?(@markup, markdown)

  @doc false
  # What MDEx renders a plain text as (hard line breaks): paragraphs at
  # blank lines, `<br>` within one.
  @spec plain_html(String.t()) :: String.t()
  def plain_html(markdown) do
    markdown
    |> String.split(~r/\n(?:[ \t]*\n)+/)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.map_join("\n", fn para ->
      "<p>" <> (para |> String.trim("\n") |> String.split("\n") |> Enum.join("<br>\n")) <> "</p>"
    end)
  end

  # Letters and digits only: markdown leaves it alone, the sanitiser too.
  defp placeholder(nonce, n), do: "PKMENTION#{nonce}N#{n}X"

  defp put_mentions(html, tokens, nonce, text, scope, allow_request) do
    context = Mentions.context(text, user_uuid: user_uuid(scope), scope: scope)

    marks =
      tokens
      |> Enum.with_index()
      |> Enum.map(fn {token, n} ->
        {placeholder(nonce, n), mention_html(token, context, scope, allow_request),
         label_html(token)}
      end)

    # A chip goes back only where text stands. A token written as a link or
    # an image address (`[x](#[project:…|…])`) left its placeholder inside an
    # attribute, and the chip's markup was spliced into `href="…"`; there it
    # becomes the token's label, escaped.
    ~r/<[^>]*>/
    |> Regex.split(html, include_captures: true)
    |> Enum.map_join(&put_marks(&1, marks))
  rescue
    _ -> html
  end

  defp put_marks("<" <> _ = tag, marks),
    do:
      Enum.reduce(marks, tag, fn {mark, _chip, label}, acc -> String.replace(acc, mark, label) end)

  defp put_marks(text, marks),
    do:
      Enum.reduce(marks, text, fn {mark, chip, _label}, acc -> String.replace(acc, mark, chip) end)

  defp label_html(%Token{label: label}) when is_binary(label),
    do: label |> Phoenix.HTML.html_escape() |> Safe.to_iodata() |> IO.iodata_to_binary()

  defp label_html(_token), do: ""

  defp mention_html(token, context, scope, allow_request) do
    info = Map.get(context, {token.type, token.uuid}, %{state: :missing})

    # Called by hand, so the assigns carry the change-tracking key a
    # component's `assign/3` insists on, and the token's own `text` (the
    # component draws nothing without one; `pieces`, given, spares it the
    # read). Without them every mention raised or came out empty, and the
    # description showed the bare placeholders instead of the names.
    %{
      __changed__: nil,
      pieces: [{token, info}],
      text: token.raw,
      scope: scope,
      class: nil,
      allow_request: allow_request,
      withhold_titles: false,
      rest: %{}
    }
    |> MentionText.mention_text()
    |> Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp user_uuid(%{user: %{uuid: uuid}}), do: uuid
  defp user_uuid(_), do: nil
end
