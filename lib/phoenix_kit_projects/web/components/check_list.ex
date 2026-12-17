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

  alias PhoenixKitProjects.L10n
  alias PhoenixKitProjects.Schemas.AssignmentCheck
  alias PhoenixKitProjects.Web.CheckDraft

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
      aria-controls={"checks-#{@row_uuid}"}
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
      aria-controls={"checks-#{@row_uuid}"}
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
  attr(:class, :any, default: nil)

  def check_blocks(%{checks: []} = assigns), do: ~H""

  def check_blocks(assigns) do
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
          >
            <.tick id={"#{@id}-tick-#{c.uuid}"} check={c} row_uuid={@row_uuid} can_tick?={@can_tick?} />
            <div class="min-w-0 flex-1 py-2.5">
              <span class={["text-sm break-words", c.checked_at && "text-base-content/70"]}>
                {c.title}
              </span>
              <p :if={c.checked_at} id={"#{@id}-who-#{c.uuid}"} class="text-xs text-base-content/60">
                {who_when(c, @names)}
              </p>
            </div>
          </li>
        </ul>
      </section>
    </div>
    """
  end

  # Derived from the list's own id: one task can be drawn by the page, its
  # window and its form at once, and ids must not meet.
  attr(:id, :string, required: true)
  attr(:check, :map, required: true)
  attr(:row_uuid, :string, required: true)
  attr(:can_tick?, :boolean, required: true)

  # The big tick. Pressed, it asks for the opposite of what it shows.
  def tick(assigns) do
    assigns = assign(assigns, ticked?: not is_nil(assigns.check.checked_at))

    ~H"""
    <button
      type="button"
      role="checkbox"
      id={@id}
      aria-checked={to_string(@ticked?)}
      aria-label={@check.title}
      phx-click={if @ticked?, do: "untick_check", else: "tick_check"}
      phx-value-uuid={@row_uuid}
      phx-value-check_uuid={@check.uuid}
      disabled={not @can_tick?}
      class={[
        "btn btn-ghost btn-square size-11 min-h-11 shrink-0 disabled:bg-transparent",
        @ticked? && "text-success"
      ]}
    >
      <.icon
        name={if @ticked?, do: "hero-check-circle-solid", else: "hero-stop"}
        class={if @ticked?, do: "w-7 h-7", else: "w-6 h-6 text-base-content/50"}
      />
    </button>
    """
  end

  defp who_when(c, names) do
    who = Map.get(names, c.checked_by_uuid) || gettext("Someone")
    gettext("%{who}, %{when}", who: who, when: L10n.format_datetime(c.checked_at))
  end

  # ── The form's section ──────────────────────────────────────────────

  attr(:dom, :string, required: true)

  @doc """
  The forms that own the section's boxes (`form=`), drawn **outside** the
  task's form (a form cannot sit in a form): Enter adds a line and never
  saves the task, a typed title reaches the held list as it is typed.
  """
  def checks_forms(assigns) do
    ~H"""
    <form
      id={"checks-titles-#{@dom}"}
      phx-change="check_titles"
      phx-submit="check_titles"
      class="hidden"
    >
    </form>
    <form
      :for={phase <- AssignmentCheck.phases()}
      id={"check-add-form-#{@dom}-#{phase}"}
      phx-submit="check_add"
      class="hidden"
    >
      <input type="hidden" name="phase" value={phase} />
    </form>
    """
  end

  attr(:dom, :string, required: true)
  # `Web.CheckDraft` entries.
  attr(:draft, :list, required: true)
  attr(:names, :map, default: %{})
  # Ticks are pressed on a stored condition of a project's task only.
  attr(:can_tick?, :boolean, default: false)
  # A done task's list is read, not edited.
  attr(:read_only?, :boolean, default: false)
  # Counts new adds, so the add box is empty and keeps the cursor.
  attr(:seq, :integer, default: 0)
  attr(:hint, :string, default: nil)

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
    <fieldset id={"checks-section-#{@dom}"} class="fieldset flex flex-col gap-3">
      <legend class="fieldset-legend">{gettext("Conditions")}</legend>
      <p class="text-xs text-base-content/60 -mt-1">
        {@hint || gettext("What must be ticked before the task starts and before it is closed.")}
      </p>
      <div :for={phase <- AssignmentCheck.phases()} id={"check-lists-#{@dom}-#{phase}"} class="flex flex-col gap-1">
        <h4 class="text-sm font-medium">{phase_title(phase)}</h4>
        <% rows = Enum.filter(@draft, &(&1.phase == phase)) %>
        <ul class="flex flex-col gap-1">
          <li
            :for={{e, i} <- Enum.with_index(rows)}
            id={"check-row-#{@dom}-#{e.key}"}
            class="flex flex-wrap items-center gap-x-1 gap-y-0 sm:flex-nowrap"
          >
            <.tick
              :if={@can_tick? and CheckDraft.tickable?(e)}
              id={"checks-section-#{@dom}-tick-#{e.uuid}"}
              check={%{uuid: e.uuid, title: e.title, checked_at: e.checked_at}}
              row_uuid=""
              can_tick?={true}
            />
            <span
              :if={@can_tick? and e.uuid && not CheckDraft.tickable?(e)}
              id={"check-save-to-tick-#{@dom}-#{e.key}"}
              class="basis-full text-xs text-base-content/60 sm:basis-auto"
            >
              {gettext("Save to tick")}
            </span>
            <input
              type="text"
              id={"check-title-#{@dom}-#{e.key}"}
              name={"titles[#{e.key}]"}
              form={"checks-titles-#{@dom}"}
              value={e.title}
              maxlength={AssignmentCheck.title_max()}
              autocomplete="off"
              aria-label={gettext("Condition")}
              class="input input-sm input-bordered min-h-11 basis-full min-w-0 flex-1 sm:basis-auto"
            />
            <span
              :if={e.checked_at}
              id={"check-who-#{@dom}-#{e.key}"}
              class="basis-full text-xs text-base-content/60 sm:basis-auto"
            >
              {who_when(e, @names)}
            </span>
            <div class="flex items-center justify-end basis-full sm:basis-auto">
              <button
                type="button"
                id={"check-up-#{@dom}-#{e.key}"}
                phx-click="check_move"
                phx-value-key={e.key}
                phx-value-to="up"
                disabled={i == 0}
                class="btn btn-ghost btn-square size-11 min-h-11"
                aria-label={gettext("Move up")}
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
                aria-label={gettext("Move down")}
              >
                <.icon name="hero-arrow-down" class="w-4 h-4" />
              </button>
              <button
                type="button"
                id={"check-other-#{@dom}-#{e.key}"}
                phx-click="check_move"
                phx-value-key={e.key}
                phx-value-to={if phase == "start", do: "finish", else: "start"}
                class="btn btn-ghost btn-square size-11 min-h-11"
                title={other_list(phase)}
                aria-label={other_list(phase)}
              >
                <.icon name="hero-arrows-up-down" class="w-4 h-4" />
              </button>
              <button
                type="button"
                id={"check-remove-#{@dom}-#{e.key}"}
                phx-click="check_remove"
                phx-value-key={e.key}
                class="btn btn-ghost btn-square size-11 min-h-11 hover:text-error"
                aria-label={gettext("Remove")}
              >
                <.icon name="hero-x-mark" class="w-4 h-4" />
              </button>
            </div>
          </li>
        </ul>
        <%!-- Re-keyed after each add: a fresh, empty box that keeps the cursor. --%>
        <div class="join w-full">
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
      </div>
    </fieldset>
    """
  end

  defp other_list("start"), do: gettext("Move to “before it is closed”")
  defp other_list("finish"), do: gettext("Move to “before it starts”")
end
