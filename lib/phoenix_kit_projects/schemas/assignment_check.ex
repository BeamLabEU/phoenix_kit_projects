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
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @phases ~w(start finish)
  @title_max 200

  @type t :: %__MODULE__{
          uuid: UUIDv7.t() | nil,
          assignment_uuid: UUIDv7.t() | nil,
          phase: String.t() | nil,
          title: String.t() | nil,
          position: integer() | nil,
          checked_at: DateTime.t() | nil,
          checked_by_uuid: UUIDv7.t() | nil,
          checked_by_key_uuid: UUIDv7.t() | nil,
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

    timestamps(type: :utc_datetime)
  end

  @doc "The phases a condition is in: before the task starts, before it is closed."
  @spec phases() :: [String.t()]
  def phases, do: @phases

  @doc "The longest a condition's text can be."
  @spec title_max() :: pos_integer()
  def title_max, do: @title_max
end
