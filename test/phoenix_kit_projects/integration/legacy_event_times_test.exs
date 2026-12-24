defmodule PhoenixKitProjects.Integration.LegacyEventTimesTest do
  @moduledoc """
  The one-off shift of timed events typed before the time-zone fix
  (`LegacyEventTimes`, `mix phoenix_kit_projects.shift_legacy_event_times`):
  which rows it moves, by how much, and that it runs once.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKitProjects.{LegacyEventTimes, ProjectEvents}
  alias PhoenixKitProjects.Schemas.ProjectEvent
  alias PhoenixKitProjects.Test.Repo

  @before ~U[2026-10-25 02:00:00Z]

  setup do
    {:ok, project: fixture_project()}
  end

  # An event as it sits in the database: created at `inserted`, last changed at
  # `updated` (defaults: `inserted`).
  defp event!(project, attrs, inserted, updated \\ nil) do
    {:ok, e} = ProjectEvents.create(project, Map.put_new(attrs, :title, "E"))

    e
    |> Ecto.Changeset.change(inserted_at: inserted, updated_at: updated || inserted)
    |> Repo.update!()
  end

  test "moves timed events typed before the fix to the wall time meant, DST per row",
       %{project: project} do
    # 14:00 typed in Tallinn in summer (UTC+3) and in winter (UTC+2).
    summer =
      event!(
        project,
        %{all_day: false, starts_at: ~U[2026-08-10 14:00:00Z], ends_at: ~U[2026-08-10 15:30:00Z]},
        ~U[2026-08-01 10:00:00Z]
      )

    winter =
      event!(
        project,
        %{all_day: false, starts_at: ~U[2026-12-01 14:00:00Z]},
        ~U[2026-10-20 10:00:00Z]
      )

    all_day =
      event!(
        project,
        %{all_day: true, starts_at: ~U[2026-08-10 00:00:00Z]},
        ~U[2026-08-01 10:00:00Z]
      )

    after_fix =
      event!(
        project,
        %{all_day: false, starts_at: ~U[2026-11-02 11:00:00Z]},
        ~U[2026-10-26 10:00:00Z]
      )

    edited =
      event!(
        project,
        %{all_day: false, starts_at: ~U[2026-09-01 09:00:00Z]},
        ~U[2026-08-01 10:00:00Z],
        ~U[2026-11-01 10:00:00Z]
      )

    assert {:ok, plan} = LegacyEventTimes.plan(tz: "Europe/Tallinn", before: @before)

    assert plan.move |> Enum.map(& &1.event.uuid) |> Enum.sort() ==
             Enum.sort([summer.uuid, winter.uuid])

    assert Enum.map(plan.changed_since, & &1.uuid) == [edited.uuid]
    # A dry run changes nothing.
    assert Repo.get!(ProjectEvent, summer.uuid).starts_at == ~U[2026-08-10 14:00:00Z]

    assert {:ok, %{moved: 2}} =
             LegacyEventTimes.apply_shift(tz: "Europe/Tallinn", before: @before)

    s = Repo.get!(ProjectEvent, summer.uuid)
    assert s.starts_at == ~U[2026-08-10 11:00:00Z]
    assert s.ends_at == ~U[2026-08-10 12:30:00Z]
    assert Repo.get!(ProjectEvent, winter.uuid).starts_at == ~U[2026-12-01 12:00:00Z]
    assert Repo.get!(ProjectEvent, all_day.uuid).starts_at == ~U[2026-08-10 00:00:00Z]
    assert Repo.get!(ProjectEvent, after_fix.uuid).starts_at == ~U[2026-11-02 11:00:00Z]
    assert Repo.get!(ProjectEvent, edited.uuid).starts_at == ~U[2026-09-01 09:00:00Z]

    assert %{"count" => 2, "tz" => "Europe/Tallinn"} = LegacyEventTimes.last_run()
  end

  test "runs once: a second apply refuses, and even forced finds nothing", %{project: project} do
    e =
      event!(
        project,
        %{all_day: false, starts_at: ~U[2026-08-10 14:00:00Z]},
        ~U[2026-08-01 10:00:00Z]
      )

    assert {:ok, %{moved: 1}} =
             LegacyEventTimes.apply_shift(tz: "Europe/Tallinn", before: @before)

    assert {:error, :already_ran, %{"count" => 1}} =
             LegacyEventTimes.apply_shift(tz: "Europe/Tallinn", before: @before)

    assert {:ok, %{moved: 0}} =
             LegacyEventTimes.apply_shift(tz: "Europe/Tallinn", before: @before, force: true)

    assert Repo.get!(ProjectEvent, e.uuid).starts_at == ~U[2026-08-10 11:00:00Z]
  end

  test "an excepted event is left alone", %{project: project} do
    e =
      event!(
        project,
        %{all_day: false, starts_at: ~U[2026-08-10 14:00:00Z]},
        ~U[2026-08-01 10:00:00Z]
      )

    assert {:ok, %{moved: 0}} =
             LegacyEventTimes.apply_shift(
               tz: "Europe/Tallinn",
               before: @before,
               except: [String.upcase(e.uuid)]
             )

    assert Repo.get!(ProjectEvent, e.uuid).starts_at == ~U[2026-08-10 14:00:00Z]

    # A forced run later, the exception not repeated: still spared, and its
    # preview says so.
    assert {:ok, %{move: []}} =
             LegacyEventTimes.plan(tz: "Europe/Tallinn", before: @before, force: true)

    assert {:ok, %{moved: 0}} =
             LegacyEventTimes.apply_shift(tz: "Europe/Tallinn", before: @before, force: true)

    assert Repo.get!(ProjectEvent, e.uuid).starts_at == ~U[2026-08-10 14:00:00Z]
  end

  test "a forced run refuses a later cutoff than the recorded run's", %{project: project} do
    event!(
      project,
      %{all_day: false, starts_at: ~U[2026-08-10 14:00:00Z]},
      ~U[2026-08-01 10:00:00Z]
    )

    assert {:ok, %{moved: 1}} =
             LegacyEventTimes.apply_shift(tz: "Europe/Tallinn", before: @before)

    assert {:error, _} =
             LegacyEventTimes.apply_shift(
               tz: "Europe/Tallinn",
               before: DateTime.add(@before, 86_400),
               force: true
             )

    # And the dry run says so, rather than listing what the apply would refuse.
    assert {:error, "--before is later" <> _} =
             LegacyEventTimes.plan(
               tz: "Europe/Tallinn",
               before: DateTime.add(@before, 86_400),
               force: true
             )
  end

  test "refuses options it cannot use" do
    assert {:error, _} = LegacyEventTimes.plan(tz: "Mars/Olympus", before: @before)

    # Two uuids in one value (`--except "A B"`) are no uuid: nothing would be spared.
    two = Ecto.UUID.generate() <> " " <> Ecto.UUID.generate()

    assert {:error, "--except takes event uuids" <> _} =
             LegacyEventTimes.plan(tz: "Europe/Tallinn", before: @before, except: [two])

    assert {:error, _} = LegacyEventTimes.plan(tz: "Europe/Tallinn", before: nil)

    assert {:error, _} =
             LegacyEventTimes.plan(
               tz: "Europe/Tallinn",
               before: DateTime.add(DateTime.utc_now(), 3600)
             )
  end
end
