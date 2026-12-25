defmodule PhoenixKitProjects.Web.Components.FormParts do
  @moduledoc """
  The building blocks of the module's edit popups, lifted out of the task
  popup (the newest, the design the others follow — the boss, 2026-10-30:
  "the lack of tabs, the user assignment thing being different in basically
  every pop-up"):

    * `form_header/1` — where the record sits and what is happening to it
      on one line, and under it the record's name as it is being typed;
    * `form_tabs/1` — the tab strip over the panes of one form; every pane
      stays in the form and is only hidden, so a switch loses nothing
      typed and a save posts all of them; a tab holding an error carries a
      dot;
    * `form_pane/1` — one of those panes;
    * `words_block/1` — the language tabs (with the AI translate button)
      over the translatable fields, and only those: the wrapper re-mounts
      on a language switch;
    * `kept_note/1` — "changed while you were offline", with the button that
      puts the typed text back;
    * `status_choices/1` — the status as a row of coloured choices, one
      press each.

  The assignee picker, the time pickers and the amount-of-time input are
  components of their own (`AssigneeField`, `TimeInput`,
  `DurationInput`).
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKitWeb.Components.Core.NavTabs
  import PhoenixKitWeb.Components.MultilangForm, only: [multilang_fields_wrapper: 1]
  import PhoenixKitAI.Components.AITranslate, only: [ai_multilang_tabs: 1]

  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitProjects.L10n
  alias PhoenixKitProjects.Web.Components.{AssignmentStatusBadge, ConfirmAction}

  # ── Header ─────────────────────────────────────────────────────────

  @doc """
  The popup's header, one row (the boss, 2026-10-31: compact, the same in
  every popup): `:context` first (the record's ref pill, a back arrow),
  then the title, which the form keeps up to date as the name is typed —
  an emptied name shows a muted "Untitled" rather than the last text —
  then `:badge` (a status), `:actions` and the close button when
  `close_event` is set. `mode` ("Editing", "Add task") is said to screen
  readers and in the title's tooltip only; the title already says it.
  """
  attr(:id, :string, required: true)
  attr(:title_id, :string, default: nil)
  attr(:title, :string, required: true)
  attr(:mode, :string, default: nil)

  attr(:untitled, :string,
    default: nil,
    doc: "shown, muted, while the name is empty (default: \"Untitled\")"
  )

  attr(:close_event, :string, default: nil)

  attr(:close_confirm, :any,
    default: nil,
    doc:
      "truthy while something is unsaved: the ✕ asks first, in the page's own " <>
        "dialog (`ConfirmAction.close/2` — the page allows `close_event` in its " <>
        "`request_confirm`), never the browser's box"
  )

  attr(:close_label, :string, default: nil)

  attr(:show_title, :boolean,
    default: true,
    doc:
      "false on a full page, whose breadcrumb already names it (Max, 2026-11-25): " <>
        "the title stays for screen readers only"
  )

  slot(:context)
  slot(:actions)
  slot(:badge)

  def form_header(assigns) do
    assigns = assign(assigns, :untitled?, String.trim(assigns.title || "") == "")

    ~H"""
    <%!-- Without its own ✕ the header sits in a popup whose ✕ is pinned at
         the top right: leave it that room. --%>
    <header
      id={@id}
      data-pkp-frame-head
      class={["flex items-center gap-2 min-w-0 shrink-0", !@close_event && "pr-8"]}
    >
      {render_slot(@context)}
      <h2
        id={@title_id || "#{@id}-title"}
        title={@mode}
        class={[
          "flex-1 min-w-0 text-lg font-semibold leading-tight break-words",
          @untitled? && "text-base-content/40 italic font-normal",
          !@show_title && "sr-only"
        ]}
      >
        <span :if={@mode} class="sr-only">{@mode}:</span>
        {if @untitled?, do: @untitled || gettext("Untitled"), else: @title}
      </h2>
      <span :if={!@show_title} class="flex-1"></span>
      {render_slot(@badge)}
      {render_slot(@actions)}
      <button
        :if={@close_event}
        type="button"
        {ConfirmAction.close(@close_event, @close_confirm not in [nil, false])}
        class="btn btn-ghost btn-sm btn-square shrink-0"
        aria-label={@close_label || gettext("Close")}
      >
        <.icon name="hero-x-mark" class="w-5 h-5" />
      </button>
    </header>
    """
  end

  @doc """
  Which zone the form's times are in (Max, 2026-11-25): the viewer's own —
  their profile's, else their browser's (the `PkpZone` hook on this line
  reports it once; the form hands it to `L10n.use_browser_zone/2`). `zone`
  is the form's `@viewer_zone` assign, passed so the line redraws when the
  browser's zone arrives.

  Said plainly (Max, 2026-11-25: "Times are in (UTC+02:00) Europe/Tallinn ·
  the site uses UTC+00:00" did not say what he was seeing or what would be
  saved; wording settled with codex and zai): the zone by its city and
  current offset, and that everyone else sees the same moment in their own
  time. The site's default zone is left out — it only applies to someone
  with no zone at all, and naming it read as "this will be saved in UTC".
  """
  attr(:id, :string, required: true)
  attr(:zone, :string, default: nil)
  attr(:class, :any, default: nil)

  def zone_note(assigns) do
    assigns =
      assign(
        assigns,
        :zone_label,
        zone_display(assigns.zone || L10n.viewer_zone() || L10n.site_zone())
      )

    ~H"""
    <p id={@id} phx-hook="PkpZone" class={["flex flex-wrap items-center gap-1 text-xs text-base-content/60", @class]}>
      <.icon name="hero-globe-alt" class="w-3.5 h-3.5 shrink-0" />
      <span>
        {gettext("You see and enter times in %{zone}; others see them in their own time.",
          zone: @zone_label
        )}
      </span>
    </p>
    """
  end

  @doc false
  # "Tallinn time (UTC+2)" for a named zone, "UTC+2" for a bare offset, the
  # offset in effect now (it follows summer time).
  @spec zone_display(String.t() | nil) :: String.t()
  def zone_display(zone) do
    offset = utc_offset_label(safe_offset(zone))

    case zone_city(zone) do
      nil -> offset
      city -> gettext("%{city} time (%{offset})", city: city, offset: offset)
    end
  end

  defp safe_offset(zone) do
    TimeZone.offset_seconds(zone)
  rescue
    _ -> 0
  end

  defp zone_city(zone) when is_binary(zone) do
    case String.split(zone, "/") do
      [area | [_ | _] = rest] when area not in ["Etc"] ->
        rest |> List.last() |> String.replace("_", " ")

      _ ->
        nil
    end
  end

  defp zone_city(_), do: nil

  defp utc_offset_label(0), do: "UTC"

  defp utc_offset_label(seconds) when is_integer(seconds) do
    sign = if seconds < 0, do: "−", else: "+"
    abs = abs(seconds)
    hours = div(abs, 3600)
    minutes = div(rem(abs, 3600), 60)

    if minutes == 0,
      do: "UTC#{sign}#{hours}",
      else: "UTC#{sign}#{hours}:#{String.pad_leading(Integer.to_string(minutes), 2, "0")}"
  end

  # ── Tabs ───────────────────────────────────────────────────────────

  # Each pane's icon, the same wherever the pane appears.
  defp pane_icon("task"), do: "hero-clipboard-document-list"
  defp pane_icon("project"), do: "hero-folder"
  defp pane_icon("subproject"), do: "hero-folder"
  defp pane_icon("planning"), do: "hero-calendar-days"
  defp pane_icon("schedule"), do: "hero-calendar-days"
  defp pane_icon("connections"), do: "hero-link"
  defp pane_icon("more"), do: "hero-paper-clip"
  defp pane_icon("settings"), do: "hero-cog-6-tooth"
  defp pane_icon(_), do: nil

  @doc """
  The tab strip of a form's panes: `panes` is `[{id, label}]`, `active` the
  open one, `errors` the panes holding an error (a `MapSet`). Each tab sends
  `event` with `pane`. Nothing is drawn for fewer than two panes. Tab ids
  are `<prefix>-tab-<pane>`, pane ids `<prefix>-pane-<pane>`.

  Tabs never jump (the panel, 2026-10-31): in a drawer (`PopupHost`) the
  form is a column — header, this strip, then the open pane as the one
  scroll area — so the strip sits outside what scrolls, and a switch to a
  shorter tab moves nothing. The `PkpTabScroll` hook takes the newly
  opened pane to its top, and does nothing on any other update.
  """
  attr(:id, :string, required: true)
  attr(:prefix, :string, required: true)
  attr(:panes, :list, required: true)
  attr(:active, :string, required: true)
  attr(:errors, :any, default: MapSet.new())
  attr(:event, :string, default: "set_form_pane")

  def form_tabs(assigns) do
    ~H"""
    <%!-- The module's one tab look, the project page's (core `NavTabs`,
         boxed, an icon each — the boss, 2026-11-02: these read as another
         kind of tab, with more air above and under them). Its background
         runs the full width, as the project page's does (the boss,
         2026-11-03: "complete the line"). --%>
    <div
      :if={match?([_, _ | _], @panes)}
      role="tablist"
      class={NavTabs.tablist_class(:boxed, "shrink-0 w-full overflow-x-auto")}
      id={@id}
      phx-hook="PkpTabScroll"
      data-pkp-tabs
      data-active={@active}
    >
      <button
        :for={{pane, label} <- @panes}
        type="button"
        role="tab"
        id={"#{@prefix}-tab-#{pane}"}
        aria-selected={to_string(@active == pane)}
        aria-controls={"#{@prefix}-pane-#{pane}"}
        phx-click={@event}
        phx-value-pane={pane}
        class={NavTabs.tab_class(@active == pane, "whitespace-nowrap")}
      >
        <.icon :if={pane_icon(pane)} name={pane_icon(pane)} class="w-4 h-4 shrink-0" />
        {label}
        <span
          :if={MapSet.member?(@errors, pane)}
          class="inline-block w-2 h-2 rounded-full bg-error"
          title={gettext("Something here needs fixing")}
          data-pane-error={pane}
        ></span>
      </button>
    </div>
    """
  end

  @doc "One pane of a tabbed form: hidden, never removed, while another is open."
  attr(:prefix, :string, required: true)
  attr(:pane, :string, required: true)
  attr(:active, :string, required: true)
  attr(:class, :any, default: "flex flex-col gap-4")
  slot(:inner_block, required: true)

  def form_pane(assigns) do
    ~H"""
    <section
      id={"#{@prefix}-pane-#{@pane}"}
      role="tabpanel"
      aria-labelledby={"#{@prefix}-tab-#{@pane}"}
      class={[@class, @active != @pane && "hidden"]}
    >
      {render_slot(@inner_block)}
    </section>
    """
  end

  @doc """
  Which pane to show: `wanted` when it is one of `panes`, else the first.
  """
  @spec open_pane([{String.t(), String.t()}], String.t() | nil) :: String.t()
  def open_pane([{first, _} | _] = panes, wanted) do
    if Enum.any?(panes, &(elem(&1, 0) == wanted)), do: wanted, else: first
  end

  def open_pane([], wanted), do: wanted || ""

  @doc """
  The panes holding an error the form shows: `pane_of` maps a field (atom)
  to its pane, `changesets` are the forms' sources. Only a changeset with an
  action shows its errors.
  """
  @spec error_panes([Ecto.Changeset.t() | nil], %{atom() => String.t()}) :: MapSet.t()
  def error_panes(changesets, pane_of) do
    for %Ecto.Changeset{action: action, errors: errors} <- changesets,
        action != nil,
        {field, _} <- errors,
        pane = Map.get(pane_of, field),
        pane != nil,
        into: MapSet.new(),
        do: pane
  end

  # ── The words, per language ───────────────────────────────────────

  attr(:id, :string, required: true)
  slot(:inner_block, required: true)

  @doc """
  The hidden note inside a form that carries its record's version
  (`Helpers.record_version/1`). The `PkpKeepStack` hook shows it when the
  record has changed during a dropped connection, instead of putting the typed
  text back over the newer save. Its second line is for a Save pressed while the
  text was still coming back and not sent.
  """
  def kept_note(assigns) do
    ~H"""
    <div
      id={@id}
      phx-update="ignore"
      data-pkp-kept-note
      hidden
      role="status"
      class="alert alert-warning text-sm py-2"
    >
      <span>
        <span data-pkp-kept-words>{render_slot(@inner_block)}</span>
        <span data-pkp-not-saved hidden>
          {gettext("Nothing has been saved yet: look the form over and save again.")}
        </span>
      </span>
      <button type="button" class="btn btn-sm" data-pkp-apply-kept>
        {gettext("Put my edits back")}
      </button>
    </div>
    """
  end

  @doc """
  The language tabs (the AI translate button in their row) over the
  translatable fields — which go in the inner block, and nothing else:
  the wrapper re-mounts on a language switch. Framed when there is more
  than one language. `:skeleton` mirrors the fields while a switch loads.
  """
  attr(:id, :string, required: true)
  attr(:multilang_enabled, :boolean, required: true)
  attr(:language_tabs, :list, required: true)
  attr(:current_lang, :string, required: true)
  attr(:ai_translate, :any, default: nil)
  slot(:skeleton)
  slot(:inner_block, required: true)

  def words_block(assigns) do
    translated? = assigns.multilang_enabled and match?([_, _ | _], assigns.language_tabs)
    assigns = assign(assigns, :translated?, translated?)

    ~H"""
    <%!-- Tight under the language row (the boss, 2026-11-02: a large gap
         between the languages and the title field); core's switcher keeps
         a margin of its own, taken off here. --%>
    <%!-- `data-pkp-lang`: the open tab, for what is put back after a dropped
         connection (`PkpKeepStack`). --%>
    <div
      id={@id}
      data-pkp-lang={@translated? && @current_lang}
      class={["flex flex-col gap-2", @translated? && "rounded-box border border-base-300 p-3"]}
    >
      <%!-- Keep naming inside the tracked expression. Typing in the fields
           below must not reread language settings on each validation. --%>
      <.ai_multilang_tabs
        :if={@translated?}
        multilang_enabled={@multilang_enabled}
        language_tabs={native_tabs(@language_tabs)}
        current_lang={@current_lang}
        class="[&>div:last-child]:mb-0"
        ai_translate={@ai_translate}
      />
      <.multilang_fields_wrapper
        multilang_enabled={@multilang_enabled}
        current_lang={@current_lang}
        skeleton_class="space-y-2"
        fields_class="flex flex-col gap-3"
      >
        <:skeleton>
          <%= if @skeleton != [] do %>
            {render_slot(@skeleton)}
          <% else %>
            <div class="space-y-2 mb-3">
              <div class="bg-base-content/15 rounded h-4 w-20 animate-pulse"></div>
              <div class="bg-base-content/15 rounded h-10 w-full animate-pulse"></div>
            </div>
            <div class="space-y-2">
              <div class="bg-base-content/15 rounded h-4 w-24 animate-pulse"></div>
              <div class="bg-base-content/15 rounded h-16 w-full animate-pulse"></div>
            </div>
          <% end %>
        </:skeleton>
        {render_slot(@inner_block)}
      </.multilang_fields_wrapper>
    </div>
    """
  end

  @doc """
  The language tabs named in their own languages — "Eesti", "Русский" —
  instead of core's English names ("Estonian", "Russian"), which read as
  English on every page that is not (the walk-through, 2026-10-31).

  Core names them (`Languages.native_display_name/2`, inside the floor
  since 3.12.0): the region is named only beside another variant of the
  language ("English" on a site with one English, "English (United
  States)" beside "English (United Kingdom)"), unless the site's "Always
  show the language region" setting is on. The other tabs are counted
  `alongside`, so two variants on screen keep their regions. A language
  core has no name for keeps the one it came with.
  """
  @spec native_tabs([map()] | nil) :: [map()] | nil
  def native_tabs([_ | _] = tabs) do
    opts = [alongside: tabs, always_show_region: Languages.always_show_region?()]
    Enum.map(tabs, &native_tab(&1, opts))
  rescue
    _ -> tabs
  catch
    :exit, _ -> tabs
  end

  def native_tabs(tabs), do: tabs

  defp native_tab(%{code: code} = tab, opts) when is_binary(code) do
    case Languages.native_display_name(tab, opts) do
      name when is_binary(name) and name != "" -> Map.put(tab, :name, name)
      _ -> tab
    end
  end

  defp native_tab(tab, _opts), do: tab

  # ── Status ─────────────────────────────────────────────────────────

  @doc """
  The status as the list's own coloured badges, one press each — a radio
  group, so the choice posts with the form. `options` is `[{label, value}]`.
  """
  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:value, :string, required: true)
  attr(:options, :list, required: true)
  attr(:label, :string, default: nil)
  # Why the status asked for was not taken (a condition not ticked, a task to close first).
  attr(:error, :string, default: nil)

  def status_choices(assigns) do
    ~H"""
    <fieldset id={@id}>
      <legend class="text-sm font-semibold mb-1.5">{@label || gettext("Status")}</legend>
      <div class="flex flex-wrap gap-1.5">
        <label
          :for={{label, value} <- @options}
          id={"#{@id}-#{value}"}
          class={status_choice_class(value, @value == value)}
        >
          <input type="radio" name={@name} value={value} checked={@value == value} class="sr-only" />
          {label}
        </label>
      </div>
      <p :if={@error} id={"#{@id}-error"} role="alert" class="mt-1.5 text-sm text-error">{@error}</p>
    </fieldset>
    """
  end

  # The chosen one filled, the others outlined in their own colour.
  defp status_choice_class(status, true) do
    [
      "badge badge-lg h-auto py-1.5 px-3 gap-1 cursor-pointer select-none font-semibold",
      "ring-2 ring-base-content/20 focus-within:outline focus-within:outline-2 focus-within:outline-offset-2",
      AssignmentStatusBadge.badge_class(status)
    ]
  end

  defp status_choice_class(status, false) do
    [
      "badge badge-lg badge-outline h-auto py-1.5 px-3 gap-1 cursor-pointer select-none",
      "opacity-80 hover:opacity-100 focus-within:outline focus-within:outline-2 focus-within:outline-offset-2",
      AssignmentStatusBadge.outline_class(status)
    ]
  end
end
