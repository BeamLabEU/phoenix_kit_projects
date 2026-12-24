defmodule PhoenixKitProjects.Schedule do
  @moduledoc """
  How a started project stands against its plan: the work left, the forecast
  and whether it is ahead, behind or overdue. What the project page's header
  and its summary strip show.

  Work is added up as `WorkAmount`s, step by step, so the days left and the
  forecast laid out from now are the same days.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKitProjects.{Outline, ScheduleLayout, WorkAmount}
  alias PhoenixKitProjects.Schemas.{Assignment, Project, Task}

  @type t :: %{
          total: WorkAmount.t(),
          remaining: WorkAmount.t(),
          expected_pct: non_neg_integer(),
          actual_pct: non_neg_integer(),
          ahead?: boolean(),
          overdue?: boolean(),
          delta_label: String.t(),
          projected_end: DateTime.t()
        }

  @doc """
  The standing of `project` with its own `rows`, or `nil` when it has not
  started or its rows hold no estimate.

  `opts`:

    * `:blocks` — the summaries of the sub-projects by their row's uuid
      (`Projects.project_summaries/1`): the days of a block come from its own
      steps, not from the total its row carries.
    * `:now` — the moment to judge at.
  """
  @spec of(Project.t(), [Assignment.t()], keyword()) :: t() | nil
  def of(project, rows, opts \\ [])
  def of(%Project{started_at: nil}, _rows, _opts), do: nil

  def of(%Project{} = project, rows, opts) do
    blocks = Keyword.get(opts, :blocks, %{})
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    {total, done} =
      rows
      |> Outline.leaves()
      |> Enum.reduce({WorkAmount.zero(), WorkAmount.zero()}, fn a, {total, done} ->
        amount = amount(a, project, blocks[a.uuid])

        {WorkAmount.add(total, amount),
         WorkAmount.add(done, WorkAmount.scale(amount, share_done(a)))}
      end)

    if total.hours == 0, do: nil, else: build(project, total, done, now)
  end

  defp amount(_a, _project, %{total_hours: hours, total_days: days}),
    do: %{hours: hours, days: days}

  defp amount(a, project, _no_summary), do: ScheduleLayout.assignment_amount(a, project)

  defp share_done(%{status: "done"}), do: 1
  defp share_done(%{track_progress: true, progress_pct: pct}) when pct > 0, do: pct / 100
  defp share_done(_a), do: 0

  defp build(project, total, done, now) do
    # `planned_end_for/2` honors `counts_weekends`: for weekday-only
    # projects weekend days don't consume the work budget. It isn't displayed:
    # the start, the per-row durations and the forecast tell the same story.
    planned_end = Project.planned_end_for(project, total.hours)
    remaining = WorkAmount.less(total, done)
    past_planned_end? = DateTime.compare(now, planned_end) == :gt
    overdue? = past_planned_end? and remaining.hours > 0

    # Cap expected at 100% once calendar time has blown past the
    # planned end. Otherwise a project with all weekends elapsed and a
    # short total can report "0% expected" — which then makes a 0%-done
    # project look "on time" instead of overdue.
    expected_pct =
      if overdue?,
        do: 100.0,
        else:
          min(
            Project.work_hours_between(project, project.started_at, now) / total.hours * 100,
            100
          )

    # Cap defensively: nothing rendered should exceed 100% even if the done
    # work somehow drifts past the total (e.g. task durations edited downward
    # after work was logged).
    actual_pct = min(done.hours / total.hours * 100, 100)
    delta_pct = actual_pct - expected_pct

    # When overdue, report calendar lateness ("1 day overdue") rather
    # than work-hours-equivalent — for a 52-minute task that's 2 days
    # late, "< 1 hour behind" reads as nearly-on-time, which is wrong.
    delta_label =
      if overdue?,
        do: calendar_text(DateTime.diff(now, planned_end, :second)),
        else:
          total |> WorkAmount.scale(abs(delta_pct) / 100) |> WorkAmount.text(weekends?(project))

    %{
      total: total,
      remaining: remaining,
      expected_pct: round(expected_pct),
      actual_pct: round(actual_pct),
      ahead?: delta_pct >= 0 and not overdue?,
      overdue?: overdue?,
      delta_label: delta_label,
      projected_end: projected_end(project, now, remaining)
    }
  end

  defp weekends?(%Project{counts_weekends: counts}), do: counts == true

  # The forecast: when the work left ends if it goes on from now at the
  # planned pace. A completed project ended when it did.
  defp projected_end(%{completed_at: %DateTime{} = at}, _now, _remaining), do: at

  defp projected_end(project, now, %{days: days}),
    do: Project.eta_from(project, now, Task.to_hours(days, "days", weekends?(project))) || now

  defp calendar_text(seconds) do
    hours = seconds / 3600
    days = hours / 24

    cond do
      hours < 1 -> gettext("< 1 hour")
      days < 1 -> ngettext("%{count} hour", "%{count} hours", round(hours))
      days < 2 -> gettext("1 day")
      days < 14 -> WorkAmount.units(round(days), :days)
      days < 60 -> WorkAmount.units(days / 7, :weeks)
      true -> WorkAmount.units(days / 30, :months)
    end
  end
end
