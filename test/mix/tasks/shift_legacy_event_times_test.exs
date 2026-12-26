defmodule Mix.Tasks.PhoenixKitProjects.ShiftLegacyEventTimesTest do
  @moduledoc """
  The task's own part of the one-off shift: how it reads its arguments
  (`--except` in every shape, nothing positional) and that it moves nothing
  without `--apply`. The rules are `LegacyEventTimes`' and tested there.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias Mix.Tasks.PhoenixKitProjects.ShiftLegacyEventTimes, as: Task
  alias PhoenixKitProjects.{LegacyEventTimes, ProjectEvents}
  alias PhoenixKitProjects.Schemas.ProjectEvent
  alias PhoenixKitProjects.Test.Repo

  @before "2026-10-25T02:00:00Z"
  @typed ~U[2026-08-10 14:00:00Z]
  @meant ~U[2026-08-10 11:00:00Z]

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)

    project = fixture_project()
    {:ok, project: project, a: event!(project), b: event!(project), c: event!(project)}
  end

  defp event!(project) do
    {:ok, e} = ProjectEvents.create(project, %{title: "E", all_day: false, starts_at: @typed})

    e
    |> Ecto.Changeset.change(
      inserted_at: ~U[2026-08-01 10:00:00Z],
      updated_at: ~U[2026-08-01 10:00:00Z]
    )
    |> Repo.update!()
  end

  defp starts_at(event), do: Repo.get!(ProjectEvent, event.uuid).starts_at
  defp base, do: ["--tz", "Europe/Tallinn", "--before", @before]

  test "without --apply it lists and changes nothing", ctx do
    Task.run(base())

    assert_received {:mix_shell, :info, ["\nTo move (3):"]}
    assert_received {:mix_shell, :info, ["\nDry run: nothing changed." <> _]}
    assert starts_at(ctx.a) == @typed
    assert LegacyEventTimes.last_run() == nil
  end

  test "--apply moves the events and records the run", ctx do
    Task.run(base() ++ ["--apply"])

    assert_received {:mix_shell, :info, ["\nMoved 3 event(s)" <> _]}
    assert starts_at(ctx.a) == @meant
    assert %{"count" => 3} = LegacyEventTimes.last_run()

    assert_raise Mix.Error, ~r/Already ran/, fn -> Task.run(base() ++ ["--apply"]) end
  end

  test "--except takes uuids separated by commas or spaces, and may be repeated", ctx do
    Task.run(base() ++ ["--except", "#{ctx.a.uuid}, #{ctx.b.uuid}", "--apply"])
    assert starts_at(ctx.a) == @typed
    assert starts_at(ctx.b) == @typed
    assert starts_at(ctx.c) == @meant
  end

  test "a repeated --except spares each", ctx do
    Task.run(base() ++ ["--except", ctx.a.uuid, "--except", ctx.b.uuid, "--apply"])
    assert starts_at(ctx.a) == @typed
    assert starts_at(ctx.b) == @typed
    assert starts_at(ctx.c) == @meant
  end

  test "a uuid left outside --except is refused, nothing moved", ctx do
    assert_raise Mix.Error, ~r/Unexpected arguments/, fn ->
      Task.run(base() ++ ["--except", ctx.a.uuid, ctx.b.uuid, "--apply"])
    end

    assert starts_at(ctx.b) == @typed
    assert starts_at(ctx.c) == @typed
  end

  test "a uuid to spare that names no candidate is pointed out", _ctx do
    stranger = Ecto.UUID.generate()
    Task.run(base() ++ ["--except", stranger])

    assert_received {:mix_shell, :info, ["\nWarning: --except names no timed event" <> _]}
    assert_received {:mix_shell, :info, ["  " <> ^stranger]}
  end

  test "an unknown option and a --before that is no instant are refused", ctx do
    assert_raise Mix.Error, ~r/Unknown options/, fn -> Task.run(base() ++ ["--aply"]) end

    assert_raise Mix.Error, ~r/--before must be an ISO 8601 instant/, fn ->
      Task.run(["--tz", "Europe/Tallinn", "--before", "yesterday", "--apply"])
    end

    assert starts_at(ctx.a) == @typed
  end
end
