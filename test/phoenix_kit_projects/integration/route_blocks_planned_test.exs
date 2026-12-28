defmodule PhoenixKitProjects.Integration.RouteBlocksPlannedTest do
  @moduledoc """
  A route and its sub-projects in the projects list ("Planned end"), in the
  schedule, running, deadlines and calendar widgets and on the overview: judged
  by the top project's plan, as on their own pages, though a sub-project was
  started together with the project.

      root (strict order), started `ago(n)` days before now, weekends count
        A:  a1 (10 days)
        B:  b1 (1 day), b2 (2 days)     planned to end 13 days after the start
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{
    Extensions,
    Features,
    L10n,
    ListMetrics,
    Projects,
    QueryCounter,
    RunningTiers,
    Schedule
  }

  alias PhoenixKitProjects.Schemas.{Assignment, Project}
  alias PhoenixKitProjects.Test.Repo

  alias PhoenixKitProjects.Web.Widgets.{
    CalendarWidget,
    DeadlinesWidget,
    ProjectScheduleWidget,
    RunningWidget
  }

  setup do
    Extensions.Registry.refresh()
    :ok
  end

  defp ago(days),
    do: DateTime.utc_now() |> DateTime.add(-days * 86_400) |> DateTime.truncate(:second)

  defp days!(project, title, n) do
    task!(project, title, [], %{"estimated_duration" => n, "estimated_duration_unit" => "days"})
  end

  defp route!(started_at, strict \\ true) do
    root = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => "true"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => strict})
    {:ok, root} = Projects.start_project(root, started_at)
    [a, b] = for name <- ~w(A B), do: block!(root, name, started_at)
    days!(a, "a1", 10)
    days!(b, "b1", 1)
    days!(b, "b2", 2)
    # The hours of a block rolled up onto its row.
    for block <- [a, b], do: Projects.recompute_project_completion(block.uuid)
    %{root: root, a: a, b: b}
  end

  defp block!(root, name, started_at) do
    {:ok, %{child_project: block}} =
      Projects.create_subproject(root.uuid, %{"name" => name, "counts_weekends" => "true"})

    {:ok, block} = Projects.start_project(block, started_at)
    block
  end

  defp listed(project), do: ListMetrics.load([project], [:tasks]).tasks[project.uuid]

  defp mark(project),
    do: Schedule.of(project, Projects.list_assignments(project.uuid)).mark

  defp widget(project) do
    PhoenixKit.Settings.update_setting("projects_enabled", "true")

    render_component(ProjectScheduleWidget,
      id: "w-#{project.uuid}",
      settings: %{"project" => project.uuid},
      view: "detailed",
      scope: fake_scope(user_uuid: user!("widget").uuid)
    )
  end

  defp same_second?(a, b), do: abs(DateTime.diff(a, b)) <= 1

  test "before its turn a block has the end the project's plan gives it, and is not late" do
    started = ago(5)
    %{b: b} = route!(started)

    assert %{planned_end: planned_end, late?: false} = listed(b)
    assert same_second?(planned_end, DateTime.add(started, 13 * 86_400))
    assert mark(b) == nil

    html = widget(b)
    refute html =~ "progress-error"
    refute html =~ "badge-error"
  end

  test "past a step's planned end it is late, as its page says" do
    # b1 was to end a day ago, b2 only tomorrow.
    %{b: b} = route!(ago(12))
    assert %{late?: true, planned_end: planned_end} = listed(b)
    assert DateTime.compare(planned_end, DateTime.utc_now()) == :gt
    assert mark(b) == :behind
    assert widget(b) =~ "progress-error"
  end

  # One step after another, `lengths` in days.
  defp steps!(started_at, lengths) do
    root = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => "true"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => true})
    {:ok, root} = Projects.start_project(root, started_at)
    {root, for({n, i} <- Enum.with_index(lengths), do: days!(root, "s#{i}", n))}
  end

  test "a route itself is late as soon as its page says so" do
    # The first step was to end two days ago, the last one in 18 days.
    {root, _} = steps!(ago(4), [2, 20])
    assert mark(root) == :behind
    assert %{late?: true, planned_end: planned_end} = listed(root)
    assert DateTime.compare(planned_end, DateTime.utc_now()) == :gt
    assert widget(root) =~ "badge-error"
  end

  test "the widget's forecast of a route is its page's" do
    {root, [first, _]} = steps!(ago(1), [1, 21])

    from(a in Assignment, where: a.uuid == ^first.uuid)
    |> Repo.update_all(set: [status: "done", completed_at: ago(0), progress_pct: 100])

    page = Schedule.of(root, Projects.list_assignments(root.uuid))
    assert page.mark == nil
    assert same_second?(page.projected_end, DateTime.add(ago(0), 21 * 86_400))
    html = widget(root)
    refute html =~ "badge-error"

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("span.ml-auto.font-semibold")
           |> LazyHTML.text() == L10n.format_date(page.projected_end)
  end

  test "an archived project has no red planned end, in a route or not" do
    for strict <- [true, false] do
      %{root: root} = route!(ago(30), strict)
      assert %{late?: true} = listed(root)
      assert widget(root) =~ "badge-error"

      from(p in Project, where: p.uuid == ^root.uuid)
      |> Repo.update_all(set: [archived_at: ago(1)])

      root = Projects.get_project(root.uuid)
      assert %{late?: false} = listed(root)
      html = widget(root)
      refute html =~ "badge-error"
      refute html =~ "progress-error"
    end
  end

  test "the days of a sub-project are in its own measure" do
    root = fixture_project(%{"counts_weekends" => "false"})
    block = block!(root, "Weekend work", ago(0))
    days!(block, "two", 2)
    Projects.recompute_project_completion(block.uuid)

    assert Projects.project_summary(root).total_days == 2
  end

  test "inside an archived project it is not late" do
    %{root: root, b: b} = route!(ago(30))
    from(p in Project, where: p.uuid == ^root.uuid) |> Repo.update_all(set: [archived_at: ago(1)])
    assert %{late?: false} = listed(b)
  end

  test "without the strict order, and for a project of its own, the list is as before" do
    %{root: root, b: b} = route!(ago(5), false)
    assert %{late?: true, planned_end: planned_end} = listed(b)
    assert same_second?(planned_end, DateTime.add(b.started_at, 3 * 86_400))
    assert %{late?: false, planned_end: planned_end} = listed(root)
    assert same_second?(planned_end, DateTime.add(root.started_at, 13 * 86_400))
    assert widget(b) =~ "progress-error"

    %{root: root} = route!(ago(14))
    assert %{late?: true} = listed(root)
  end

  # The names of the projects that read "late" where running projects are shown.
  defp late_in(conn, projects) do
    PhoenixKit.Settings.update_setting("projects_enabled", "true")
    names = Enum.map(projects, & &1.name)
    said = fn html, names -> Enum.filter(names, &(html =~ &1)) end

    widget = fn module, view, settings ->
      render_component(module,
        id: "w-#{view}",
        view: view,
        settings: settings,
        scope: fake_scope()
      )
    end

    {:ok, _, overview} =
      conn |> put_test_scope(fake_scope()) |> live("/en/admin/projects/overview")

    # Each name in the smallest element that has the mark too.
    marked = fn html, rows, mark ->
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{rows}:has(#{mark})")
      |> LazyHTML.text()
      |> said.(names)
    end

    %{
      running: said.(widget.(RunningWidget, "compact", %{"late_only" => "true"}), names),
      calendar:
        said.(
          widget.(CalendarWidget, "agenda", %{"mode" => "projects", "late_only" => "true"}),
          names
        ),
      deadlines: marked.(widget.(DeadlinesWidget, "detailed", %{}), "li", "span.rounded-full"),
      overview: marked.(overview, "div.p-3", "> div > span.badge-error")
    }
  end

  test "late among the running projects is late on its page, and the other way round", ctx do
    # The first step was to end two days ago, the last one in 18 days.
    {late, _} = steps!(ago(4), [2, 20])
    # Two days of work begun four days ago, agreed for the day after tomorrow.
    {agreed, [step]} = steps!(ago(4), [2])
    {:ok, _} = Projects.update_assignment_form(step, %{"deadline" => ago(-2)})
    # Not a route: past the end of its hours.
    %{root: plain} = route!(ago(14), false)

    assert mark(late) == :behind
    assert mark(agreed) == nil
    assert mark(plain) == :overdue

    for {place, names} <- late_in(ctx.conn, [late, agreed, plain]) do
      assert {place, Enum.sort(names)} == {place, Enum.sort([late.name, plain.name])}
    end
  end

  defp deadlines do
    PhoenixKit.Settings.update_setting("projects_enabled", "true")

    render_component(DeadlinesWidget,
      id: "w-deadlines",
      view: "detailed",
      settings: %{},
      scope: fake_scope()
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("li:has(a)")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  test "deadlines: what is late comes first, then the nearest end, before the cut to the limit" do
    # Behind by two days, to end in 18; the others end sooner.
    {late, _} = steps!(ago(4), [2, 20])
    [soon | _] = for n <- 1..7, do: elem(steps!(ago(0), [n]), 0)
    {past, _} = steps!(ago(3), [1])

    assert [first, second, third | _] = rows = deadlines()
    assert length(rows) == 6
    assert first =~ past.name
    assert second =~ late.name
    assert third =~ soon.name
  end

  test "the planned end of a route in these places is its plan's" do
    # Two days of work begun today, agreed for the ninth day from now.
    {root, [step]} = steps!(ago(0), [2])
    {:ok, _} = Projects.update_assignment_form(step, %{"deadline" => ago(-9)})

    [%{planned_end: planned_end}] =
      [root] |> Projects.project_tree_summaries() |> RunningTiers.tag_all(DateTime.utc_now())

    assert same_second?(planned_end, listed(root).planned_end)
    assert same_second?(planned_end, ago(-9))
    assert [row] = deadlines()
    assert row =~ L10n.format_date(ago(-9))
  end

  test "a route with no estimates is never late, as on its page; another project is after 14 days",
       ctx do
    [route, plain] =
      for strict <- [true, false] do
        project = fixture_project(%{"start_mode" => "immediate"})
        {:ok, project} = Features.set_flags(project, %{"strict_order" => strict})
        {:ok, project} = Projects.start_project(project, ago(20))
        task!(project, "no estimate")
        project
      end

    assert Schedule.of(route, Projects.list_assignments(route.uuid)) == nil
    places = late_in(ctx.conn, [route, plain])

    # The deadlines widget lists only what has a planned end.
    assert places.deadlines == []

    for place <- [:running, :overview],
        do: assert({place, places[place]} == {place, [plain.name]})

    refute route.name in places.calendar
  end

  test "the running projects are judged with the same number of reads, one route or four" do
    routes = for _ <- 1..4, do: route!(ago(5)).root
    now = DateTime.utc_now()

    reads = fn projects ->
      summaries = Projects.project_tree_summaries(projects)
      {_, n} = QueryCounter.count(fn -> RunningTiers.tag_all(summaries, now) end)
      n
    end

    assert reads.(Enum.take(routes, 1)) == reads.(routes)
  end

  test "the trees above are read once for the whole list" do
    trees = for _ <- 1..4, do: route!(ago(5))
    all = Enum.flat_map(trees, &[&1.root, &1.a, &1.b])

    reads = fn projects ->
      {_, n} = QueryCounter.count(fn -> ListMetrics.load(projects, [:tasks]) end)
      n
    end

    assert reads.(Enum.take(all, 3)) == reads.(all)
  end
end
