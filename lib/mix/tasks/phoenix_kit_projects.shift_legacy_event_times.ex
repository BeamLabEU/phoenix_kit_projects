defmodule Mix.Tasks.PhoenixKitProjects.ShiftLegacyEventTimes do
  @shortdoc "Moves timed events typed before the time-zone fix to the time meant (one-off)"

  @moduledoc """
  A one-off repair, run by a site's operator on their own database: timed
  project events typed in before the Events tab read times in the viewer's
  zone were stored as if typed in UTC, and now show shifted
  (`PhoenixKitProjects.LegacyEventTimes` says which rows and why).

      mix phoenix_kit_projects.shift_legacy_event_times --tz Europe/Tallinn --before 2026-10-25T02:00:00Z
      mix phoenix_kit_projects.shift_legacy_event_times --tz Europe/Tallinn --before 2026-10-25T02:00:00Z --apply

  Without `--apply` it changes nothing and lists what it would move.

    * `--tz` — the zone the times were typed in (an IANA name).
    * `--before` — when the fix went live on THIS site (an ISO 8601
      instant): events created before it are the candidates.
    * `--except uuid,uuid` (may be repeated) — events to leave as they are (made right, e.g.
      through the CRM's "Plan a meeting" or by hand).
    * `--apply` — do it, in one transaction, and record the run; a second
      `--apply` refuses unless `--force`; a forced run leaves alone every row
      an earlier run moved or was told to spare.

  In a release without Mix: `bin/<app> eval 'PhoenixKitProjects.LegacyEventTimes.plan(tz: "Europe/Tallinn", before: ~U[2026-10-25 02:00:00Z]) |> IO.inspect()'`
  and `….apply_shift(…)` the same way, after starting the app (`Application.ensure_all_started(:<app>)`).
  """

  use Mix.Task

  alias PhoenixKitProjects.LegacyEventTimes

  @switches [tz: :string, before: :string, except: :keep, apply: :boolean, force: :boolean]

  @impl Mix.Task
  def run(argv) do
    {opts, rest, invalid} = OptionParser.parse(argv, strict: @switches)
    if invalid != [], do: Mix.raise("Unknown options: #{inspect(invalid)}")

    # `--except A B` would spare only A: refuse rather than move B.
    if rest != [],
      do: Mix.raise("Unexpected arguments #{inspect(rest)}; separate --except uuids with commas")

    Mix.Task.run("app.start")

    args = [
      tz: opts[:tz],
      before: parse_before(opts[:before]),
      except: opts |> Keyword.get_values(:except) |> Enum.flat_map(&split/1),
      force: opts[:force] == true
    ]

    if opts[:apply], do: apply_run(args), else: dry_run(args)
  end

  defp dry_run(args) do
    case LegacyEventTimes.plan(args) do
      {:ok, plan} ->
        print(plan)

        if record = LegacyEventTimes.last_run() do
          Mix.shell().info("\nNote: a run was already recorded: #{inspect(record)}")
        end

        Mix.shell().info("\nDry run: nothing changed. Add --apply to move the events listed.")

      {:error, message} ->
        Mix.raise(message)
    end
  end

  defp apply_run(args) do
    case LegacyEventTimes.apply_shift(args) do
      {:ok, plan} ->
        print(plan)
        Mix.shell().info("\nMoved #{plan.moved} event(s); the run is recorded.")

      {:error, :already_ran, record} ->
        Mix.raise("Already ran (#{inspect(record)}). Pass --force to run again.")

      {:error, reason} when is_binary(reason) ->
        Mix.raise(reason)

      {:error, reason} ->
        Mix.raise("Nothing changed: #{inspect(reason)}")
    end
  end

  defp print(plan) do
    shell = Mix.shell()
    shell.info("Zone #{plan.tz}; events created before #{DateTime.to_iso8601(plan.before)}.")
    shell.info("\nTo move (#{length(plan.move)}):")

    Enum.each(plan.move, fn row ->
      e = row.event

      shell.info(
        "  #{e.uuid}  #{inspect(e.title)}  #{span(e.starts_at, e.ends_at)}  ->  " <>
          span(row.starts_at, row.ends_at)
      )
    end)

    if plan.changed_since != [] do
      shell.info(
        "\nChanged since, left alone — check these by hand (#{length(plan.changed_since)}):"
      )

      Enum.each(plan.changed_since, fn e ->
        shell.info("  #{e.uuid}  #{inspect(e.title)}  #{span(e.starts_at, e.ends_at)}")
      end)
    end

    print_rest(plan)
  end

  defp print_rest(plan) do
    print_unknown(plan)
    print_unresolved(plan)
  end

  defp print_unknown(%{except_unknown: [_ | _] = uuids}) do
    Mix.shell().info(
      "\nWarning: --except names no timed event created before the cutoff (#{length(uuids)}); " <>
        "check for a typo, the event meant is NOT spared:"
    )

    Enum.each(uuids, &Mix.shell().info("  #{&1}"))
  end

  defp print_unknown(_plan), do: :ok

  defp print_unresolved(%{unresolved: []}), do: :ok

  defp print_unresolved(%{unresolved: events}) do
    Mix.shell().info("\nThe zone cannot read their clock, left alone (#{length(events)}):")

    Enum.each(events, fn e ->
      Mix.shell().info("  #{e.uuid}  #{inspect(e.title)}  #{span(e.starts_at, e.ends_at)}")
    end)
  end

  defp span(starts_at, nil), do: "#{DateTime.to_iso8601(starts_at)}"

  defp span(starts_at, ends_at),
    do: "#{DateTime.to_iso8601(starts_at)}..#{DateTime.to_iso8601(ends_at)}"

  defp parse_before(nil), do: nil

  defp parse_before(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> Mix.raise("--before must be an ISO 8601 instant such as 2026-10-25T02:00:00Z")
    end
  end

  defp split(csv), do: String.split(csv, ~r/[\s,]+/, trim: true)
end
