defmodule PhoenixKitProjects.Web.Components.CheckList do
  @moduledoc """
  A task's conditions (V31) as the screens show them.

    * `check_counter/1` — the small "conditions 1/3" chip of a collapsed row;
    * `check_blocks/1` — the two lists, "before it starts" and "before it is
      closed", each condition with a tick (who ticked it and when beside it);
    * `checks_editor/1` — the form's section: both lists to edit, held in the
      form until it is saved (`Web.CheckDraft`).

  A tick is a button with `role="checkbox"`, not a native checkbox: the server
  decides whether it took, and the box must not say otherwise first. Every
  tap target is 44 px high.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitProjects.Gettext

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKitProjects.{CheckCatalog, Checks, L10n}
  alias PhoenixKitProjects.Schemas.AssignmentCheck

  @doc "`{ticked, all}` of a list of conditions."
  @spec progress([map()]) :: {non_neg_integer(), non_neg_integer()}
  def progress(checks), do: {Enum.count(checks, & &1.checked_at), length(checks)}

  @doc "The heading of a phase."
  @spec phase_title(String.t()) :: String.t()
  def phase_title("start"), do: gettext("Before it starts")
  def phase_title("finish"), do: gettext("Before it is closed")

  # ── The counter ─────────────────────────────────────────────────────

  attr(:id, :string, required: true)
  attr(:row_uuid, :string, required: true)
  # The id of the list it opens (`check_blocks/1`).
  attr(:controls, :string, required: true)
  attr(:checks, :list, default: [])
  attr(:open?, :boolean, default: false)
  # A template's rows tick nothing: only how many there are, not "0 of n".
  attr(:template?, :boolean, default: false)

  def check_counter(%{checks: []} = assigns), do: ~H""

  def check_counter(%{template?: true} = assigns) do
    assigns = assign(assigns, all: length(assigns.checks))

    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="toggle_checks"
      phx-value-uuid={@row_uuid}
      aria-expanded={to_string(@open?)}
      aria-controls={@controls}
      class="badge badge-sm badge-outline gap-1 cursor-pointer max-sm:min-h-11 max-sm:px-3"
    >
      <.icon name="hero-check-circle" class="w-3 h-3" />
      {gettext("conditions: %{count}", count: @all)}
    </button>
    """
  end

  def check_counter(assigns) do
    {done, all} = progress(assigns.checks)
    assigns = assign(assigns, done: done, all: all)

    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="toggle_checks"
      phx-value-uuid={@row_uuid}
      aria-expanded={to_string(@open?)}
      aria-controls={@controls}
      class={[
        "badge badge-sm gap-1 cursor-pointer max-sm:min-h-11 max-sm:px-3",
        if(@done == @all, do: "badge-success badge-outline", else: "badge-outline")
      ]}
      title={gettext("Conditions: %{done} of %{all} ticked", done: @done, all: @all)}
    >
      <.icon name="hero-check-circle" class="w-3 h-3" />
      {gettext("conditions %{done}/%{all}", done: @done, all: @all)}
    </button>
    """
  end

  # ── The two lists with their ticks ──────────────────────────────────

  attr(:id, :string, required: true)
  # The task a tick belongs to: sent with it as `uuid` (the page needs it).
  attr(:row_uuid, :string, required: true)
  attr(:checks, :list, required: true)
  # `%{user_uuid => name}` (`Checks.names/1`).
  attr(:names, :map, default: %{})
  # May this viewer tick; false: the ticks are shown, not pressed.
  attr(:can_tick?, :boolean, default: false)
  # May this viewer take back a tick the system put where its check is off
  # (the settings right): the button is drawn under that tick.
  attr(:can_clear?, :boolean, default: false)
  attr(:class, :any, default: nil)

  def check_blocks(%{checks: []} = assigns), do: ~H""

  def check_blocks(assigns) do
    assigns = assign(assigns, states: states(assigns.checks))

    ~H"""
    <div id={@id} class={["grid gap-3 sm:grid-cols-2", @class]} data-pkp-no-open>
      <section
        :for={phase <- AssignmentCheck.phases()}
        :if={Enum.any?(@checks, &(&1.phase == phase))}
        id={"#{@id}-#{phase}"}
        class="min-w-0"
      >
        <h4 class="text-xs font-semibold uppercase tracking-wide text-base-content/60 mb-1">
          {phase_title(phase)}
        </h4>
        <ul class="flex flex-col">
          <li
            :for={c <- Enum.filter(@checks, &(&1.phase == phase))}
            id={"#{@id}-row-#{c.uuid}"}
            class="flex items-start gap-2 min-h-11"
            data-ticked={to_string(not is_nil(c.checked_at))}
            data-mode={Map.get(c, :mode) || "manual"}
          >
            <% locked? = @can_tick? and not person_may?(c, @states) %>
            <.tick
              id={"#{@id}-tick-#{c.uuid}"}
              check={c}
              row_uuid={@row_uuid}
              can_tick?={@can_tick?}
              locked?={locked?}
            />
            <div class="min-w-0 flex-1 py-2.5">
              <span class={["text-sm break-words", c.checked_at && "text-base-content/70"]}>
                {Checks.shown_title(c)}
              </span>
              <.system_badge :if={system?(c)} id={"#{@id}-system-#{c.uuid}"} mode={c.mode} />
              <p :if={c.checked_at} id={"#{@id}-who-#{c.uuid}"} class="text-xs text-base-content/60">
                {who_when(c, @names)}
              </p>
              <%!-- A `title` is never seen on a phone: the reason is a line. --%>
              <p :if={locked?} id={"#{@id}-locked-#{c.uuid}"} class="text-xs text-base-content/60">
                {Checks.error_message(:system_only)}
              </p>
              <p
                :if={system?(c) and is_nil(c.checked_at) and system_hint(c, @states)}
                id={"#{@id}-hint-#{c.uuid}"}
                class="text-xs text-base-content/60"
              >
                {system_hint(c, @states)}
              </p>
              <button
                :if={@can_clear? and c.checked_by_system and Map.get(@states, c.check_key) in [:disabled, :undeclared]}
                type="button"
                id={"#{@id}-clear-#{c.uuid}"}
                phx-click="clear_system_tick"
                phx-value-uuid={@row_uuid}
                phx-value-check_uuid={c.uuid}
                class="btn btn-ghost btn-xs min-h-11 max-sm:px-3 gap-1"
              >
                <.icon name="hero-arrow-uturn-left" class="w-3.5 h-3.5" />
                {gettext("Take back the system's tick")}
              </button>
            </div>
          </li>
        </ul>
      </section>
    </div>
    """
  end

  # The ⚙ on a condition the system answers.
  attr(:id, :string, required: true)
  attr(:mode, :string, required: true)

  def system_badge(assigns) do
    ~H"""
    <span
      id={@id}
      class="badge badge-ghost badge-sm gap-1 align-middle ml-1"
      title={mode_title(@mode)}
    >
      <.icon name="hero-cog-6-tooth" class="w-3 h-3" />
      {gettext("System")}
    </span>
    """
  end

  defp mode_title("system"), do: gettext("the system")
  defp mode_title(_mode), do: gettext("the system, else a person")

  defp system?(c), do: Map.get(c, :mode) not in [nil, "manual"]

  defp tick_action(c), do: if(c.checked_at, do: :untick, else: :tick)

  # May a person press this condition's box, where its check stands as asked.
  defp person_may?(c, states),
    do: Checks.person_may?(tick_action(c), c, Map.get(states, c.check_key))

  # Where each check of the list stands, asked once per check — a manual
  # condition never touches the catalog.
  defp states(checks) do
    for c <- checks, system?(c), is_binary(c.check_key), into: %{} do
      {c.check_key, CheckCatalog.state(c.check_key)}
    end
  end

  defp system_hint(c, states) do
    CheckCatalog.reason_text(%{
      mode: c.mode,
      check_key: c.check_key,
      check_state: Map.get(states, c.check_key),
      hint_code: Map.get(c, :system_hint)
    })
  end

  # Derived from the list's own id: one task can be drawn by the page, its
  # window and its form at once, and ids must not meet.
  attr(:id, :string, required: true)
  attr(:check, :map, required: true)
  attr(:row_uuid, :string, required: true)
  attr(:can_tick?, :boolean, required: true)
  # The system's: drawn, not pressable (no event at all), and said why.
  attr(:locked?, :boolean, default: false)

  # The big tick. Pressed, it asks for the opposite of what it shows.
  def tick(assigns) do
    assigns = assign(assigns, ticked?: not is_nil(assigns.check.checked_at))

    ~H"""
    <button
      type="button"
      role="checkbox"
      id={@id}
      aria-checked={to_string(@ticked?)}
      aria-label={Checks.shown_title(@check)}
      aria-disabled={@locked? && "true"}
      title={@locked? && Checks.error_message(:system_only)}
      phx-click={if @locked?, do: nil, else: if(@ticked?, do: "untick_check", else: "tick_check")}
      phx-value-uuid={@row_uuid}
      phx-value-check_uuid={@check.uuid}
      disabled={not @can_tick?}
      class={[
        "btn btn-ghost btn-square size-11 min-h-11 shrink-0 disabled:bg-transparent",
        @ticked? && "text-success",
        @locked? && "cursor-not-allowed opacity-60"
      ]}
    >
      <.icon
        name={if @ticked?, do: "hero-check-circle-solid", else: "hero-stop"}
        class={if @ticked?, do: "w-7 h-7", else: "w-6 h-6 text-base-content/50"}
      />
    </button>
    """
  end

  defp who_when(%{checked_by_system: true} = c, _names),
    do: gettext("System, %{when}", when: L10n.format_datetime(c.checked_at))

  defp who_when(c, names) do
    who = Map.get(names, c.checked_by_uuid) || gettext("Someone")
    gettext("%{who}, %{when}", who: who, when: L10n.format_datetime(c.checked_at))
  end

  # ── The form's section ──────────────────────────────────────────────

  attr(:dom, :string, required: true)
  # `Web.CheckDraft` entries: the boxes of the conditions the system answers
  # (`form=` targets) are drawn from them.
  attr(:draft, :list, default: [])
  # The settings right: only then are those boxes there.
  attr(:can_system?, :boolean, default: false)
  # The `conditions` flag: off, there is nothing to add with.
  attr(:can_add?, :boolean, default: true)

  @doc """
  The forms that own the section's boxes (`form=`), drawn **outside** the
  task's form (a form cannot sit in a form): Enter adds a line and never
  saves the task, a typed title reaches the held list as it is typed; the
  mode, the check and each param of a condition the system answers have a
  form each, so a change of one is one event.

  LiveView must not send them again by itself after a dropped connection
  (`phx-auto-recover="ignore"`): they came back as they were, over what
  somebody else had saved meanwhile, and a condition made manual turned into
  the first check of the list. `PkpKeepStack` puts back what the person
  changed (`data-pkp-part`), under the main form's version. `data-pkp-value`
  is the server's value of a box, for the one LiveView leaves as it was typed
  (`PkpCheckBoxes`).
  """
  def checks_forms(assigns) do
    ~H"""
    <form
      id={"checks-titles-#{@dom}"}
      phx-change="check_titles"
      phx-submit="check_titles"
      phx-auto-recover="ignore"
      data-pkp-part="titles"
      class="hidden"
    >
    </form>
    <form
      :for={phase <- AssignmentCheck.phases()}
      :if={@can_add?}
      id={"check-add-form-#{@dom}-#{phase}"}
      phx-submit="check_add"
      class="hidden"
    >
      <input type="hidden" name="phase" value={phase} />
    </form>
    <%= if @can_system? do %>
      <form
        :for={phase <- AssignmentCheck.phases()}
        :if={@can_add?}
        id={"check-add-system-form-#{@dom}-#{phase}"}
        phx-submit="check_add_system"
        class="hidden"
      >
        <input type="hidden" name="phase" value={phase} />
      </form>
      <form
        :for={e <- @draft}
        id={"check-mode-form-#{@dom}-#{slug(e.key)}"}
        phx-change="check_mode"
        phx-auto-recover="ignore"
        data-pkp-part={"mode:#{e.key}"}
        data-pkp-value={e.mode}
        class="hidden"
      >
        <input type="hidden" name="key" value={e.key} />
      </form>
      <%= for e <- @draft, e.mode != "manual" do %>
        <form
          id={"check-pick-form-#{@dom}-#{slug(e.key)}"}
          phx-change="check_pick"
          phx-auto-recover="ignore"
          data-pkp-part={"pick:#{e.key}"}
          data-pkp-value={e.check_key}
          class="hidden"
        >
          <input type="hidden" name="key" value={e.key} />
        </form>
        <form
          :for={p <- declared_params(e)}
          id={"check-param-form-#{@dom}-#{slug(e.key)}-#{slug(p.key)}"}
          phx-change="check_param"
          phx-auto-recover="ignore"
          data-pkp-part={"param:#{e.key}:#{p.key}"}
          class="hidden"
        >
          <input type="hidden" name="key" value={e.key} />
          <input type="hidden" name="param" value={p.key} />
        </form>
      <% end %>
    <% end %>
    """
  end

  defp declared_params(%{check_key: key}) when is_binary(key) do
    case CheckCatalog.describe(key) do
      {:ok, %{params: params}} -> Enum.map(params, &Map.put(&1, :key, to_string(&1.key)))
      :error -> []
    end
  end

  defp declared_params(_entry), do: []

  @doc "A key or param name as part of an element id: `host.paid` is no selector."
  @spec slug(term()) :: String.t()
  def slug(value), do: value |> to_string() |> String.replace(~r/[^A-Za-z0-9_-]/, "_")

  attr(:dom, :string, required: true)
  # `Web.CheckDraft` entries.
  attr(:draft, :list, required: true)
  attr(:names, :map, default: %{})
  # Whether a stored condition's tick is shown (a template's rows have none).
  attr(:ticks?, :boolean, default: false)
  # A done task's list is read, not edited.
  attr(:read_only?, :boolean, default: false)
  # Counts new adds, so the add box is empty and keeps the cursor.
  attr(:seq, :integer, default: 0)
  attr(:hint, :string, default: nil)
  # The settings right: conditions the system answers can be added and changed.
  attr(:can_system?, :boolean, default: false)
  # `[%{key, name}]` — the checks the site has switched on, to pick from.
  attr(:system_checks, :list, default: [])
  # The `conditions` flag: off, the list is kept but takes no new line.
  attr(:can_add?, :boolean, default: true)

  def checks_editor(%{read_only?: true} = assigns) do
    ~H"""
    <fieldset id={"checks-section-#{@dom}"} class="fieldset flex flex-col gap-2">
      <legend class="fieldset-legend">{gettext("Conditions")}</legend>
      <p id={"checks-closed-#{@dom}"} class="text-sm text-base-content/60">
        {gettext("The task is done: its conditions can no longer be changed. Reopen it first.")}
      </p>
      <.check_blocks
        id={"checks-read-#{@dom}"}
        row_uuid=""
        checks={@draft}
        names={@names}
      />
    </fieldset>
    """
  end

  def checks_editor(assigns) do
    ~H"""
    <fieldset
      id={"checks-section-#{@dom}"}
      phx-hook="PkpCheckBoxes"
      class="fieldset flex flex-col gap-3"
    >
      <legend class="fieldset-legend">{gettext("Conditions")}</legend>
      <p class="text-xs text-base-content/60 -mt-1">
        {@hint || gettext("What must be ticked before the task starts and before it is closed.")}
      </p>
      <div
        :for={phase <- AssignmentCheck.phases()}
        :if={@can_add? or Enum.any?(@draft, &(&1.phase == phase))}
        id={"check-lists-#{@dom}-#{phase}"}
        class="flex flex-col gap-1"
      >
        <h4 class="text-sm font-medium">{phase_title(phase)}</h4>
        <% rows = Enum.filter(@draft, &(&1.phase == phase)) %>
        <ul class="flex flex-col gap-1">
          <li
            :for={{e, i} <- Enum.with_index(rows)}
            id={"check-row-#{@dom}-#{e.key}"}
            class="flex flex-wrap items-center gap-x-1 gap-y-0 sm:flex-nowrap"
            data-mode={e.mode}
            data-pkp-loose={is_nil(e.uuid)}
          >
            <.tick
              :if={@ticks? and e.uuid}
              id={"checks-section-#{@dom}-tick-#{e.uuid}"}
              check={e}
              row_uuid=""
              can_tick?={false}
            />
            <%= if e.mode == "manual" do %>
              <input
                type="text"
                id={"check-title-#{@dom}-#{e.key}"}
                name={"titles[#{e.key}]"}
                form={"checks-titles-#{@dom}"}
                value={e.title}
                data-pkp-value={e.title}
                maxlength={AssignmentCheck.title_max()}
                autocomplete="off"
                aria-label={gettext("Condition")}
                class="input input-sm input-bordered min-h-11 basis-full min-w-0 flex-1 sm:basis-auto"
              />
            <% else %>
              <%!-- The text of a condition the system answers is its check's,
                   as the params make it: shown, never typed. --%>
              <div
                id={"check-system-text-#{@dom}-#{e.key}"}
                class="min-w-0 flex-1 basis-full py-2 text-sm break-words sm:basis-auto"
              >
                {Checks.shown_title(e)}
                <.system_badge id={"check-system-badge-#{@dom}-#{e.key}"} mode={e.mode} />
              </div>
            <% end %>
            <span
              :if={e.checked_at}
              id={"check-who-#{@dom}-#{e.key}"}
              class="basis-full text-xs text-base-content/60 sm:basis-auto"
            >
              {who_when(e, @names)}
            </span>
            <div
              :if={e.mode == "manual" or @can_system?}
              class="flex items-center justify-end basis-full sm:basis-auto"
            >
              <button
                type="button"
                id={"check-up-#{@dom}-#{e.key}"}
                phx-click="check_move"
                phx-value-key={e.key}
                phx-value-to="up"
                disabled={i == 0}
                class="btn btn-ghost btn-square size-11 min-h-11"
                aria-label={row_label(:up, e)}
              >
                <.icon name="hero-arrow-up" class="w-4 h-4" />
              </button>
              <button
                type="button"
                id={"check-down-#{@dom}-#{e.key}"}
                phx-click="check_move"
                phx-value-key={e.key}
                phx-value-to="down"
                disabled={i == length(rows) - 1}
                class="btn btn-ghost btn-square size-11 min-h-11"
                aria-label={row_label(:down, e)}
              >
                <.icon name="hero-arrow-down" class="w-4 h-4" />
              </button>
              <button
                type="button"
                id={"check-remove-#{@dom}-#{e.key}"}
                phx-click="check_remove"
                phx-value-key={e.key}
                class="btn btn-ghost btn-square size-11 min-h-11 hover:text-error"
                aria-label={row_label(:remove, e)}
              >
                <.icon name="hero-x-mark" class="w-4 h-4" />
              </button>
            </div>
            <%!-- A manual condition can be handed to the system: only for whoever
                 may, and only where a check is switched on to hand it to. --%>
            <div
              :if={e.mode == "manual" and @can_system? and @system_checks != []}
              id={"check-mode-line-#{@dom}-#{e.key}"}
              class="flex basis-full flex-col gap-2 pb-2 sm:flex-row sm:flex-wrap sm:items-end"
            >
              <.mode_select dom={@dom} entry={e} />
            </div>
            <%!-- Mode, check and params of a condition the system answers: a
                 line of their own (on a phone, one control per line). --%>
            <div
              :if={e.mode != "manual" and @can_system?}
              id={"check-system-fields-#{@dom}-#{e.key}"}
              class="flex basis-full flex-col gap-2 pb-2 sm:flex-row sm:flex-wrap sm:items-end"
            >
              <.mode_select dom={@dom} entry={e} />
              <label class="flex flex-col gap-0.5 text-xs text-base-content/60">
                {gettext("Check")}
                <select
                  id={"check-pick-#{@dom}-#{slug(e.key)}"}
                  name="check_key"
                  form={"check-pick-form-#{@dom}-#{slug(e.key)}"}
                  class="select select-sm select-bordered min-h-11 w-full sm:w-auto"
                >
                  <option
                    :for={opt <- pick_options(@system_checks, e)}
                    value={opt.key}
                    selected={opt.key == e.check_key}
                  >
                    {opt.name}
                  </option>
                </select>
              </label>
              <.param_field :for={p <- declared_params(e)} dom={@dom} entry={e} param={p} />
            </div>
          </li>
        </ul>
        <%!-- Re-keyed after each add: a fresh, empty box that keeps the cursor. --%>
        <div :if={@can_add?} class="join w-full">
          <input
            type="text"
            id={"check-add-#{@dom}-#{phase}-#{@seq}"}
            name="title"
            form={"check-add-form-#{@dom}-#{phase}"}
            maxlength={AssignmentCheck.title_max()}
            autocomplete="off"
            placeholder={gettext("New condition")}
            aria-label={phase_title(phase) <> ": " <> gettext("New condition")}
            class="input input-sm input-bordered join-item min-h-11 w-full"
          />
          <button
            type="submit"
            id={"check-add-button-#{@dom}-#{phase}"}
            form={"check-add-form-#{@dom}-#{phase}"}
            class="btn btn-sm join-item min-h-11 gap-1"
          >
            <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add")}
          </button>
        </div>
        <%!-- A condition the system answers: one of the checks the site has
             switched on. Only for whoever may change the module's settings. --%>
        <div
          :if={@can_add? and @can_system? and @system_checks != []}
          class="flex flex-col gap-1 sm:join sm:w-full"
        >
          <select
            id={"check-add-system-pick-#{@dom}-#{phase}"}
            name="check_key"
            form={"check-add-system-form-#{@dom}-#{phase}"}
            aria-label={gettext("Check")}
            class="select select-sm select-bordered sm:join-item min-h-11 w-full min-w-0"
          >
            <option :for={opt <- @system_checks} value={opt.key}>{opt.name}</option>
          </select>
          <button
            type="submit"
            id={"check-add-system-button-#{@dom}-#{phase}"}
            form={"check-add-system-form-#{@dom}-#{phase}"}
            class="btn btn-sm sm:join-item min-h-11 gap-1 max-sm:w-full"
          >
            <.icon name="hero-cog-6-tooth" class="w-4 h-4" /> {gettext("+ Add a system check")}
          </button>
        </div>
      </div>
    </fieldset>
    """
  end

  attr(:dom, :string, required: true)
  attr(:entry, :map, required: true)

  # Who ticks a condition: the system, the system else a person, or a person.
  defp mode_select(assigns) do
    ~H"""
    <label class="flex flex-col gap-0.5 text-xs text-base-content/60">
      {gettext("Who ticks it")}
      <select
        id={"check-mode-#{@dom}-#{slug(@entry.key)}"}
        name="mode"
        form={"check-mode-form-#{@dom}-#{slug(@entry.key)}"}
        class="select select-sm select-bordered min-h-11 w-full sm:w-auto"
      >
        <option value="system" selected={@entry.mode == "system"}>{gettext("the system")}</option>
        <option value="system_or_manual" selected={@entry.mode == "system_or_manual"}>
          {gettext("the system, else a person")}
        </option>
        <option value="manual" selected={@entry.mode == "manual"}>{gettext("a person")}</option>
      </select>
    </label>
    """
  end

  # The checks to pick from: the ones switched on, and the one the condition
  # has now even where it is off (so the box shows it and a save keeps it).
  defp pick_options(system_checks, %{check_key: key}) do
    if is_nil(key) or Enum.any?(system_checks, &(&1.key == key)),
      do: system_checks,
      else: system_checks ++ [%{key: key, name: key}]
  end

  attr(:dom, :string, required: true)
  attr(:entry, :map, required: true)
  attr(:param, :map, required: true)

  defp param_field(assigns) do
    value = Map.get(assigns.entry.params, assigns.param.key, Map.get(assigns.param, :default))
    id = "check-param-#{assigns.dom}-#{slug(assigns.entry.key)}-#{slug(assigns.param.key)}"

    assigns =
      assign(assigns,
        value: value,
        field_id: id,
        form_id:
          "check-param-form-#{assigns.dom}-#{slug(assigns.entry.key)}-#{slug(assigns.param.key)}"
      )

    ~H"""
    <label class="flex flex-col gap-0.5 text-xs text-base-content/60">
      {Map.get(@param, :label, @param.key)}
      <input
        type="number"
        id={@field_id}
        name="value"
        form={@form_id}
        value={@value}
        data-pkp-value={to_string(@value)}
        min={Map.get(@param, :min)}
        max={Map.get(@param, :max)}
        phx-debounce="400"
        autocomplete="off"
        class="input input-sm input-bordered min-h-11 w-full sm:w-32"
      />
    </label>
    """
  end

  # What a row's button is called for a screen reader: with several conditions
  # the bare words are the same on every row. A row not filled in yet has none.
  defp row_label(what, e) do
    case {what, String.trim(Checks.shown_title(e) || "")} do
      {:up, ""} -> gettext("Move up")
      {:down, ""} -> gettext("Move down")
      {:remove, ""} -> gettext("Remove")
      {:up, name} -> gettext("Move the condition “%{condition}” up", condition: name)
      {:down, name} -> gettext("Move the condition “%{condition}” down", condition: name)
      {:remove, name} -> gettext("Remove the condition “%{condition}”", condition: name)
    end
  end
end
