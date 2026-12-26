defmodule PhoenixKitProjects.Schemas.Task do
  @moduledoc """
  Reusable task template with title, description, estimated duration,
  and optional default assignee.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Changeset

  alias PhoenixKitProjects.L10n
  # SHADOW schemas (staff-optional seam): projects' own read-only
  # mappings over the core-owned staff tables — see PhoenixKitProjects.People.
  alias PhoenixKitProjects.People.{Department, Person, Team}

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @duration_units ~w(minutes hours days weeks fortnights months years)

  @hours_per_weekdays %{
    "minutes" => 1 / 60,
    "hours" => 1,
    "days" => 8,
    "weeks" => 40,
    "fortnights" => 80,
    "months" => 160,
    "years" => 1920
  }

  @hours_per_calendar %{
    "minutes" => 1 / 60,
    "hours" => 1,
    "days" => 24,
    "weeks" => 168,
    "fortnights" => 336,
    "months" => 720,
    "years" => 8760
  }

  @doc "Converts a duration to hours under a given calendar mode."
  @spec to_hours(number() | nil, String.t() | nil, boolean()) :: number()
  def to_hours(nil, _, _), do: 0
  def to_hours(_, nil, _), do: 0

  def to_hours(n, unit, true = _counts_weekends),
    do: n * Map.get(@hours_per_calendar, unit, 1)

  def to_hours(n, unit, _counts_weekends),
    do: n * Map.get(@hours_per_weekdays, unit, 1)

  @doc "Turns hours made by `to_hours/3` back into days, with the same calendar mode."
  @spec to_days(number(), boolean()) :: float()
  def to_days(hours, true = _counts_weekends), do: hours / @hours_per_calendar["days"]
  def to_days(hours, _counts_weekends), do: hours / @hours_per_weekdays["days"]

  @typedoc """
  JSONB map of secondary-language overrides for translatable fields.
  Same shape as `Project.translations_map` — primary stays in the
  dedicated columns, this map only carries non-primary overrides.
  """
  @type translations_map :: %{optional(String.t()) => %{optional(String.t()) => String.t()}}

  @type t :: %__MODULE__{
          uuid: UUIDv7.t() | nil,
          title: String.t() | nil,
          description: String.t() | nil,
          estimated_duration: integer() | nil,
          estimated_duration_unit: String.t() | nil,
          position: integer() | nil,
          translations: translations_map(),
          ad_hoc: boolean(),
          checks: [%{String.t() => String.t()}],
          default_assigned_team_uuid: UUIDv7.t() | nil,
          default_assigned_team: Team.t() | Ecto.Association.NotLoaded.t() | nil,
          default_assigned_department_uuid: UUIDv7.t() | nil,
          default_assigned_department: Department.t() | Ecto.Association.NotLoaded.t() | nil,
          default_assigned_person_uuid: UUIDv7.t() | nil,
          default_assigned_person: Person.t() | Ecto.Association.NotLoaded.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @translatable_fields ~w(title description)

  schema "phoenix_kit_project_tasks" do
    field(:title, :string)
    field(:description, :string)
    field(:estimated_duration, :integer)
    field(:estimated_duration_unit, :string, default: "hours")
    field(:position, :integer, default: 0)
    field(:translations, :map, default: %{})
    # One-off task (V15): created by a project's quick-add composer, hidden
    # from the library list/pickers/counts by default. See `ad_hoc?/1`.
    field(:ad_hoc, :boolean, default: false)
    # The conditions a task made from this one starts with (V32):
    # `[%{"phase" => "start" | "finish", "title" => text}]`, at most
    # `Checks.limit/0`. Copied onto the new row, never linked to it.
    field(:checks, {:array, :map}, default: [])

    belongs_to(:default_assigned_team, Team,
      foreign_key: :default_assigned_team_uuid,
      references: :uuid
    )

    belongs_to(:default_assigned_department, Department,
      foreign_key: :default_assigned_department_uuid,
      references: :uuid
    )

    belongs_to(:default_assigned_person, Person,
      foreign_key: :default_assigned_person_uuid,
      references: :uuid
    )

    # Who a task from the library starts with (V30): any number of people,
    # teams and departments. The three `default_assigned_*` columns above
    # mirror them while there is exactly one. Read through
    # `AssigneeSet.keys/1`.
    has_many(:assignee_links, PhoenixKitProjects.Schemas.TaskDefaultAssignee,
      foreign_key: :task_uuid,
      preload_order: [asc: :position, asc: :inserted_at]
    )

    # The set a changeset writes (`"assignees"`), as `[{kind, uuid}]`.
    field(:assignee_keys, :any, virtual: true)

    timestamps(type: :utc_datetime)
  end

  @required ~w(title)a
  @optional ~w(description estimated_duration estimated_duration_unit position translations
               default_assigned_team_uuid default_assigned_department_uuid
               default_assigned_person_uuid ad_hoc checks)a

  @doc """
  The changeset of a task.

  `opts`: `:system_rights?` — whether the caller may make, change or remove
  a default condition that the system answers (what
  `PhoenixKitProjects.Authz.settings?/1` says of the person). **Without it,
  `false`**: the list of `checks` is let through only if what the system
  answers in it is what the task already has (`Checks.normalize_defaults/2`).
  The paths that copy another task's already-checked list pass `true`.
  """
  @spec changeset(t(), map(), keyword()) :: Ecto.Changeset.t()
  def changeset(task, attrs, opts \\ []) do
    task
    |> cast(attrs, @required ++ @optional)
    |> PhoenixKitProjects.AssigneeSet.put_changeset(attrs, :task)
    |> validate_required(@required)
    |> validate_length(:title, min: 1, max: 500)
    |> PhoenixKitProjects.RefText.expand_on_write([:description])
    # Pictures kept by file, served per viewer (`InlineImages`).
    |> PhoenixKitProjects.InlineImages.put_refs()
    |> validate_number(:estimated_duration, greater_than: 0, less_than: 2_147_483_648)
    |> validate_inclusion(:estimated_duration_unit, @duration_units)
    |> validate_translations_shape()
    |> validate_checks(opts)
    |> validate_single_default_assignee()
    |> check_constraint(:default_assigned_team_uuid,
      name: :phoenix_kit_project_tasks_single_default_assignee,
      message: gettext("only one default assignee (team, department, or person) allowed")
    )
    |> PhoenixKitProjects.AssigneeSet.write_changeset(:task)
  end

  # The defaults are stored as `%{"phase", "title"}` — and, for a condition
  # the system answers, its `"mode"`, `"check_key"` and `"params"`. A blank
  # value from a form (a change to `nil`) is "none": the column is NOT NULL.
  defp validate_checks(changeset, opts) do
    case Map.fetch(changeset.changes, :checks) do
      :error ->
        changeset

      {:ok, list} ->
        # No list at all is the empty one — and taking the defaults out is
        # judged like any other change of them.
        list = list || []

        case PhoenixKitProjects.Checks.normalize_defaults(list,
               system_rights?: Keyword.get(opts, :system_rights?, false),
               stored: changeset.data.checks
             ) do
          {:ok, normalized} ->
            put_change(changeset, :checks, normalized)

          # The list a form was opened on is not the one the task has now.
          {:error, :system_rights} ->
            add_error(changeset, :checks, PhoenixKitProjects.Checks.error_message(:changed))

          {:error, reason} ->
            add_error(changeset, :checks, PhoenixKitProjects.Checks.error_message(reason))
        end
    end
  end

  # Shape guard for the `translations` JSONB. See `Project` for the
  # rationale; the contract lives on `L10n.valid_translations_shape?/1`.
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

  # Mirrors the DB-level CHECK constraint on the default-assignee triple
  # so changesets fail fast with a friendly message.
  defp validate_single_default_assignee(changeset) do
    set =
      Enum.count(
        [
          :default_assigned_team_uuid,
          :default_assigned_department_uuid,
          :default_assigned_person_uuid
        ],
        &(get_field(changeset, &1) != nil)
      )

    if set > 1 do
      add_error(
        changeset,
        :default_assigned_team_uuid,
        gettext("only one default assignee (team, department, or person) allowed")
      )
    else
      changeset
    end
  end

  @spec duration_units() :: [String.t()]
  def duration_units, do: @duration_units

  @doc "DB-column field names that participate in the `translations` JSONB."
  @spec translatable_fields() :: [String.t()]
  def translatable_fields, do: @translatable_fields

  @doc """
  Returns the task's title in the requested language, falling back to
  the primary `title` column when the language has no override (or the
  override is empty/nil).
  """
  @spec localized_title(t(), String.t() | nil) :: String.t() | nil
  def localized_title(%__MODULE__{} = t, lang), do: localized_field(t, "title", lang)

  @doc "Same fallback semantics as `localized_title/2` — for `description`."
  @spec localized_description(t(), String.t() | nil) :: String.t() | nil
  def localized_description(%__MODULE__{} = t, lang), do: localized_field(t, "description", lang)

  defp localized_field(t, field, lang) do
    primary = Map.get(t, String.to_existing_atom(field))

    case lookup_translation(t.translations, lang, field) do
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

  @spec format_duration(integer() | nil, String.t() | nil) :: String.t()
  def format_duration(nil, _), do: "—"
  def format_duration(_, nil), do: "—"

  def format_duration(n, unit) when is_integer(n) do
    case unit do
      "minutes" -> ngettext("%{count} min", "%{count} mins", n)
      "hours" -> ngettext("%{count} hr", "%{count} hrs", n)
      "days" -> ngettext("%{count} d", "%{count} ds", n)
      "weeks" -> ngettext("%{count} wk", "%{count} wks", n)
      "fortnights" -> ngettext("%{count} fortnight", "%{count} fortnights", n)
      "months" -> ngettext("%{count} mo", "%{count} mos", n)
      "years" -> ngettext("%{count} yr", "%{count} yrs", n)
      _other -> "#{n} #{unit}"
    end
  end
end
