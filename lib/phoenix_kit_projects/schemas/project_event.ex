defmodule PhoenixKitProjects.Schemas.ProjectEvent do
  @moduledoc """
  One project event (`phoenix_kit_project_events`, chain V6): a dated
  happening that isn't a task — meeting, milestone, review. Stored UTC;
  `all_day` events ignore the time-of-day component and render as month
  bars, timed events as chips with a time prefix. `created_by_uuid` is
  FK-less provenance (house convention). `cancelled_at` (V31) marks an
  event called off: it stays on the calendar, greyed and marked ✕, and out of
  what is coming up; it is set only by `ProjectEvents.cancel/2` and
  `restore/2`, never cast from a form.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @type t :: %__MODULE__{}

  schema "phoenix_kit_project_events" do
    field(:project_uuid, UUIDv7)
    field(:title, :string)
    field(:description, :string)
    field(:starts_at, :utc_datetime)
    field(:ends_at, :utc_datetime)
    field(:all_day, :boolean, default: true)
    field(:location, :string)
    field(:created_by_uuid, UUIDv7)
    field(:cancelled_at, :utc_datetime)

    timestamps(type: :utc_datetime)
  end

  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :project_uuid,
      :title,
      :description,
      :starts_at,
      :ends_at,
      :all_day,
      :location,
      :created_by_uuid
    ])
    |> validate_required([:project_uuid, :title, :starts_at])
    |> update_change(:title, &String.trim/1)
    |> validate_length(:title, min: 1, max: 200)
    |> validate_length(:location, max: 200)
    |> validate_range()
    |> foreign_key_constraint(:project_uuid)
    |> check_constraint(:ends_at, name: :phoenix_kit_project_events_range_check)
  end

  @doc "Whether the event was called off."
  @spec cancelled?(t()) :: boolean()
  def cancelled?(%__MODULE__{cancelled_at: %DateTime{}}), do: true
  def cancelled?(_event), do: false

  @doc """
  The moment the event is over: its end, else its start plus an hour; for an
  all-day event the end of its last day (UTC midnight after it, as all-day
  dates are stored). An all-day event's day ends at a different instant for
  each viewer, so what a viewer is shown asks `over_on?/2` instead.
  """
  @spec over_at(t()) :: DateTime.t()
  def over_at(%__MODULE__{all_day: true} = e) do
    last = DateTime.to_date(e.ends_at || e.starts_at)
    DateTime.new!(Date.add(last, 1), ~T[00:00:00], "Etc/UTC")
  end

  # One with no end runs an hour, as the calendars draw it.
  def over_at(%__MODULE__{ends_at: nil} = e), do: DateTime.add(e.starts_at, 3600)
  def over_at(%__MODULE__{} = e), do: e.ends_at

  @doc """
  Whether the event is over for a viewer whose calendar reads `today` at the
  instant `now`: an all-day event once its last day is behind `today`, a
  timed one once `over_at/1` has passed.
  """
  @spec over_on?(t(), DateTime.t(), Date.t()) :: boolean()
  def over_on?(%__MODULE__{all_day: true} = e, _now, %Date{} = today),
    do: Date.compare(DateTime.to_date(e.ends_at || e.starts_at), today) == :lt

  def over_on?(%__MODULE__{} = e, %DateTime{} = now, _today),
    do: DateTime.compare(over_at(e), now) != :gt

  defp validate_range(changeset) do
    starts_at = get_field(changeset, :starts_at)
    ends_at = get_field(changeset, :ends_at)

    if starts_at && ends_at && DateTime.compare(ends_at, starts_at) == :lt do
      add_error(changeset, :ends_at, "must not be before the start")
    else
      changeset
    end
  end
end
