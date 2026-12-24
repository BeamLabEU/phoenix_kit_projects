defmodule PhoenixKitProjects.LegacyEventTimes do
  @moduledoc """
  A one-off repair for timed events typed in before the Events tab read
  times in the viewer's zone.

  Until that change (released in 0.32.0) the tab stored a typed `14:00` as
  14:00 UTC; since then it stores the instant the viewer meant, and reads
  stored times back in the viewer's zone — so an event typed before it shows
  shifted by the offset (+2 h / +3 h in Tallinn). Nothing can tell, row by
  row, which zone each person typed in, so this is not a migration that runs
  on every host: a site's operator runs it once, on their own database,
  naming the zone the times were typed in and the moment the change went
  live there (`mix phoenix_kit_projects.shift_legacy_event_times`).

  ## Which rows

  A **timed** event (`all_day = false`; an all-day event's date was and is
  stored as UTC midnight and never moved) **created before** `before` and
  **not changed since** (`updated_at <= before`). An event changed after the
  fix may have been corrected by hand; it is listed apart and never moved.
  Rows named in `except` are left alone too — for events that were made
  right before the fix (the CRM's "Plan a meeting" converted times itself,
  and anything written by hand in a console did too).

  ## What it does

  Each row's stored `starts_at` / `ends_at` is read back as the wall clock
  it was typed as and resolved in `tz` (`PhoenixKit.Utils.TimeZone.from_wall/2`,
  the same rule the tab uses now, daylight saving included per row).
  `apply_shift/1` does it in one transaction with the rows locked, sets their
  `updated_at` (so a second run finds nothing), and records the run in the
  setting `projects_legacy_event_times_shifted`; a second `apply_shift/1`
  refuses while that record exists, unless `force: true`.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.TimeZone
  alias PhoenixKitProjects.Schemas.ProjectEvent

  @setting "projects_legacy_event_times_shifted"

  @typedoc "One event the run would move: what it holds and what it becomes."
  @type row :: %{
          event: ProjectEvent.t(),
          starts_at: DateTime.t(),
          ends_at: DateTime.t() | nil
        }

  @doc "The setting a finished `apply_shift/1` is recorded in."
  @spec setting_key() :: String.t()
  def setting_key, do: @setting

  @doc "What a finished run recorded (`nil` when it never ran)."
  @spec last_run() :: map() | nil
  def last_run do
    Settings.get_json_setting(@setting)
  rescue
    _ -> nil
  end

  @doc """
  What a run would do, changing nothing: `{:ok, %{move: [row], changed_since:
  [event], tz:, before:}}`, or `{:error, reason}` for options it cannot use.

  Options: `:tz` (an IANA zone, required), `:before` (a `DateTime`, required:
  when the fix went live on this site), `:except` (event uuids to leave).
  """
  @spec plan(keyword()) :: {:ok, map()} | {:error, String.t()}
  def plan(opts) do
    with {:ok, tz, before, except} <- options(opts) do
      # A forced run spares what the recorded run moved or spared: so does its preview.
      except =
        case {Keyword.get(opts, :force, false), last_run()} do
          {true, %{} = record} ->
            except ++ recorded(record, "uuids") ++ recorded(record, "except")

          _ ->
            except
        end

      candidates = candidates(before, except)
      {:ok, plan_for(candidates, tz, before, except)}
    end
  end

  @doc """
  Moves the rows `plan/1` lists, in one transaction, and records the run.
  `{:ok, %{moved: count, ...}}`; `{:error, :already_ran, record}` when a run
  was recorded and `force: true` was not given.
  """
  @spec apply_shift(keyword()) :: {:ok, map()} | {:error, term()} | {:error, :already_ran, map()}
  def apply_shift(opts) do
    with {:ok, tz, before, except} <- options(opts) do
      repo = RepoHelper.repo()
      force = Keyword.get(opts, :force, false)

      repo.transaction(fn ->
        # Two runs at once: the second waits here, then finds the record.
        repo.query!("SELECT pg_advisory_xact_lock(hashtext('pkp_legacy_event_times'))")

        except =
          case run_except(force, before, except) do
            {:ok, except} -> except
            {:error, reason} -> repo.rollback(reason)
          end

        plan = before |> candidates(except, lock: true) |> plan_for(tz, before, except)
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        Enum.each(plan.move, fn row ->
          row.event
          |> Ecto.Changeset.change(
            starts_at: row.starts_at,
            ends_at: row.ends_at,
            updated_at: now
          )
          |> repo.update!()
        end)

        record = %{
          "at" => DateTime.to_iso8601(now),
          "tz" => tz,
          "before" => DateTime.to_iso8601(before),
          "count" => length(plan.move),
          "uuids" => Enum.map(plan.move, & &1.event.uuid),
          "except" => except
        }

        case Settings.update_json_setting(@setting, record) do
          {:ok, _} -> Map.put(plan, :moved, length(plan.move))
          {:error, reason} -> repo.rollback(reason)
        end
      end)
      |> case do
        {:error, {:already_ran, record}} -> {:error, :already_ran, record}
        other -> other
      end
    end
  end

  # A forced run leaves what an earlier run moved or spared alone, and
  # refuses a later cutoff, which would reach rows that run left on purpose.
  defp run_except(force, before, except) do
    case {not_ran(force), last_run()} do
      {{:error, :already_ran, record}, _} ->
        {:error, {:already_ran, record}}

      {:ok, %{} = record} ->
        if later_than_recorded?(before, record),
          do: {:error, "--before is later than the recorded run's; use the same one"},
          else: {:ok, except ++ recorded(record, "uuids") ++ recorded(record, "except")}

      {:ok, _} ->
        {:ok, except}
    end
  end

  defp later_than_recorded?(before, %{"before" => recorded}) when is_binary(recorded) do
    case DateTime.from_iso8601(recorded) do
      {:ok, dt, _} -> DateTime.compare(before, dt) == :gt
      _ -> false
    end
  end

  defp later_than_recorded?(_before, _record), do: false

  defp recorded(record, key) do
    case record[key] do
      list when is_list(list) -> Enum.map(list, &String.downcase/1)
      _ -> []
    end
  end

  defp not_ran(true), do: :ok

  defp not_ran(_force) do
    case last_run() do
      nil -> :ok
      record -> {:error, :already_ran, record}
    end
  end

  defp options(opts) do
    tz = Keyword.get(opts, :tz)
    before = Keyword.get(opts, :before)
    except = opts |> Keyword.get(:except, []) |> Enum.map(&String.downcase/1)

    cond do
      not (is_binary(tz) and TimeZone.identifier?(tz)) ->
        {:error, "--tz must be a time zone name such as Europe/Tallinn"}

      not match?(%DateTime{}, before) ->
        {:error, "--before must be an ISO 8601 instant such as 2026-10-25T02:00:00Z"}

      DateTime.compare(before, DateTime.utc_now()) == :gt ->
        {:error, "--before is in the future; it is the moment the fix went live on this site"}

      # A typo, or two uuids glued into one, would spare nothing and move both.
      (bad = Enum.find(except, &(Ecto.UUID.cast(&1) == :error))) != nil ->
        {:error, "--except takes event uuids, separated by commas: #{inspect(bad)} is not one"}

      true ->
        {:ok, tz, before, except}
    end
  end

  # Every timed event created before the fix; split below into the ones to
  # move and the ones changed since (left alone).
  defp candidates(before, except, opts \\ []) do
    query =
      from(e in ProjectEvent,
        where: e.all_day == false and e.inserted_at < ^before,
        order_by: [asc: e.inserted_at]
      )

    query = if opts[:lock], do: lock(query, "FOR UPDATE"), else: query

    query
    |> RepoHelper.repo().all()
    |> Enum.reject(&(String.downcase(&1.uuid) in except))
  end

  defp plan_for(events, tz, before, except) do
    {untouched, changed} =
      Enum.split_with(events, &(DateTime.compare(&1.updated_at, before) != :gt))

    {move, unresolved} =
      untouched |> Enum.map(&row(&1, tz)) |> Enum.split_with(&is_map/1)

    %{
      tz: tz,
      before: before,
      except: except,
      move: move,
      changed_since: changed,
      unresolved: Enum.map(unresolved, fn {:unresolved, e} -> e end)
    }
  end

  # A row whose clock `tz` cannot read is left alone and listed.
  defp row(%ProjectEvent{} = e, tz) do
    with {:ok, starts_at} <- as_typed(e.starts_at, tz),
         {:ok, ends_at} <- as_typed(e.ends_at, tz) do
      %{event: e, starts_at: starts_at, ends_at: ends_at}
    else
      _ -> {:unresolved, e}
    end
  end

  # The stored UTC clock is what was typed; read it as `tz`'s wall clock.
  defp as_typed(nil, _tz), do: {:ok, nil}

  defp as_typed(%DateTime{} = stored, tz) do
    case TimeZone.from_wall(DateTime.to_naive(stored), tz) do
      {:ok, dt} -> {:ok, DateTime.truncate(dt, :second)}
      :error -> :error
    end
  end
end
