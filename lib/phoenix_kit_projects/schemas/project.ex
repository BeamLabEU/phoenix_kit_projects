defmodule PhoenixKitProjects.Schemas.Project do
  @moduledoc """
  A project container. Can start immediately (set up tasks first, then
  mark as started) or be scheduled for a future date.

  ## Soft-hide / archive

  `archived_at` is the soft-hide flag — null = visible, non-null =
  archived. Mirrors the workspace's `trashed_at` convention used by
  publishing posts and core files.

  The legacy `status` string column (V86 / V94) is **kept in the table
  but no longer read or written** by application code. See
  `phoenix_kit_projects/AGENTS.md` for the deprecation note.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Changeset

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitProjects.{L10n, Schemas.Assignment}
  # SHADOW schemas (staff-optional seam): projects' own read-only
  # mappings over the core-owned staff tables — see PhoenixKitProjects.People.
  alias PhoenixKitProjects.People.{Department, Person, Team}

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @start_modes ~w(immediate scheduled)

  @typedoc """
  JSONB map of secondary-language overrides for translatable fields.

  Shape: `%{"es-ES" => %{"name" => "...", "description" => "..."}}`.
  Primary-language values live in the dedicated `name`/`description`
  columns; this map only carries overrides for non-primary languages.
  Missing/empty overrides fall back to the primary value at render time.
  """
  @type translations_map :: %{optional(String.t()) => %{optional(String.t()) => String.t()}}

  @type t :: %__MODULE__{
          uuid: UUIDv7.t() | nil,
          name: String.t() | nil,
          description: String.t() | nil,
          is_template: boolean() | nil,
          counts_weekends: boolean() | nil,
          start_mode: String.t() | nil,
          scheduled_start_date: DateTime.t() | nil,
          started_at: DateTime.t() | nil,
          completed_at: DateTime.t() | nil,
          archived_at: DateTime.t() | nil,
          position: integer() | nil,
          translations: translations_map(),
          status_entity_uuid: UUIDv7.t() | nil,
          current_status_slug: String.t() | nil,
          settings: map(),
          external_id: String.t() | nil,
          external_url: String.t() | nil,
          external_label: String.t() | nil,
          assigned_team_uuid: UUIDv7.t() | nil,
          assigned_team: Team.t() | Ecto.Association.NotLoaded.t() | nil,
          assigned_department_uuid: UUIDv7.t() | nil,
          assigned_department: Department.t() | Ecto.Association.NotLoaded.t() | nil,
          assigned_person_uuid: UUIDv7.t() | nil,
          assigned_person: Person.t() | Ecto.Association.NotLoaded.t() | nil,
          assignments: [Assignment.t()] | Ecto.Association.NotLoaded.t(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @translatable_fields ~w(name description)

  schema "phoenix_kit_projects" do
    field(:name, :string)
    field(:description, :string)
    field(:is_template, :boolean, default: false)
    field(:counts_weekends, :boolean, default: false)
    field(:start_mode, :string, default: "immediate")
    # Promoted from `:date` to `:utc_datetime` in V112 so the form +
    # start-modal can carry hour-and-minute precision. Column name kept
    # `scheduled_start_date` to avoid a churn pass through every call
    # site; treat the trailing "_date" as historical baggage.
    field(:scheduled_start_date, :utc_datetime)
    field(:started_at, :utc_datetime)
    field(:completed_at, :utc_datetime)
    field(:archived_at, :utc_datetime)
    field(:position, :integer, default: 0)
    field(:translations, :map, default: %{})
    # Workflow-status catalog reference (V125). `status_entity_uuid` points
    # at the `phoenix_kit_entities` row this project/template draws statuses
    # from (nil = shared default list). `current_status_slug` is the selected
    # status, addressed by its stable slug so it resolves against the live
    # catalog before start and the cemented local rows after. See
    # `PhoenixKitProjects.Statuses`. `current_status_slug` is server-owned —
    # written only via `current_status_changeset/2`, never the form changeset.
    field(:status_entity_uuid, UUIDv7)
    field(:current_status_slug, :string)
    # Generic per-project preferences (V125). First key:
    # `use_status_translations` (true/false/absent) — the per-project
    # override for displaying translated status titles; absent = inherit
    # the global `projects_use_status_translations` setting. Resolution
    # lives in `PhoenixKitProjects.Statuses`.
    field(:settings, :map, default: %{})
    # Free-form external reference (V125). Ties a project to a record in some
    # external system; holds an id, UUID, or slug. No UI — set programmatically
    # by host apps/integrations. Indexed for lookup; not unique.
    field(:external_id, :string)
    # A link out (V26): where this project belongs elsewhere — the order a
    # host app made it for, a client folder — shown as a button in the
    # project's header on every tab. http(s) only.
    field(:external_url, :string)
    field(:external_label, :string)
    # The short name people use instead of the uuid (`ACME`, chain V22;
    # `PhoenixKitProjects.Refs`). Unique across every key any project has
    # had; the database fills a placeholder when none is given, hence
    # `read_after_writes`.
    field(:key, :string, read_after_writes: true)

    # Polymorphic assignee (V128) — at most one of team/department/person, the
    # same shape `Assignment` uses. A sub-project is a project, so this covers
    # assigning a sub-project too (its assignee lives on the child project row).
    belongs_to(:assigned_team, Team, foreign_key: :assigned_team_uuid, references: :uuid)

    belongs_to(:assigned_department, Department,
      foreign_key: :assigned_department_uuid,
      references: :uuid
    )

    belongs_to(:assigned_person, Person, foreign_key: :assigned_person_uuid, references: :uuid)

    has_many(:assignments, Assignment, foreign_key: :project_uuid, on_delete: :delete_all)

    # The project's assignees (V30): any number of people, teams and
    # departments, all equal, as a task's. The three `assigned_*` columns
    # above mirror them while there is exactly one. Read through
    # `AssigneeSet.keys/1`.
    has_many(:assignee_links, PhoenixKitProjects.Schemas.ProjectAssignee,
      foreign_key: :project_uuid,
      preload_order: [asc: :position, asc: :inserted_at]
    )

    # The set a changeset writes (`"assignees"`), as `[{kind, uuid}]`.
    field(:assignee_keys, :any, virtual: true)

    timestamps(type: :utc_datetime)
  end

  @required ~w(name start_mode)a
  @optional ~w(description is_template counts_weekends scheduled_start_date started_at completed_at archived_at position translations status_entity_uuid settings external_id external_url external_label key assigned_team_uuid assigned_department_uuid assigned_person_uuid)a

  # Clearing the address arrives as nil (Ecto's empty value), which stays nil.
  defp trim_link(url) when is_binary(url), do: String.trim(url)
  defp trim_link(nil), do: nil

  # A link out is a web address, or a path on this site ("/admin/…": a host
  # app's own page, which stays right when the database moves between dev
  # and production). Never a `javascript:` or `data:` one, which would run
  # in the viewer's page, nor `//host`, which leaves the site.
  defp http_url(field, url) do
    cond do
      Routes.local_path?(url) ->
        []

      match?(
        %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "",
        URI.parse(url)
      ) ->
        []

      true ->
        [{field, gettext("must be a web address (https://…) or a path on this site (/…)")}]
    end
  end

  @spec changeset(t(), map(), keyword()) :: Ecto.Changeset.t()
  def changeset(project, attrs, opts \\ []) do
    project
    |> cast(attrs, @required ++ @optional)
    |> PhoenixKitProjects.AssigneeSet.put_changeset(attrs, :project)
    |> validate_required(@required)
    # `counts_weekends` is cast-optional (forms may omit it) but must
    # resolve to a boolean — the schema default of `false` satisfies this
    # on omission; an explicit `nil` in attrs is rejected so the intent
    # stays honest rather than silently coercing.
    |> validate_required([:counts_weekends])
    |> validate_length(:name, min: 1, max: 255)
    |> validate_length(:external_id, max: 255)
    |> update_change(:external_url, &trim_link/1)
    |> validate_length(:external_url, max: 2000)
    |> validate_length(:external_label, max: 120)
    |> validate_change(:external_url, &http_url/2)
    |> validate_key()
    |> PhoenixKitProjects.RefText.expand_on_write([:description])
    # Pictures kept by file, served per viewer (`InlineImages`).
    |> PhoenixKitProjects.InlineImages.put_refs()
    |> validate_inclusion(:start_mode, @start_modes)
    |> validate_translations_shape()
    |> sanitize_settings()
    |> foreign_key_constraint(:status_entity_uuid)
    |> validate_single_assignee()
    |> assoc_constraint(:assigned_team)
    |> assoc_constraint(:assigned_department)
    |> assoc_constraint(:assigned_person)
    |> check_constraint(:assigned_team_uuid,
      name: :phoenix_kit_projects_single_assignee,
      message: single_assignee_message()
    )
    |> maybe_require_date(opts)
    |> PhoenixKitProjects.AssigneeSet.write_changeset(:project)
  end

  # A key is stored upper-cased; a blank one is left for the database to
  # fill (a placeholder) rather than refused, so a form may leave it empty.
  # Both constraint names report the same thing: the registry's is raised by
  # the trigger for a key that is (or was) another project's.
  defp validate_key(changeset) do
    changeset
    |> update_change(:key, &PhoenixKitProjects.Refs.normalize_key/1)
    |> keep_key_when_blank()
    |> no_key_for_a_template()
    |> validate_change(:key, fn :key, key ->
      if is_nil(key) or PhoenixKitProjects.Refs.valid_key?(key) do
        []
      else
        [key: {key_format_message(), [validation: :format]}]
      end
    end)
    |> unique_constraint(:key,
      name: :phoenix_kit_project_keys_pkey,
      message: key_taken_message()
    )
    |> unique_constraint(:key,
      name: :phoenix_kit_projects_key_index,
      message: key_taken_message()
    )
  end

  # A keyed project never loses its key to an emptied field: the database
  # would hand it a placeholder, i.e. rename it behind the editor's back.
  defp keep_key_when_blank(%Ecto.Changeset{data: %{key: current}} = changeset)
       when is_binary(current) do
    case fetch_change(changeset, :key) do
      {:ok, nil} -> delete_change(changeset, :key)
      _ -> changeset
    end
  end

  defp keep_key_when_blank(changeset), do: changeset

  # A template's key is the database's placeholder (`TPL7`), never a chosen
  # one: a key once registered is retired for good, and a template must not
  # take one a project would want. The form shows no key field for one; a
  # posted key is dropped here.
  defp no_key_for_a_template(changeset) do
    if get_field(changeset, :is_template), do: delete_change(changeset, :key), else: changeset
  end

  defp key_format_message do
    gettext(
      "2 to 10 letters and digits, at least one letter, and not a word the address bar already uses (new, tasks, …)."
    )
  end

  defp key_taken_message, do: gettext("This key is, or was, another project's.")

  # The recognised keys in the `settings` JSONB and their value guards.
  # `settings` is cast from the form, so without this a crafted post could
  # mass-assign arbitrary keys/values. We whitelist instead of free-form
  # validating: unknown keys are dropped, so the column only ever holds keys
  # the module actually reads. ADD NEW SETTINGS KEYS HERE.
  # `created_from_template_uuid` is the durable back-link a clone keeps
  # to its source template (stamped by `Projects.clone_template/2`) —
  # it drives the template list's Uses / Last used columns, unlike the
  # activity log which gets pruned past the retention window.
  @settings_keys %{
    "use_status_translations" => &is_boolean/1,
    "created_from_template_uuid" => &is_binary/1,
    # Feature-flag pins (the Features context's storage key). Allowed
    # through the changeset so TEMPLATE CLONING carries them (the
    # creation-panel's Codex find: the whitelist silently killed the
    # carry); per-key validity is enforced at read time (Features.on?
    # ignores non-catalog keys) and by set_flags on the write path.
    "features" => &is_map/1,
    # Who can SEE the project — resolved by Authz.visibility_of/1. Values
    # outside the vocabulary fall back to "private" at read time, so a bad
    # write can only ever be more restrictive.
    "visibility" => &is_binary/1,
    # Per-project "who can do what" floors (Authz.set_overrides/3's
    # storage key). Same reason `features` is here: any changeset that
    # touches settings rebuilds the whole map, so a key missing from this
    # list is silently DELETED — which for authz means a project quietly
    # reverting to fully open, and a template clone losing the floors it
    # was supposed to carry. Values are re-validated at read time
    # (Authz.current_overrides/1 drops anything off-vocabulary).
    "authz" => &is_map/1,
    # How the project ends: "auto" — when its last open row is done (the
    # default); "manual" — never on its own, ongoing work a person ends.
    # Copied onto a sub-project at creation (`Projects.create_subproject/2`).
    "completion" => &__MODULE__.completion_mode?/1,
    # The project's cover picture (a file in its folder), optional and shown
    # nowhere yet (the boss, 2026-10-31: "it's an option").
    "cover_file_uuid" => &is_binary/1,
    # What an AI agent on the API may do here (`agent_policy/1` fills the
    # defaults): take over a task someone else started, reword tasks it
    # did not create, delete tasks, amend its own ledger entries.
    "agents" => &is_map/1,
    # The task list (`PhoenixKitProjects.Web.OutlineList`): `style` —
    # "auto" | "text" | "cards"; `complete_parent` — false keeps a task
    # open when its last subtask is ticked; `row` — %{feature => false}
    # keeps that feature's value off the rows, in the task's form only.
    "outline" => &is_map/1,
    # What the project page's header shows (`header/1` fills the defaults):
    # the link button — when (`show`: auto | always | never; auto hides it
    # in a host page, which is already where it goes), with which icon and
    # how it opens — and the quiet items beside the name, all off unless
    # switched on (the boss, 2026-11-02).
    "header" => &is_map/1
  }

  @header_defaults %{
    "link_show" => "auto",
    "link_icon" => "external",
    "link_target" => "new_tab",
    "ongoing" => false,
    "since" => false,
    "open_tasks" => false
  }
  @header_choices %{
    "link_show" => ~w(auto always never),
    "link_icon" => ~w(external back left none),
    "link_target" => ~w(new_tab here)
  }

  @completion_modes ~w(auto manual)
  @agent_policy_defaults %{
    "take_started_task" => false,
    "edit_foreign_text" => false,
    "delete_tasks" => "none",
    "amend_own_ledger" => true
  }
  @delete_choices ~w(none own any)

  @doc false
  def completion_mode?(v), do: v in @completion_modes

  @doc "The completion modes: `auto` (the last task done ends it) and `manual` (ongoing)."
  @spec completion_modes() :: [String.t()]
  def completion_modes, do: @completion_modes

  @doc """
  The project page header's settings with their defaults filled in:
  `link_show` (auto | always | never), `link_icon` (external | back | left |
  none), `link_target` (new_tab | here), and the booleans `ongoing`,
  `since`, `open_tasks` (all false). An unknown value reads as the default.
  """
  @spec header(t() | map() | nil) :: map()
  def header(%{settings: %{"header" => %{} = stored}}) do
    Map.new(@header_defaults, fn {key, default} ->
      value = Map.get(stored, key)

      cond do
        is_boolean(default) and is_boolean(value) -> {key, value}
        is_boolean(default) -> {key, default}
        value in Map.get(@header_choices, key, []) -> {key, value}
        true -> {key, default}
      end
    end)
  end

  def header(_project), do: @header_defaults

  @doc "The choices of each of `header/1`'s non-boolean keys."
  @spec header_choices() :: map()
  def header_choices, do: @header_choices

  @doc "The file uuid of the project's cover picture, or nil."
  @spec cover_file_uuid(t() | map()) :: String.t() | nil
  def cover_file_uuid(%{settings: %{"cover_file_uuid" => uuid}}) when is_binary(uuid), do: uuid
  def cover_file_uuid(_), do: nil

  @doc ~S|How this project ends — `"auto"` unless its settings say `"manual"`.|
  @spec completion(t() | map() | nil) :: String.t()
  def completion(%{settings: %{"completion" => "manual"}}), do: "manual"
  def completion(_), do: "auto"

  @doc "Whether the project is ongoing work that never completes on its own."
  @spec ongoing?(t() | map() | nil) :: boolean()
  def ongoing?(project), do: completion(project) == "manual"

  @doc "The agent policy with every key present, off-vocabulary values replaced by the default."
  @spec agent_policy(t() | map() | nil) :: %{String.t() => boolean() | String.t()}
  def agent_policy(%{settings: %{"agents" => %{} = stored}}) do
    Map.new(@agent_policy_defaults, fn {key, default} ->
      {key, policy_value(key, Map.get(stored, key), default)}
    end)
  end

  def agent_policy(_), do: @agent_policy_defaults

  @doc "The agent policy's keys and defaults, for a form."
  @spec agent_policy_defaults() :: %{String.t() => boolean() | String.t()}
  def agent_policy_defaults, do: @agent_policy_defaults

  @doc "The choices for `delete_tasks`."
  @spec delete_choices() :: [String.t()]
  def delete_choices, do: @delete_choices

  defp policy_value("delete_tasks", v, default),
    do: if(v in @delete_choices, do: v, else: default)

  defp policy_value(_key, v, _default) when is_boolean(v), do: v
  defp policy_value(_key, "true", _default), do: true
  defp policy_value(_key, "false", _default), do: false
  defp policy_value(_key, _v, default), do: default

  # At most one of team/department/person (mirrors the DB CHECK + the
  # assignments table's validator) so changesets fail fast with a friendly
  # message instead of a raw Postgrex error.
  defp validate_single_assignee(changeset) do
    set =
      Enum.count(
        [:assigned_team_uuid, :assigned_department_uuid, :assigned_person_uuid],
        &(get_field(changeset, &1) != nil)
      )

    if set > 1 do
      add_error(changeset, :assigned_team_uuid, single_assignee_message())
    else
      changeset
    end
  end

  defp single_assignee_message,
    do: gettext("only one of team, department, or person can be assigned")

  @doc """
  Changeset for the server-owned `current_status_slug` only.

  Kept separate from `changeset/3` so a form submission can never
  mass-assign the selected workflow status — it's only ever set through
  `PhoenixKitProjects.Statuses.set_current_status/3`, which validates the
  slug against the project's resolved status list first. `nil` clears it.
  Mirrors `Assignment.status_changeset/2`'s isolation of server-owned
  completion fields.
  """
  @spec current_status_changeset(t(), map()) :: Ecto.Changeset.t()
  def current_status_changeset(project, attrs) do
    project
    |> cast(attrs, [:current_status_slug])
    |> validate_length(:current_status_slug, max: 255)
  end

  @doc """
  Whether status titles should display in the viewer's content locale for
  this project. Defaults to `true` — translations are always captured;
  this flag only gates *display*. Stored under
  `settings["use_status_translations"]` (only an explicit `false` disables).
  """
  @spec status_translation_override(t()) :: boolean() | nil
  def status_translation_override(%__MODULE__{settings: settings}) when is_map(settings) do
    case Map.get(settings, "use_status_translations") do
      v when is_boolean(v) -> v
      _ -> nil
    end
  end

  def status_translation_override(_), do: nil

  # Guards the `translations` JSONB against garbage from programmatic
  # callers (the form layer cleans inputs via
  # `Web.Helpers.merge_translations_attrs/3`, but seeds / migrations /
  # future direct writers don't). The shape contract lives on
  # `L10n.valid_translations_shape?/1` so all three schemas with this
  # column enforce it identically.
  defp validate_translations_shape(changeset) do
    case get_change(changeset, :translations) do
      nil ->
        changeset

      val ->
        if L10n.valid_translations_shape?(val) do
          changeset
        else
          add_error(changeset, :translations, "is not a valid translations map")
        end
    end
  end

  # Drops unknown / wrongly-typed entries from the cast `settings` map so the
  # column never accumulates attacker- or caller-supplied junk. `cast/3`
  # already rejects a non-map `settings` (the field is typed `:map`), so by the
  # time we get a change here it is always a map.
  defp sanitize_settings(changeset) do
    case get_change(changeset, :settings) do
      nil ->
        changeset

      settings ->
        cleaned =
          for {k, v} <- settings,
              guard = @settings_keys[k],
              is_function(guard) and guard.(v),
              into: %{},
              do: {k, v}

        put_change(changeset, :settings, cleaned)
    end
  end

  # `enforce_scheduled_date_required: false` lets the form's `phx-change`
  # validate the rest of the changeset without flagging the just-revealed
  # date field as required before the user has had a chance to fill it.
  # The save path passes the default (true) so submitting without a date
  # still surfaces the inline error.
  defp maybe_require_date(changeset, opts) do
    enforce? = Keyword.get(opts, :enforce_scheduled_date_required, true)

    if enforce? and get_field(changeset, :start_mode) == "scheduled" do
      validate_required(changeset, [:scheduled_start_date],
        message: gettext("required for scheduled projects")
      )
    else
      changeset
    end
  end

  @spec start_modes() :: [String.t()]
  def start_modes, do: @start_modes

  @typedoc """
  Human-meaningful lifecycle state derived from the persisted fields.

  Combines the `archived_at` soft-hide flag, completion timestamps,
  start mode, and the scheduled date into the label that's actually
  meaningful in the UI.
  """
  @type derived_state ::
          :archived
          | :template
          | :completed
          | :ongoing
          | :running
          | :overdue
          | :scheduled
          | :setup

  @doc """
  Lifecycle state for this project, in priority order:

    * `:archived`  — soft-hidden (`archived_at` is set)
    * `:template`  — `is_template: true`
    * `:completed` — `completed_at` is set
    * `:ongoing`   — ongoing work (`ongoing?/1`: it ends only when someone
      ends it) that is not waiting for a scheduled start. It has no setup
      phase and nothing to finish, so it is under way from the day it is
      made, started or not (Max, 2026-10-13: *"there should be a on going
      status for projects that don't really have an end"*)
    * `:running`   — `started_at` is set and not yet completed
    * `:overdue`   — scheduled, the scheduled_start_date has passed, not
      started, and not ongoing work (which is never late)
    * `:scheduled` — scheduled, start date still in the future, not started
    * `:setup`     — immediate start mode, not yet started

  `now` is injected so callers can pin "now" for tests. The
  scheduled-overdue check compares full timestamps, not just dates —
  a project scheduled for today at 09:00 is `:overdue` by 17:00 the
  same day.
  """
  @spec derived_status(t(), DateTime.t()) :: derived_state()
  def derived_status(%__MODULE__{} = p, now \\ DateTime.utc_now()) do
    cond do
      p.archived_at -> :archived
      p.is_template -> :template
      p.completed_at -> :completed
      p.started_at -> if(ongoing?(p), do: :ongoing, else: :running)
      # Ongoing work is never late (the panel, 2026-10-31): a missed
      # scheduled start still reads as scheduled.
      scheduled_overdue?(p, now) and not ongoing?(p) -> :overdue
      p.start_mode == "scheduled" -> :scheduled
      ongoing?(p) -> :ongoing
      true -> :setup
    end
  end

  defp scheduled_overdue?(
         %__MODULE__{start_mode: "scheduled", scheduled_start_date: %DateTime{} = dt},
         %DateTime{} = now
       ),
       do: DateTime.compare(dt, now) == :lt

  defp scheduled_overdue?(_, _), do: false

  @doc """
  Calendar `DateTime` when this project would be done if work consumes
  `total_hours` of estimated work, starting from `started_at`.

  For `counts_weekends: true` projects this is simple calendar add.
  For weekday-only projects (`counts_weekends: false`) weekend days
  contribute zero work hours: the calendar walks forward but only
  weekday hours count toward the budget, scaled at the convention
  `PhoenixKitProjects.Schemas.Task.to_hours/3` uses (8 work hours per
  24-hour weekday). Starting
  on a weekend skips to Monday before any budget is consumed.

  Returns `nil` when the project hasn't started or has no estimated
  work.
  """
  @spec planned_end_for(t(), number()) :: DateTime.t() | nil
  def planned_end_for(%__MODULE__{started_at: nil}, _hours), do: nil
  def planned_end_for(_, hours) when hours <= 0, do: nil

  def planned_end_for(%__MODULE__{started_at: %DateTime{} = start} = project, hours),
    do: eta_from(project, start, hours)

  @doc """
  Calendar end-time for `hours` of work starting from `from`, honoring
  the project's `counts_weekends` rule.

  Sibling of `planned_end_for/2` anchored on an arbitrary datetime
  instead of `started_at`. Used for the "if work continues at planned
  pace from now, ETA is …" projection shown on the project page —
  `eta_from(project, DateTime.utc_now(), remaining_hours)`.

  Returns `nil` when `hours <= 0` (nothing left to schedule).
  """
  @spec eta_from(t(), DateTime.t(), number()) :: DateTime.t() | nil
  def eta_from(_project, _from, hours) when hours <= 0, do: nil

  def eta_from(%__MODULE__{counts_weekends: true}, %DateTime{} = from, hours),
    do: DateTime.add(from, round(hours * 3600), :second)

  def eta_from(%__MODULE__{counts_weekends: false}, %DateTime{} = from, hours),
    do: consume_weekday_budget(from, hours * 1.0)

  # Walks calendar time forward from `current`, treating 24 calendar
  # hours on a weekday as 8 work hours (a 3:1 calendar-to-work ratio).
  # Weekend days advance the calendar without consuming budget.
  defp consume_weekday_budget(current, hours_remaining) when hours_remaining <= 0,
    do: current

  defp consume_weekday_budget(%DateTime{} = current, hours_remaining) do
    if weekday?(DateTime.to_date(current)) do
      seconds_to_eod = seconds_until_end_of_day(current)
      work_hours_today = seconds_to_eod / 3600 / 3.0

      if hours_remaining <= work_hours_today do
        DateTime.add(current, round(hours_remaining * 3.0 * 3600), :second)
      else
        next_day_start = next_calendar_day_start(current)
        consume_weekday_budget(next_day_start, hours_remaining - work_hours_today)
      end
    else
      consume_weekday_budget(next_calendar_day_start(current), hours_remaining)
    end
  end

  @doc """
  `eta_from/3` walked back: when `hours` of work that end at `to` began.
  """
  @spec start_before(t(), DateTime.t(), number()) :: DateTime.t()
  def start_before(_project, %DateTime{} = to, hours) when hours <= 0, do: to

  def start_before(%__MODULE__{counts_weekends: true}, %DateTime{} = to, hours),
    do: DateTime.add(to, -round(hours * 3600), :second)

  def start_before(%__MODULE__{}, %DateTime{} = to, hours),
    do: weekday_start(to, round(hours * 3.0 * 3600))

  defp weekday_start(to, seconds) do
    # The day that ends at `to`: at midnight, the one before.
    last = DateTime.add(to, -1, :second)
    day_start = DateTime.new!(DateTime.to_date(last), ~T[00:00:00.000], to.time_zone)
    held = if weekday?(DateTime.to_date(last)), do: DateTime.diff(to, day_start, :second), else: 0

    if seconds <= held,
      do: DateTime.add(to, -seconds, :second),
      else: weekday_start(day_start, seconds - held)
  end

  @doc """
  The first moment from `at` on that holds working time: `at` itself, or the
  Monday after it when it falls on a weekend that does not count.
  """
  @spec working_moment(t(), DateTime.t()) :: DateTime.t()
  def working_moment(%__MODULE__{counts_weekends: true}, %DateTime{} = at), do: at

  def working_moment(%__MODULE__{} = project, %DateTime{} = at) do
    if weekday?(DateTime.to_date(at)),
      do: at,
      else: working_moment(project, next_calendar_day_start(at))
  end

  @doc """
  When the working day `at` falls on is over: the midnight after it, moved on to
  the Monday when the weekend that follows does not count. A moment exactly at
  midnight belongs to the day before.
  """
  @spec working_day_end(t(), DateTime.t()) :: DateTime.t()
  def working_day_end(%__MODULE__{} = project, %DateTime{} = at) do
    midnight? = Time.compare(DateTime.to_time(at), ~T[00:00:00]) == :eq
    working_moment(project, if(midnight?, do: at, else: next_calendar_day_start(at)))
  end

  @doc """
  The hours of work between two moments, by the project's weekend rule: what
  `eta_from/3` would have to be given to get from `from` to `to`. Zero when
  `to` is not later.
  """
  @spec work_hours_between(t(), DateTime.t(), DateTime.t()) :: number()
  def work_hours_between(%__MODULE__{} = project, %DateTime{} = from, %DateTime{} = to) do
    cond do
      DateTime.compare(from, to) != :lt -> 0
      project.counts_weekends -> DateTime.diff(to, from, :second) / 3600
      true -> weekday_seconds(from, to, 0) / 3600 / 3.0
    end
  end

  defp weekday_seconds(from, to, sum) do
    next = next_calendar_day_start(from)
    until = if DateTime.compare(next, to) == :lt, do: next, else: to

    sum =
      if weekday?(DateTime.to_date(from)),
        do: sum + DateTime.diff(until, from, :second),
        else: sum

    if until == to, do: sum, else: weekday_seconds(next, to, sum)
  end

  defp weekday?(%Date{} = d), do: Date.day_of_week(d) <= 5

  defp seconds_until_end_of_day(%DateTime{} = dt) do
    time = DateTime.to_time(dt)
    86_400 - (time.hour * 3600 + time.minute * 60 + time.second)
  end

  defp next_calendar_day_start(%DateTime{} = dt) do
    next_date = Date.add(DateTime.to_date(dt), 1)
    DateTime.new!(next_date, ~T[00:00:00.000], dt.time_zone)
  end

  @doc """
  The list of fields that participate in `translations` JSONB storage.

  Used by the form layer to drive `merge_translatable_params/4` and by
  reads to know which keys to look up under each language code.
  """
  @spec translatable_fields() :: [String.t()]
  def translatable_fields, do: @translatable_fields

  @doc """
  Returns the project's name in the requested language, falling back to
  the primary `name` column when the language has no override (or the
  override is empty).

  `lang` may be `nil` (e.g. when multilang is disabled) — in that case
  the primary column is returned directly.
  """
  @spec localized_name(t(), String.t() | nil) :: String.t() | nil
  def localized_name(%__MODULE__{} = p, lang), do: localized_field(p, "name", lang)

  @doc """
  Returns the project's description in the requested language, with the
  same primary-fallback semantics as `localized_name/2`.
  """
  @spec localized_description(t(), String.t() | nil) :: String.t() | nil
  def localized_description(%__MODULE__{} = p, lang), do: localized_field(p, "description", lang)

  defp localized_field(p, field, lang) do
    primary = Map.get(p, String.to_existing_atom(field))

    case lookup_translation(p.translations, lang, field) do
      nil -> primary
      "" -> primary
      val -> val
    end
  end

  defp lookup_translation(translations, lang, field)
       when is_map(translations) and is_binary(lang) do
    case L10n.language_entry(translations, lang) do
      %{} = lang_map -> Map.get(lang_map, field)
      _ -> nil
    end
  end

  defp lookup_translation(_translations, _lang, _field), do: nil
end
