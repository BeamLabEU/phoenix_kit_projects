defmodule PhoenixKitProjects.ScheduleLayout do
  @moduledoc """
  The shared durations→dates schedule walk behind the project show page's
  Timeline (gantt) and Calendar tabs.

  Flattens a project's assignment tree (sub-project descendants included) and
  lays every item out sequentially from the project's schedule anchor via
  `PhoenixLiveGantt.Layout.sequential/2` — each task starts where the previous
  one ends, honoring the task's effective weekday/weekend rule through
  `Project.eta_from/3`. Both tabs render from this one walk so they can never
  disagree about which dates a task occupies.

  A started project whose steps go one after another (`Order.routes/1`, asked
  for the whole list at once) is laid out from the facts instead: a done step
  lies where it was done, an open one from now on, after the steps before it.
  A sub-project there has the days it has in the walk of the top project above
  it. Its own start is no plan and says nothing about its turn: nothing here
  starts a sub-project when the one above starts, and a host may start them all
  with it (`Projects.start_project/2` on each).

  The walk is hour-precise (`NaiveDateTime` spans in UTC, matching the
  project's stored `started_at`) and zoom/display-independent; consumers decide
  how to render the spans (bars on a date axis, all-day calendar chips, …).
  """

  alias PhoenixKitProjects.{Order, Projects, WorkAmount}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}
  alias PhoenixKitProjects.Schemas.Task, as: TaskSchema

  @typedoc """
  One flattened schedule item: the assignment, its owning project (a
  sub-project descendant belongs to the CHILD project), and its
  linking-assignment parent (`nil` at top level).
  """
  @type item :: %{
          uuid: String.t(),
          assignment: Assignment.t(),
          project: Project.t(),
          parent_uuid: String.t() | nil,
          position: integer() | nil
        }

  @typedoc """
  A scheduled span. `pinned` is there only for a task that carries its own
  dates (`start_date` / `end_date`): the calendar days it occupies,
  inclusive — a consumer drawing whole days in a viewer's timezone uses
  those rather than converting the instants.

  `due` is there only where the layout follows the facts: when a step (a block,
  a task with subtasks: the earliest open one in it) becomes late, nil for one
  that has nothing to miss. That is what a person promised for the step: its
  `deadline`, that moment, else the end of its own dates. Without a promise it is
  the end of the working day its planned end falls on. `end` cannot tell: an open
  step never ends before now.
  """
  @type span :: %{
          required(:start) => NaiveDateTime.t(),
          required(:end) => NaiveDateTime.t(),
          optional(:pinned) => {Date.t(), Date.t()},
          optional(:due) => NaiveDateTime.t() | nil
        }

  @doc """
  Flattens `project`'s assignment tree and computes each item's scheduled
  span. Returns `{items, layout}`: `items` in flattened tree order (each
  sub-project parent immediately followed by its descendants), `layout` a
  map of item uuid → `%{start: NaiveDateTime, end: NaiveDateTime}`.

  Tasks are laid out in the order the user gave them (drag `position`) — a
  manual order that violates a dependency is rendered honestly by the
  consumers, not reordered here. A sub-project's span covers its children's
  walk, so top-level spans stay correct even when a consumer only renders
  the top level.

  A task with its own dates sits on them instead of where the walk put it
  (both dates: that range; only a start: its computed length from that day,
  one day at least; only an end: that one day). The rest of the walk is
  not moved by it - the order still says what follows what - and a
  sub-project's span is widened to cover a pinned task inside it.

  In a started project whose steps go one after another:

    * a done step ends when it was done and starts when its work began, else
      its length before that; never before the project's start. One left out as
      not needed is that moment alone;
    * a step in work starts when it began and ends no earlier than now;
    * any other open step starts no earlier than now and after the steps
      before it;
    * a step with its own dates stays on them, as above.

  `now:` sets the moment that is "now".
  """
  @spec tree(Project.t(), keyword()) :: {[item()], %{String.t() => span()}}
  def tree(%Project{} = project, opts \\ []) do
    [result] = trees([project], opts)
    result
  end

  @doc """
  `tree/1` for a list of projects, batched: the whole forest's assignments
  come from one `Projects.assignments_by_project/1` read (one query per
  depth level) instead of one `list_assignments/1` per node — the shape a
  dashboard widget wants on a refresh tick. Results in input order.
  """
  @spec trees([Project.t()], keyword()) :: [{[item()], %{String.t() => span()}}]
  def trees(projects, opts \\ []) when is_list(projects) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    uuids = Enum.map(projects, & &1.uuid)
    routes = Order.routes(uuids)
    tops = for {_uuid, line} <- routes, do: List.last(line).uuid
    by_project = Projects.assignments_by_project(uuids ++ tops)

    Enum.map(projects, fn project ->
      items = collect_items(project, nil, 0, by_project, %{})

      case routes[project.uuid] do
        nil ->
          {items, pin_dates(items, plan(items, project))}

        line ->
          %{layout: layout} = project |> whole(line, by_project, now) |> facts()
          {items, Map.take(layout, Enum.map(items, & &1.uuid))}
      end
    end)
  end

  @doc """
  Where a project of a started route stands, from the walk `tree/2` draws:

    * `steps` — its work (no sub-project's row, no task with subtasks), each
      with its project, its amount and `due`, as in `t:span/0`;
    * `left` — the work ahead: of the top project what lies between now and
      `ends`, of a sub-project its own steps';
    * `ends` — when its last open step ends: the end of the last bar that is not
      a done step's (one of those can lie later, on dates of its own);
    * `planned_end` — when its last step was to end: the steps' lengths one after
      another from the project's start, each going on from what was promised for
      the one before it where that is later;
    * `lengths_end` — the same by the lengths alone, so that what was promised for
      later is no head start.

  Where a step has another weekend rule than the project, the days of `left` are
  not the project's days between now and `ends`: "dry", 5 days with weekends,
  then a day of work are 6 days, and from a Wednesday they end on the Tuesday,
  4 working days away. The date is right.

  `line` is the project's in `Order.routes/1`. `by_project` holds the rows of
  the project, of the top one of the line and of what is nested in them, as
  `Projects.assignments_by_project/2` reads them.
  """
  @spec route(Project.t(), [Project.t()], %{String.t() => [Assignment.t()]}, DateTime.t()) :: %{
          steps: [
            %{
              assignment: Assignment.t(),
              project: Project.t(),
              amount: WorkAmount.t(),
              due: DateTime.t() | nil
            }
          ],
          left: WorkAmount.t(),
          ends: DateTime.t(),
          planned_end: DateTime.t(),
          lengths_end: DateTime.t()
        }
  def route(%Project{} = project, line, by_project, now) do
    whole = whole(project, line, by_project, now)
    %{layout: layout, due: due} = walked = facts(whole)
    parents = MapSet.new(whole.items, & &1.parent_uuid)

    steps =
      Enum.reject(
        within(whole),
        &(MapSet.member?(parents, &1.uuid) or Assignment.subproject?(&1.assignment))
      )

    ends =
      steps
      |> Enum.filter(&(&1.assignment.status != "done"))
      |> Enum.map(&utc(layout[&1.uuid].end))
      |> Enum.max(DateTime, fn -> now end)
      |> later(now)

    %{
      steps:
        for(
          item <- steps,
          do: %{
            assignment: item.assignment,
            project: item.project,
            amount: assignment_amount(item.assignment, item.project),
            due: due[item.uuid]
          }
        ),
      left: left(whole, walked, ends),
      ends: ends,
      planned_end: last_end(steps, whole.plan, now),
      lengths_end: last_end(steps, plan(whole.items, whole.top), now)
    }
  end

  defp last_end(steps, plan, now),
    do: steps |> Enum.map(&utc(plan[&1.uuid].end)) |> Enum.max(DateTime, fn -> now end)

  # A sub-project's own work, as if its turn were now.
  defp left(%{link: link} = whole, _walked, _ends) when is_binary(link),
    do: follow_from(whole, link).left

  # A step kept on dates of its own can end after the walk.
  defp left(%{top: top, now: now}, walked, ends) do
    if DateTime.compare(ends, walked.cursor) == :eq,
      do: walked.left,
      else: top |> Project.work_hours_between(now, ends) |> WorkAmount.of(top.counts_weekends)
  end

  # The tree the plan of `project` is part of: that of the top project of its
  # line. `link` is the row `project` hangs by, nil for the top project itself.
  defp whole(project, line, by_project, now) do
    top = List.last(line)
    items = collect_items(top, nil, 0, by_project, %{})
    link = Enum.find(items, &(&1.assignment.child_project_uuid == project.uuid))

    if link || top.uuid == project.uuid do
      %{
        top: top,
        link: link && link.uuid,
        items: items,
        children: Enum.group_by(items, & &1.parent_uuid),
        plan: plan(items, top, &promised/3),
        start: schedule_anchor(top),
        now: now
      }
    else
      # Its row above is not accepted yet: it is in nobody's plan but its own.
      whole(project, [project], by_project, now)
    end
  end

  defp within(%{link: nil, items: items}), do: items
  defp within(%{link: link} = whole), do: below(whole, link)

  defp below(whole, uuid) do
    whole.children
    |> Map.get(uuid, [])
    |> Enum.flat_map(&[&1 | below(whole, &1.uuid)])
  end

  # Every item one after another from the project's start.
  defp plan(items, project, advance \\ &advance_through_calendar/3) do
    PhoenixLiveGantt.Layout.sequential(items,
      start: DateTime.to_naive(schedule_anchor(project)),
      id: & &1.uuid,
      parent_id: & &1.parent_uuid,
      order: & &1.position,
      duration: fn it -> assignment_hours(it.assignment, it.project) end,
      advance: advance,
      # No artificial minimum — reflect the real schedule. A task spans
      # exactly its duration; consumers decide how a zero-length span shows
      # (the gantt collapses it to a milestone, the calendar keeps its day).
      min_span: {:second, 0}
    )
  end

  # The plan of a route: what follows a step waits for what was promised for it,
  # where that is later than its length says.
  defp promised(cursor, hours, item) do
    to = advance_through_calendar(cursor, hours, item)

    case promise(item) do
      nil -> to
      promise -> Enum.max([to, naive(promise)], NaiveDateTime)
    end
  end

  # The layout of a route: `plan` is the same tree laid out by the steps'
  # lengths and what was promised for them.
  # `cursor` is where the walk ends, `left` the work from now to there.
  defp facts(whole) do
    walked = follow_from(whole, nil)
    # A row no walk reaches (its parents form a loop) keeps its planned place.
    layout = whole.plan |> Map.merge(walked.layout) |> then(&pin_dates(whole.items, &1))
    %{walked | layout: layout}
  end

  defp follow_from(whole, parent_uuid) do
    whole.children
    |> Map.get(parent_uuid, [])
    |> follow(whole, %{layout: %{}, due: %{}, cursor: whole.now, left: WorkAmount.zero()})
  end

  defp follow(rows, ctx, acc) do
    rows |> Enum.sort_by(& &1.position) |> Enum.reduce(acc, &follow_one(&1, ctx, &2))
  end

  defp follow_one(%{uuid: uuid} = item, ctx, acc) do
    case Map.get(ctx.children, uuid, []) do
      [] ->
        amount = assignment_amount(item.assignment, item.project)
        due = due(item, amount, ctx)
        {from, to, acc} = place(item, amount, ctx, acc)
        put_span(acc, uuid, naive(from), naive(to), due)

      rows ->
        acc = follow(rows, ctx, acc)
        spans = Enum.map(rows, &acc.layout[&1.uuid])
        dues = for %{uuid: row} <- rows, due = acc.due[row], do: due

        put_span(
          acc,
          uuid,
          spans |> Enum.map(& &1.start) |> Enum.min(NaiveDateTime),
          spans |> Enum.map(& &1.end) |> Enum.max(NaiveDateTime),
          Enum.min(dues, DateTime, fn -> nil end)
        )
    end
  end

  defp put_span(acc, uuid, from, to, due) do
    span = %{start: from, end: to, due: due && naive(due)}
    %{acc | layout: Map.put(acc.layout, uuid, span), due: Map.put(acc.due, uuid, due)}
  end

  # When a step becomes late: at the moment a person promised for it, else when
  # the working day its planned end falls on is over.
  defp due(%{assignment: %{status: "done"}}, _amount, _ctx), do: nil

  defp due(item, amount, ctx) do
    promise = promise(item)

    cond do
      promise -> Project.working_moment(item.project, promise)
      amount.hours == 0 -> nil
      true -> Project.working_day_end(item.project, utc(ctx.plan[item.uuid].end))
    end
  end

  # What a person promised for a step: its deadline, else the end of its own
  # dates (`pinned_span/2`; with only a start, its length from then).
  defp promise(%{assignment: %{child_project_uuid: child}}) when not is_nil(child), do: nil
  defp promise(%{assignment: %{deadline: %DateTime{} = deadline}}), do: deadline

  defp promise(%{assignment: %{start_date: nil, end_date: nil}}), do: nil

  defp promise(%{assignment: a, project: project} = item) do
    from = DateTime.new!(a.start_date || a.end_date, ~T[00:00:00])
    to = advance(item, from, assignment_hours(a, project))
    utc(pinned_span(a, %{start: naive(from), end: naive(to)}).end)
  end

  defp place(%{assignment: %{status: "done"} = a} = item, amount, ctx, acc) do
    to =
      a.completed_at || earlier(utc(ctx.plan[item.uuid].end), ctx.now)

    from =
      cond do
        a.skipped -> to
        a.started_at -> a.started_at
        true -> Project.start_before(by_own_rule(item), to, amount.hours)
      end

    {from |> later(ctx.start) |> earlier(to), to, acc}
  end

  defp place(%{assignment: %{status: "in_progress"} = a} = item, amount, ctx, acc) do
    from = earlier(a.started_at || ctx.now, ctx.now)

    to =
      if tracked?(a),
        do: advance(item, ctx.now, rest(a, amount).hours),
        else: item |> advance(from, amount.hours) |> later(ctx.now)

    {from, to, reach(acc, item, amount, to, ctx.now)}
  end

  defp place(%{assignment: a} = item, amount, _ctx, acc) do
    rest = rest(a, amount)
    to = advance(item, acc.cursor, rest.hours)
    {acc.cursor, to, %{acc | cursor: to, left: WorkAmount.add(acc.left, rest)}}
  end

  # What follows waits for a step in work too.
  defp reach(acc, item, amount, to, now) do
    if DateTime.compare(to, acc.cursor) == :gt do
      hours = item |> by_own_rule() |> Project.work_hours_between(now, to)
      share = if amount.hours > 0, do: hours / amount.hours, else: 0
      %{acc | cursor: to, left: WorkAmount.scale(amount, share)}
    else
      acc
    end
  end

  defp tracked?(a), do: a.track_progress == true and (a.progress_pct || 0) > 0

  defp rest(a, amount),
    do: if(tracked?(a), do: WorkAmount.scale(amount, 1 - a.progress_pct / 100), else: amount)

  defp advance(item, from, hours), do: Project.eta_from(by_own_rule(item), from, hours) || from

  # The step's own weekend rule, as its project's.
  defp by_own_rule(%{assignment: a, project: project}),
    do: %{project | counts_weekends: task_counts_weekends?(a, project)}

  defp naive(%DateTime{} = at), do: DateTime.to_naive(at)
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp later(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)
  defp earlier(a, b), do: if(DateTime.compare(a, b) == :gt, do: b, else: a)

  # Puts every task that carries its own dates on them, then widens each
  # ancestor's span to cover it.
  defp pin_dates(items, layout) do
    by_uuid = Map.new(items, &{&1.uuid, &1})

    Enum.reduce(items, layout, fn it, acc ->
      walked = Map.get(acc, it.uuid)

      case pinned_span(it.assignment, walked) do
        nil ->
          acc

        span ->
          # When it is late does not depend on where it is drawn.
          span = walked |> Map.take([:due]) |> Map.merge(span)
          acc |> Map.put(it.uuid, span) |> widen_ancestors(it.parent_uuid, span, by_uuid)
      end
    end)
  end

  defp pinned_span(%Assignment{child_project_uuid: child}, _span) when not is_nil(child), do: nil
  defp pinned_span(%Assignment{start_date: nil, end_date: nil}, _span), do: nil
  defp pinned_span(_a, nil), do: nil

  defp pinned_span(%Assignment{start_date: %Date{} = from, end_date: %Date{} = to}, _span),
    do: day_span(from, to)

  defp pinned_span(%Assignment{start_date: %Date{} = from, end_date: nil}, span) do
    days = span.end |> NaiveDateTime.diff(span.start, :second) |> Kernel./(86_400) |> ceil()
    day_span(from, Date.add(from, max(days, 1) - 1))
  end

  defp pinned_span(%Assignment{start_date: nil, end_date: %Date{} = to}, _span),
    do: day_span(to, to)

  defp day_span(%Date{} = from, %Date{} = to) do
    to = if Date.compare(to, from) == :lt, do: from, else: to

    %{
      start: NaiveDateTime.new!(from, ~T[00:00:00]),
      end: NaiveDateTime.new!(Date.add(to, 1), ~T[00:00:00]),
      pinned: {from, to}
    }
  end

  defp widen_ancestors(layout, nil, _span, _by_uuid), do: layout

  defp widen_ancestors(layout, parent_uuid, span, by_uuid) do
    case {Map.get(layout, parent_uuid), Map.get(by_uuid, parent_uuid)} do
      {%{start: s, end: e} = parent, %{parent_uuid: up}} ->
        wide = %{
          parent
          | start: Enum.min([s, span.start], NaiveDateTime),
            end: Enum.max([e, span.end], NaiveDateTime)
        }

        layout |> Map.put(parent_uuid, wide) |> widen_ancestors(up, wide, by_uuid)

      _ ->
        layout
    end
  end

  # The anchor for the sequential walk: the real start when running, the
  # planned start when scheduled, else "now" so an unstarted project still
  # previews.
  @spec schedule_anchor(Project.t()) :: DateTime.t()
  defp schedule_anchor(%Project{started_at: %DateTime{} = at}), do: at
  defp schedule_anchor(%Project{scheduled_start_date: %DateTime{} = at}), do: at

  # Ongoing work with no start (made before it started itself) is under
  # way since it was made; "now" would move its tasks on every refresh.
  defp schedule_anchor(%Project{inserted_at: %DateTime{} = made} = project) do
    if Project.ongoing?(project), do: made, else: DateTime.utc_now()
  end

  defp schedule_anchor(_), do: DateTime.utc_now()

  @doc """
  Whether a flattened item is drawn as a bar of its own on a calendar of
  `root`: a top-level row always; a subtask of the root's own tasks only
  when it carries a date of its own — otherwise the task it sits under
  already covers its days.
  """
  @spec own_bar?(item(), Project.t()) :: boolean()
  def own_bar?(%{parent_uuid: nil}, _root), do: true

  def own_bar?(
        %{assignment: %Assignment{parent_uuid: parent} = a, parent_uuid: parent, project: p},
        root
      )
      when is_binary(parent),
      do: p.uuid == root.uuid and dated?(a)

  def own_bar?(_item, _root), do: false

  @doc "Whether the task carries a date of its own."
  @spec dated?(Assignment.t()) :: boolean()
  def dated?(%Assignment{start_date: nil, end_date: nil}), do: false
  def dated?(%Assignment{}), do: true

  @doc """
  Whether an assignment counts weekends — its own override, falling back to
  the project's setting.
  """
  @spec task_counts_weekends?(Assignment.t(), Project.t()) :: boolean()
  def task_counts_weekends?(a, project) do
    case a.counts_weekends do
      nil -> project.counts_weekends
      val -> val
    end
  end

  @doc """
  The estimated hours for an assignment: its own duration override if set,
  otherwise the underlying task's duration (nil-safe). Weekends are honored
  per `task_counts_weekends?/2`.
  """
  @spec assignment_hours(Assignment.t(), Project.t()) :: number()
  def assignment_hours(a, project) do
    weekends? = task_counts_weekends?(a, project)

    if a.estimated_duration && a.estimated_duration_unit do
      TaskSchema.to_hours(a.estimated_duration, a.estimated_duration_unit, weekends?)
    else
      task = a.task

      TaskSchema.to_hours(
        task && task.estimated_duration,
        task && task.estimated_duration_unit,
        weekends?
      )
    end
  end

  @doc """
  `assignment_hours/2` with its days, by the measure the hours were made with:
  the row's own rule, or for a sub-project's row that project's (its hours are
  that project's total).
  """
  @spec assignment_amount(Assignment.t(), Project.t()) :: WorkAmount.t()
  def assignment_amount(a, project) do
    counts_weekends =
      case a.child_project do
        %Project{counts_weekends: own} -> own
        _ -> task_counts_weekends?(a, project)
      end

    a |> assignment_hours(project) |> WorkAmount.of(counts_weekends)
  end

  # Flattens the project tree into layout items, each carrying its owning
  # project and its linking-assignment parent (nil at top level). Sub-project
  # descendants ALWAYS appear so consumers can render or aggregate them;
  # `Projects.max_subproject_depth/0` guards against pathological/corrupt nesting.
  # `path` is the set of projects on the way down to here (a plain map —
  # dialyzer's opaqueness false positive on a literal MapSet): a link back to
  # one of them is a cycle in bad data, and descending would hand the
  # layout the same item uuid twice with a parent chain that loops — the
  # sequential walk then never terminates. Skipped, like the tree summary.
  defp collect_items(project, parent_uuid, depth, by_project, path) do
    path = Map.put(path, project.uuid, true)
    rows = Map.get(by_project, project.uuid, [])
    present = MapSet.new(rows, & &1.uuid)

    Enum.flat_map(rows, fn a ->
      # A subtask hangs off the task it sits under (chain V23), so the walk
      # lays it out inside that task's span, exactly as it does a
      # sub-project's rows; a task with subtasks is then a container and
      # contributes no duration of its own.
      task_parent = if a.parent_uuid && MapSet.member?(present, a.parent_uuid), do: a.parent_uuid

      item = %{
        uuid: a.uuid,
        assignment: a,
        project: project,
        parent_uuid: task_parent || parent_uuid,
        position: a.position
      }

      children =
        if subproject_with_children?(a, depth, path),
          do: collect_items(a.child_project, a.uuid, depth + 1, by_project, path),
          else: []

      [item | children]
    end)
  end

  # A child at the loader's depth cap is not collected — its assignments
  # were never read, so it would show as an empty container (codex,
  # 2026-09-05). Same convention as `Projects.project_tree_summaries/1`.
  defp subproject_with_children?(%Assignment{} = a, depth, path) do
    Assignment.subproject?(a) and not is_nil(a.child_project) and
      depth + 1 < Projects.max_subproject_depth() and
      not Map.has_key?(path, a.child_project_uuid)
  end

  # `PhoenixLiveGantt.Layout` `:advance` callback — move `cursor` forward by
  # `hours` honoring the assignment's effective weekday/weekend rule. The
  # cursor is a `Date` or `NaiveDateTime`; the result keeps that type so the
  # layout positions it at the right resolution.
  defp advance_through_calendar(cursor, hours, item) do
    case Project.eta_from(by_own_rule(item), to_utc_dt(cursor), hours) do
      %DateTime{} = ended -> from_utc_dt(ended, cursor)
      _ -> cursor
    end
  end

  defp to_utc_dt(%Date{} = d), do: DateTime.new!(d, ~T[00:00:00], "Etc/UTC")
  defp to_utc_dt(%NaiveDateTime{} = t), do: DateTime.from_naive!(t, "Etc/UTC")

  defp from_utc_dt(dt, %Date{}), do: DateTime.to_date(dt)
  defp from_utc_dt(dt, %NaiveDateTime{}), do: DateTime.to_naive(dt)
end
