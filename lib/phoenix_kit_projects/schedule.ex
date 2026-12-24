defmodule PhoenixKitProjects.Schedule do
  @moduledoc """
  How a started project stands against its plan: the work left, the forecast
  and its mark (ahead, behind, overdue or none). What the project page's header
  and its summary strip show.

  Work is added up as `WorkAmount`s, step by step, so the days left and the
  forecast laid out from now are the same days.

  Two ways to be behind:

    * where the strict order acts (`Order.routes/1`) the steps go one after
      another, so a step's planned end means something: behind is an open step
      that is past the day it was to end on, or past what a person promised for
      it (`t:ScheduleLayout.span/0`, `due`), by the working time since. A step
      with neither an estimate nor a promise has nothing to miss. Ahead is a
      forecast before the end by the steps' lengths alone, said from a whole day
      on: a promise for later is no head start. The forecast is the end of the
      timeline's last bar and the work left what lies between now and there
      (`ScheduleLayout.route/4`). The plan is the top project's: a sub-project
      is judged by its own steps in it, never by its own start;
    * elsewhere, the share done against the share of the plan's time gone.

  Past its own planned end a project is overdue either way, in a route once a step
  of it is late too; a sub-project of a route is behind then, as its steps are. A
  completed or archived project (or one inside such a project, where the strict
  order acts) has no mark.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKitProjects.{Order, Outline, Projects, ScheduleLayout, WorkAmount}
  alias PhoenixKitProjects.Schemas.{Assignment, Project, Task}

  @type mark :: :ahead | :behind | :overdue | nil

  @typedoc """
  `expected_pct` is nil where the mark does not come from the straight line of
  expected percent.
  """
  @type t :: %{
          total: WorkAmount.t(),
          remaining: WorkAmount.t(),
          expected_pct: non_neg_integer() | nil,
          actual_pct: non_neg_integer(),
          mark: mark(),
          delta: WorkAmount.t(),
          delta_label: String.t() | nil,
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

  Reads whether the strict order acts and, where it does, the steps nested in
  the project (of a sub-project, the whole tree it is part of): a few reads per
  level of the tree, none for a project that has ended or is archived.
  """
  @spec of(Project.t(), [Assignment.t()], keyword()) :: t() | nil
  def of(project, rows, opts \\ [])
  def of(%Project{started_at: nil}, _rows, _opts), do: nil

  def of(%Project{} = project, rows, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    case route(project) do
      nil -> by_percent(project, rows, Keyword.get(opts, :blocks, %{}), now)
      line -> by_steps(project, rows, line, now)
    end
  end

  @doc """
  The projects among `projects` that are part of a started route (its top
  project and the sub-projects in it), as a list shows them:
  `%{project_uuid => %{planned_end, projected_end, late?}}`. When the top
  project's plan ends each, the forecast, and whether it is behind or overdue,
  as `of/3` has it. One that has not started, has ended or holds no estimate is
  absent, as is any other project: those go by their own start.

  The routes and their trees are read once for the whole list.
  """
  @spec in_routes([Project.t()], keyword()) :: %{
          Ecto.UUID.t() => %{
            planned_end: DateTime.t(),
            projected_end: DateTime.t(),
            late?: boolean()
          }
        }
  def in_routes(projects, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    for {uuid, %{} = plan} <- plans(projects, now), into: %{}, do: {uuid, plan}
  end

  # `in_routes/2` with nil for one that holds no estimate.
  defp plans(projects, now) do
    open = for p <- projects, p.started_at, is_nil(p.completed_at), do: p
    routes = open |> Enum.map(& &1.uuid) |> Order.routes()
    in_routes = Enum.filter(open, &routes[&1.uuid])

    trees =
      in_routes
      |> Enum.flat_map(&[List.last(routes[&1.uuid]).uuid, &1.uuid])
      |> Projects.assignments_by_project(preload: [:task, :child_project])

    for project <- in_routes,
        line = routes[project.uuid],
        into: %{} do
      route = ScheduleLayout.route(project, line, trees, now)

      {project.uuid,
       if(Enum.any?(route.steps, &(&1.amount.hours > 0)), do: plan(route, line, now))}
    end
  end

  defp plan(route, line, now) do
    late? = not Enum.any?(line, &ended?/1) and late_by(route.steps, now).hours > 0
    %{planned_end: route.planned_end, projected_end: route.ends, late?: late?}
  end

  @doc """
  Summaries of running projects (`Projects.project_summaries/1`,
  `Projects.project_tree_summaries/1`), those of a route with the `planned_end`
  its plan gives and `:late?`, as `in_routes/2` has them. A route that holds no
  estimate has no mark on its page, so it is not `:late?`. The others go by their
  own start and hours and come back as they were, without `:late?`.
  """
  @spec with_routes([map()], DateTime.t()) :: [map()]
  def with_routes(summaries, now) do
    plans = summaries |> Enum.map(& &1.project) |> plans(now)

    for %{project: %{uuid: uuid}} = summary <- summaries do
      case plans do
        %{^uuid => nil} -> Map.put(summary, :late?, false)
        %{^uuid => plan} -> Map.merge(summary, Map.take(plan, [:planned_end, :late?]))
        _ -> summary
      end
    end
  end

  # The line of projects above one that is a route, for one still to be judged.
  defp route(project) do
    if ended?(project), do: nil, else: Order.routes([project.uuid])[project.uuid]
  end

  defp ended?(project), do: project.completed_at != nil or project.archived_at != nil

  defp by_percent(project, rows, blocks, now) do
    work =
      rows
      |> Outline.leaves()
      |> Enum.map(&{&1, amount(&1, project, blocks[&1.uuid])})
      |> work()

    if work.total.hours > 0 do
      standing = against_plan(project, work, now)
      if ended?(project), do: unmarked(standing), else: standing
    end
  end

  defp by_steps(project, rows, line, now) do
    route = ScheduleLayout.route(project, line, tree(project, rows, line), now)
    work = route.steps |> Enum.map(&{&1.assignment, &1.amount}) |> work()

    if work.total.hours > 0 do
      standing = %{
        against_plan(project, work, now)
        | remaining: route.left,
          projected_end: route.ends
      }

      late = late_by(route.steps, now)
      ahead = work_between(project, route.ends, route.lengths_end)

      cond do
        Enum.any?(line, &ended?/1) ->
          unmarked(standing)

        late.hours > 0 and match?([_top], line) and
            DateTime.compare(now, route.planned_end) == :gt ->
          overdue(standing, route.planned_end, now)

        late.hours > 0 ->
          marked(standing, :behind, late, project)

        ahead.days >= 1 ->
          marked(standing, :ahead, ahead, project)

        true ->
          unmarked(standing)
      end
    end
  end

  # The rows the walk needs: the project's own are at hand.
  defp tree(project, rows, line) do
    above = List.last(line).uuid

    missing =
      if above == project.uuid,
        do: for(%{child_project_uuid: uuid} when is_binary(uuid) <- rows, do: uuid),
        else: [above, project.uuid]

    missing
    |> Projects.assignments_by_project(preload: [:task, :child_project])
    |> Map.put(project.uuid, rows)
  end

  # The longest delay of an open step: the working time since it became late,
  # by the weekend rule of the project it is in.
  defp late_by(steps, now) do
    steps
    |> Enum.filter(& &1.due)
    |> Enum.map(&work_between(&1.project, &1.due, now))
    |> Enum.max_by(& &1.days, fn -> WorkAmount.zero() end)
  end

  defp work_between(project, from, to),
    do: project |> Project.work_hours_between(from, to) |> WorkAmount.of(weekends?(project))

  defp marked(standing, mark, delta, project) do
    %{standing | mark: mark, expected_pct: nil, delta: delta, delta_label: text(delta, project)}
  end

  defp overdue(standing, planned_end, now) do
    label = calendar_text(DateTime.diff(now, planned_end, :second))
    %{standing | mark: :overdue, expected_pct: 100, delta_label: label}
  end

  defp unmarked(standing), do: %{standing | mark: nil, delta_label: nil}

  defp work(amounts) do
    Enum.reduce(amounts, %{total: WorkAmount.zero(), done: WorkAmount.zero()}, fn
      {a, amount}, %{total: total, done: done} ->
        %{
          total: WorkAmount.add(total, amount),
          done: WorkAmount.add(done, WorkAmount.scale(amount, share_done(a)))
        }
    end)
  end

  defp amount(_a, _project, %{total_hours: hours, total_days: days}),
    do: %{hours: hours, days: days}

  defp amount(a, project, _no_summary), do: ScheduleLayout.assignment_amount(a, project)

  defp share_done(%{status: "done"}), do: 1
  defp share_done(%{track_progress: true, progress_pct: pct}) when pct > 0, do: pct / 100
  defp share_done(_a), do: 0

  defp against_plan(project, %{total: total, done: done}, now) do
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

    delta = WorkAmount.scale(total, abs(delta_pct) / 100)

    # When overdue, report calendar lateness ("1 day overdue") rather
    # than work-hours-equivalent — for a 52-minute task that's 2 days
    # late, "< 1 hour behind" reads as nearly-on-time, which is wrong.
    {mark, delta_label} =
      cond do
        overdue? -> {:overdue, calendar_text(DateTime.diff(now, planned_end, :second))}
        delta_pct >= 0 -> {:ahead, text(delta, project)}
        true -> {:behind, text(delta, project)}
      end

    %{
      total: total,
      remaining: remaining,
      expected_pct: round(expected_pct),
      actual_pct: round(actual_pct),
      mark: mark,
      delta: delta,
      delta_label: delta_label,
      projected_end: projected_end(project, now, remaining)
    }
  end

  defp text(amount, project), do: WorkAmount.text(amount, weekends?(project))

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
