defmodule PhoenixKitProjects.Schemas.AssignmentCheck do
  @moduledoc """
  One condition of a task (chain V31): a line a person ticks, in one of two
  phases — `"start"` ("before it starts") and `"finish"` ("before it is
  closed"). `checked_at` says when it was ticked, `checked_by_uuid` who (a
  person) or `checked_by_key_uuid` which API key; both are plain uuids with
  no foreign key, so the record outlives the person.

  Only task rows hold them (never a sub-project's row), and never more than
  `PhoenixKitProjects.Checks.limit/0` per task. Written only through
  `PhoenixKitProjects.Checks`.

  V32 adds who answers it: `mode` (`"manual"`, `"system"`,
  `"system_or_manual"`), and for the two that the system answers the
  `check_key` of the check the host declares with its `params`.
  `checked_by_system` marks a tick the system put (no person, no key),
  `system_hint` is the code of why the host said "no" (never a text), and
  `system_asked_at` the moment the condition was last taken for a question.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @phases ~w(start finish)
  @modes ~w(manual system system_or_manual)
  @title_max 200
  @key_max 100
  @hint_max 64

  @type t :: %__MODULE__{
          uuid: UUIDv7.t() | nil,
          assignment_uuid: UUIDv7.t() | nil,
          phase: String.t() | nil,
          title: String.t() | nil,
          position: integer() | nil,
          checked_at: DateTime.t() | nil,
          checked_by_uuid: UUIDv7.t() | nil,
          checked_by_key_uuid: UUIDv7.t() | nil,
          mode: String.t() | nil,
          check_key: String.t() | nil,
          params: map() | nil,
          checked_by_system: boolean() | nil,
          system_hint: String.t() | nil,
          system_asked_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "phoenix_kit_project_assignment_checks" do
    field(:assignment_uuid, UUIDv7)
    field(:phase, :string)
    field(:title, :string)
    field(:position, :integer, default: 0)
    field(:checked_at, :utc_datetime)
    field(:checked_by_uuid, UUIDv7)
    field(:checked_by_key_uuid, UUIDv7)
    field(:mode, :string, default: "manual")
    field(:check_key, :string)
    field(:params, :map, default: %{})
    field(:checked_by_system, :boolean, default: false)
    field(:system_hint, :string)
    field(:system_asked_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime)
  end

  @doc "The phases a condition is in: before the task starts, before it is closed."
  @spec phases() :: [String.t()]
  def phases, do: @phases

  @doc "Who can tick a condition: a person, the system, or the system first and a person otherwise."
  @spec modes() :: [String.t()]
  def modes, do: @modes

  @doc "The longest a check's key can be."
  @spec key_max() :: pos_integer()
  def key_max, do: @key_max

  @doc "The longest a hint code can be."
  @spec hint_max() :: pos_integer()
  def hint_max, do: @hint_max

  @doc "The hint code the module writes when the application did not answer."
  @spec host_unavailable() :: String.t()
  def host_unavailable, do: "host_unavailable"

  @doc "The longest a condition's text can be."
  @spec title_max() :: pos_integer()
  def title_max, do: @title_max
end
