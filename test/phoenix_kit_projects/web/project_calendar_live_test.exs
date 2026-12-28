defmodule PhoenixKitProjects.Web.ProjectCalendarLiveTest do
  @moduledoc """
  Smoke tests for `ProjectCalendarLive` — the month-calendar view that
  renders the same `ScheduleLayout` schedule as the Timeline tab through
  the `PhoenixLiveCalendar` component. Verifies the assignment→event
  mapping (top level only, status colors, exclusive ends), the click
  targets, the initial month anchor, and the empty/not-found states.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Phoenix.LiveViewTest

  alias PhoenixKit.Users.Auth

  alias PhoenixKitProjects.{
    CalendarDisplay,
    Extensions,
    Paths,
    ProjectEvents,
    Projects,
    ScheduleLayout
  }

  alias PhoenixKitProjects.Web.ProjectCalendarLive

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "cal-#{System.unique_integer([:positive])}@example.com",
        "password" => "ActorPass123!"
      })

    scope = fake_scope(user_uuid: user.uuid)
    conn = put_test_scope(conn, scope)
    {:ok, conn: conn, actor_uuid: user.uuid}
  end

  # This LV mounts off-router in these tests, so no on_mount runs and it has
  # no scope — and it now gates :view itself. Name a viewer who can see the
  # project. (Refusal is covered by its own test below.)
  defp view_session(project_uuid, viewer_uuid, extra \\ %{}) do
    {:ok, _} =
      PhoenixKitProjects.Members.add_member(project_uuid, viewer_uuid, role: "member")

    Map.merge(%{"id" => project_uuid, "current_user_uuid" => viewer_uuid}, extra)
  end

  defp started_project_with_tasks do
    project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => false})
    {:ok, _} = Projects.start_project(project)

    # Keep both tasks in the initially visible month, even when this test
    # runs on its last day and the schedule crosses into the next month.
    start = Date.utc_today() |> Date.beginning_of_month() |> Date.add(9)

    {:ok, project} =
      Projects.update_project(project, %{started_at: DateTime.new!(start, ~T[08:00:00])})

    t1 = fixture_task(%{"estimated_duration" => 2, "estimated_duration_unit" => "days"})
    t2 = fixture_task(%{"estimated_duration" => 3, "estimated_duration_unit" => "days"})

    {:ok, a1} =
      Projects.create_assignment(%{
        "project_uuid" => project.uuid,
        "task_uuid" => t1.uuid,
        "status" => "done"
      })

    {:ok, a2} =
      Projects.create_assignment(%{
        "project_uuid" => project.uuid,
        "task_uuid" => t2.uuid,
        "status" => "in_progress"
      })

    {project, a1, a2}
  end

  test "renders one all-day bar per assignment with titles and status colors", %{
    conn: conn,
    actor_uuid: actor
  } do
    {project, _a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    html = render(view)

    # The month grid renders with a multi-day bar per (multi-day) assignment.
    assert html =~ "cal-container"
    assert html =~ "cal-month-grid"
    assert html =~ "cal-multiday-bar"

    # Status colors match the Timeline tab's bars.
    assert html =~ "bg-success"
    assert html =~ "bg-warning"

    # Titles render on the bars.
    {items, _layout} = ScheduleLayout.tree(Projects.get_project_with_assignee(project.uuid))
    for it <- items, do: assert(html =~ it.assignment.task.title)
  end

  test "bars land on the same dates as the shared schedule walk", %{conn: conn, actor_uuid: actor} do
    {project, a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    html = render(view)

    {_items, layout} = ScheduleLayout.tree(Projects.get_project_with_assignee(project.uuid))
    %{start: s} = Map.fetch!(layout, a1.uuid)

    # The bar's per-day DOM carries no dates, but the grid cell for the walk's
    # start day exists in the rendered month (the anchor month covers the
    # schedule start).
    assert html =~ Date.to_iso8601(NaiveDateTime.to_date(s))
  end

  test "clicking a task bar navigates to its task view", %{
    conn: conn,
    actor_uuid: actor
  } do
    {project, a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    # The component reports clicks to the parent as a process message; drive
    # the handler directly (the chip→callback wiring is the library's own).
    render(view)
    send(view.pid, {:calendar_event_click, a1.uuid})
    assert_redirect(view, Paths.view_assignment(project.uuid, a1.uuid))
  end

  test "a task's deadline is a marker that opens the task, a subtask's too", %{
    conn: conn,
    actor_uuid: actor
  } do
    {project, a1, a2} = started_project_with_tasks()
    {_items, layout} = ScheduleLayout.tree(Projects.get_project_with_assignee(project.uuid))
    %{start: s} = Map.fetch!(layout, a1.uuid)
    deadline = DateTime.new!(NaiveDateTime.to_date(s), ~T[14:00:00])

    {:ok, _} = Projects.update_assignment_form(a1, %{"deadline" => deadline})

    sub_task = fixture_task(%{"title" => "Sub with a deadline"})

    {:ok, sub} =
      Projects.create_assignment(%{
        "project_uuid" => project.uuid,
        "task_uuid" => sub_task.uuid,
        "parent_uuid" => a2.uuid,
        "deadline" => deadline
      })

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    html = render(view)
    assert html =~ "Deadline: #{Projects.get_assignment(a1.uuid).task.title}"
    assert html =~ "Deadline: Sub with a deadline"

    send(view.pid, {:calendar_event_click, "deadline:" <> sub.uuid})
    assert_redirect(view, Paths.view_assignment(project.uuid, sub.uuid))
  end

  describe "the Day view (item 31)" do
    test "Month, Week and Day; on a day a task planned at hours is a block on each day", %{
      conn: conn,
      actor_uuid: actor
    } do
      {project, a1, _a2} = started_project_with_tasks()
      first = Date.utc_today() |> Date.beginning_of_month() |> Date.add(2)

      {:ok, _} =
        Projects.update_assignment_form(a1, %{
          "start_date" => first,
          "end_date" => Date.add(first, 2),
          "start_time" => "09:00",
          "end_time" => "11:30"
        })

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      html = render(view)
      assert html =~ ~s(phx-value-view="day") or html =~ "lc_view_change"

      # On the month: one bar, the times in its title.
      month = :sys.get_state(view.pid).socket.assigns.events
      assert [bar] = Enum.filter(month, &(&1.id == a1.uuid))
      assert bar.title =~ "09:00–11:30"

      # The switcher's Day: a timed block on each planned day, untimed tasks
      # stay all-day (the strip at the top of the day).
      send(view.pid, {:calendar_view, :day})
      render(view)
      day = :sys.get_state(view.pid).socket.assigns.events
      blocks = Enum.filter(day, &(CalendarDisplay.task_uuid(&1.id) == a1.uuid))
      assert length(blocks) == 3
      assert Enum.all?(blocks, &(not &1.all_day))
      assert Enum.any?(day, & &1.all_day)

      # A block opens its task, as a bar does.
      send(view.pid, {:calendar_event_click, "#{a1.uuid}@#{first}"})
      assert_redirect(view, Paths.view_assignment(project.uuid, a1.uuid))
    end

    test "the switcher's own Day button switches the grid to hours", %{
      conn: conn,
      actor_uuid: actor
    } do
      {project, _a1, _a2} = started_project_with_tasks()

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      render(view)
      view |> element("[phx-value-view='day']") |> render_click()
      assert :sys.get_state(view.pid).socket.assigns.cal_view == :day
    end

    test "the project's events are on the calendar and open the Events tab", %{
      conn: conn,
      actor_uuid: actor
    } do
      {project, _a1, _a2} = started_project_with_tasks()
      {:ok, _} = Extensions.enable(project, "events")
      at = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, event} =
        ProjectEvents.create(project, %{
          title: "Meet the client",
          starts_at: at,
          ends_at: DateTime.add(at, 3600),
          all_day: false
        })

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      render(view)
      events = :sys.get_state(view.pid).socket.assigns.events
      assert Enum.any?(events, &(&1.id == "event:" <> event.uuid and not &1.all_day))

      send(view.pid, {:calendar_event_click, "event:" <> event.uuid})
      assert_redirect(view, Paths.project_ext_tab(project.uuid, "events"))
    end
  end

  test "clicking a sub-project bar drills into the child project", %{
    conn: conn,
    actor_uuid: actor
  } do
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    project = Projects.get_project!(project.uuid)

    {:ok, %{child_project: child, assignment: link}} =
      Projects.create_subproject(project.uuid, %{"name" => "Child sub"})

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    render(view)
    send(view.pid, {:calendar_event_click, link.uuid})
    assert_redirect(view, Paths.project(child.uuid))
  end

  test "only top-level assignments render — a sub-project's children stay on its own calendar",
       %{conn: conn, actor_uuid: actor} do
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    project = Projects.get_project!(project.uuid)

    {:ok, %{child_project: child}} =
      Projects.create_subproject(project.uuid, %{"name" => "Kitchen deep clean"})

    child_task =
      fixture_task(%{
        "title" => "Scrub the oven racks",
        "estimated_duration" => 2,
        "estimated_duration_unit" => "days"
      })

    {:ok, _} =
      Projects.create_assignment(%{
        "project_uuid" => child.uuid,
        "task_uuid" => child_task.uuid
      })

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    html = render(view)

    # The sub-project bar renders; its child task does not (no double-draw —
    # the parent bar already spans the child's scheduled time).
    assert html =~ "Kitchen deep clean"
    refute html =~ "Scrub the oven racks"
  end

  test "a future scheduled project opens on its schedule's month, not today's", %{
    conn: conn,
    actor_uuid: actor
  } do
    future = DateTime.add(DateTime.utc_now(), 70 * 24 * 3600, :second)

    project =
      fixture_project(%{
        "start_mode" => "scheduled",
        "scheduled_start_date" => DateTime.to_iso8601(future)
      })

    task = fixture_task(%{"estimated_duration" => 2, "estimated_duration_unit" => "days"})

    {:ok, _} =
      Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => task.uuid})

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    html = render(view)

    # ~70 days out is always a different month; the grid must contain the
    # schedule anchor's date cell, not today's.
    anchor = DateTime.to_date(future)
    assert html =~ Date.to_iso8601(anchor)
    refute html =~ Date.to_iso8601(Date.utc_today())
  end

  test "shows the empty state (with an add-task CTA) when the project has no tasks", %{
    conn: conn,
    actor_uuid: actor
  } do
    project = fixture_project(%{"start_mode" => "immediate"})

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    html = render(view)
    assert html =~ "No tasks to place on the calendar yet."
    assert html =~ "Add a task"
    refute html =~ "cal-container"
  end

  test "unknown project id redirects to the projects list", %{conn: conn, actor_uuid: _actor} do
    assert {:error, {:live_redirect, %{to: to}}} =
             live_isolated(conn, ProjectCalendarLive, session: %{"id" => Ecto.UUID.generate()})

    assert to == Paths.projects()
  end

  test "headless embed drops the back-link header", %{conn: conn, actor_uuid: actor} do
    {project, _a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive,
        session: view_session(project.uuid, actor, %{"headless" => true, "wrapper_class" => ""})
      )

    html = render(view)
    refute html =~ "Back to project"
    assert html =~ "cal-container"
  end

  test "a day-cell or +N more click fills the whole-day popup; a row click navigates", %{
    conn: conn,
    actor_uuid: actor
  } do
    {project, a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    render(view)

    # Both triggers land on the same popup; rows carry the status badge.
    {items, layout} = ScheduleLayout.tree(Projects.get_project_with_assignee(project.uuid))
    %{start: s} = Map.fetch!(layout, a1.uuid)
    day = NaiveDateTime.to_date(s)
    a1_title = Enum.find(items, &(&1.uuid == a1.uuid)).assignment.task.title

    send(view.pid, {:calendar_date_click, day})
    html = render(view)
    assert html =~ a1_title
    assert html =~ "day_popup_item_click"

    send(view.pid, {:calendar_more_click, day})
    assert render(view) =~ a1_title

    # Closing resets to the skeleton.
    html = render_click(view, "close_day_popup", %{})
    refute html =~ "day_popup_item_click"

    # A row click routes like a chip click — to the task's view.
    send(view.pid, {:calendar_date_click, day})
    render(view)
    render_click(view, "day_popup_item_click", %{"uuid" => a1.uuid})
    assert_redirect(view, Paths.view_assignment(project.uuid, a1.uuid))
  end

  test "an empty day's popup says nothing is scheduled", %{conn: conn, actor_uuid: actor} do
    {project, _a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    render(view)
    send(view.pid, {:calendar_date_click, Date.add(Date.utc_today(), 400)})
    assert render(view) =~ "Nothing scheduled this day."
  end

  describe "assignee filter (shared panel)" do
    alias PhoenixKitStaff.{Departments, Staff, Teams}

    defp person_fixture do
      n = System.unique_integer([:positive])
      {:ok, dept} = Departments.create(%{"name" => "PCDept-#{n}"})
      {:ok, team} = Teams.create(%{"name" => "PCTeam-#{n}", "department_uuid" => dept.uuid})

      {:ok, user} =
        Auth.register_user(%{
          "email" => "pc-#{n}@example.com",
          "password" => "ActorPass123!"
        })

      {:ok, person} =
        Staff.create_person(%{
          "user_uuid" => user.uuid,
          "name" => "PC Person #{n}",
          "employment_type" => "full_time"
        })

      {:ok, _} = Staff.add_team_person(team.uuid, person.uuid)
      %{person: person, team: team}
    end

    test "the person picker offers only this project tree's people", %{
      conn: conn,
      actor_uuid: actor
    } do
      %{person: person} = person_fixture()
      %{person: outsider} = person_fixture()

      project = fixture_project(%{"start_mode" => "immediate"})
      {:ok, _} = Projects.start_project(project)
      project = Projects.get_project!(project.uuid)

      other_project = fixture_project(%{"start_mode" => "immediate"})
      {:ok, _} = Projects.start_project(other_project)

      mine = fixture_task(%{"title" => "ScopedTask-#{System.unique_integer([:positive])}"})
      theirs = fixture_task(%{"title" => "OutsideTask-#{System.unique_integer([:positive])}"})

      {:ok, _} =
        Projects.create_assignment(%{
          "project_uuid" => project.uuid,
          "task_uuid" => mine.uuid,
          "assigned_person_uuid" => person.uuid
        })

      {:ok, _} =
        Projects.create_assignment(%{
          "project_uuid" => other_project.uuid,
          "task_uuid" => theirs.uuid,
          "assigned_person_uuid" => outsider.uuid
        })

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      render(view)
      render_click(view, "assignee_search", %{"q" => ""})

      assert_push_event(view, "assignee_results", %{results: rows})
      offered = Enum.map(rows, & &1.uuid)
      assert person.uuid in offered
      refute outsider.uuid in offered
    end

    test "filters bars by picked person; the panel renders", %{conn: conn, actor_uuid: actor} do
      %{person: person} = person_fixture()

      project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => true})
      {:ok, _} = Projects.start_project(project)
      project = Projects.get_project!(project.uuid)

      mine =
        fixture_task(%{
          "title" => "MineTask-#{System.unique_integer([:positive])}",
          "estimated_duration" => 2,
          "estimated_duration_unit" => "days"
        })

      other =
        fixture_task(%{
          "title" => "OtherTask-#{System.unique_integer([:positive])}",
          "estimated_duration" => 2,
          "estimated_duration_unit" => "days"
        })

      {:ok, _} =
        Projects.create_assignment(%{
          "project_uuid" => project.uuid,
          "task_uuid" => mine.uuid,
          "assigned_person_uuid" => person.uuid
        })

      {:ok, _} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => other.uuid})

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      # The two 2-day tasks run back to back, so on the last days of a
      # month the second one starts in the next month and the grid on
      # screen does not draw it. The filter decides the event list, so the
      # assertions read that, not the month that happens to be showing.
      assert render(view) =~ "assignee_search"
      assert mine.title in event_titles(view)
      assert other.title in event_titles(view)

      render_click(view, "assignee_pick", %{"uuid" => person.uuid})
      assert mine.title in event_titles(view)
      refute other.title in event_titles(view)

      # Unassigned lens composes back in the other task.
      render_click(view, "toggle_unassigned", %{})
      assert other.title in event_titles(view)

      # Clear resets to everything.
      render_click(view, "clear_assignee_filter", %{})
      assert mine.title in event_titles(view)
      assert other.title in event_titles(view)
    end

    test "a sub-project bar matches when a CHILD task belongs to the person", %{
      conn: conn,
      actor_uuid: actor
    } do
      %{person: person, team: team} = person_fixture()

      project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => true})
      {:ok, _} = Projects.start_project(project)
      project = Projects.get_project!(project.uuid)

      {:ok, %{child_project: child}} =
        Projects.create_subproject(project.uuid, %{
          "name" => "SubMatch-#{System.unique_integer([:positive])}"
        })

      child_task = fixture_task(%{"estimated_duration" => 1, "estimated_duration_unit" => "days"})

      # The child task is TEAM-assigned — descendant + inherited matching.
      {:ok, _} =
        Projects.create_assignment(%{
          "project_uuid" => child.uuid,
          "task_uuid" => child_task.uuid,
          "assigned_team_uuid" => team.uuid
        })

      # A sibling top-level task nobody holds.
      loose =
        fixture_task(%{
          "title" => "LooseSib-#{System.unique_integer([:positive])}",
          "estimated_duration" => 1,
          "estimated_duration_unit" => "days"
        })

      {:ok, _} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => loose.uuid})

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      render(view)
      html = render_click(view, "assignee_pick", %{"uuid" => person.uuid})

      # The sub-project bar stays (child team task -> person via team);
      # the loose sibling drops.
      assert html =~ "SubMatch-"
      refute html =~ loose.title

      # Personal only drops the inherited sub-project match too.
      html = render_click(view, "toggle_assignee_direct", %{})
      refute html =~ "SubMatch-"
    end

    test "late bars default to the overdue pattern; ring is the opt-in alternative",
         %{conn: conn, actor_uuid: actor} do
      project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => true})
      {:ok, _} = Projects.start_project(project, DateTime.add(DateTime.utc_now(), -5 * 24 * 3600))
      project = Projects.get_project!(project.uuid)

      late =
        fixture_task(%{
          "title" => "PatternLate-#{System.unique_integer([:positive])}",
          "estimated_duration" => 1,
          "estimated_duration_unit" => "days"
        })

      {:ok, _} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => late.uuid})

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      render(view)
      assert has_element?(view, "[id^=project-calendar-sync] .pk-overdue")
      refute has_element?(view, "[id^=project-calendar-sync] .ring-error")

      # Opting into the ring swaps the marker.
      PhoenixKitProjects.CalendarDisplay.put("late_marker", "ring")
      send(view.pid, {:projects, :assignment_updated, %{}})
      render(view)
      assert has_element?(view, "[id^=project-calendar-sync] .ring-error")
      refute has_element?(view, "[id^=project-calendar-sync] .cal-multiday-bar.pk-overdue")
    end

    test "the Overdue-only toggle hides while no bar is late", %{conn: conn, actor_uuid: actor} do
      project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => true})
      {:ok, _} = Projects.start_project(project)
      project = Projects.get_project!(project.uuid)

      future =
        fixture_task(%{
          "title" => "FutureBar-#{System.unique_integer([:positive])}",
          "estimated_duration" => 3,
          "estimated_duration_unit" => "weeks"
        })

      {:ok, _} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => future.uuid})

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      html = render(view)
      # The panel renders (there IS work to filter by person)...
      assert html =~ "assignee_search"
      # ...but the Overdue-only lens has nothing it could show.
      refute html =~ "toggle_overdue_only"
    end

    test "overdue only keeps late bars", %{conn: conn, actor_uuid: actor} do
      project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => true})
      # Started 5 days ago, but never before the 1st of this month: the grid
      # opens on the month the schedule is in progress around today, so a late
      # bar that sat wholly in the previous month (this ran in the first five days)
      # was filtered into a month the grid never showed. A one-hour task is
      # late the moment it is over, so the clamped start keeps it late too.
      now = DateTime.utc_now()
      month_start = DateTime.new!(Date.beginning_of_month(DateTime.to_date(now)), ~T[00:00:00])
      start = Enum.max([DateTime.add(now, -5 * 24 * 3600), month_start], DateTime)

      {:ok, _} = Projects.start_project(project, start)
      project = Projects.get_project!(project.uuid)

      late =
        fixture_task(%{
          "title" => "LateBar-#{System.unique_integer([:positive])}",
          "estimated_duration" => 1,
          "estimated_duration_unit" => "hours"
        })

      ontime =
        fixture_task(%{
          "title" => "OnTimeBar-#{System.unique_integer([:positive])}",
          "estimated_duration" => 3,
          "estimated_duration_unit" => "weeks"
        })

      {:ok, _} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => late.uuid})

      {:ok, _} =
        Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => ontime.uuid})

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      render(view)
      html = render_click(view, "toggle_overdue_only", %{})
      assert html =~ late.title
      refute html =~ ontime.title
      # Default marker: the overdue pattern (scoped — the injected <style>
      # text also contains the class name).
      assert has_element?(view, "[id^=project-calendar-sync] .pk-overdue")
    end
  end

  test "reloads on a projects PubSub broadcast (new assignment appears)", %{
    conn: conn,
    actor_uuid: actor
  } do
    {project, _a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    # The calendar shows one month, and where a new task lands in it depends on
    # today's date, so the reload is read off the Unassigned filter's count (a
    # new assignment has nobody on it) instead of off the grid.
    assert unassigned_count(render(view)) == 2

    t3 =
      fixture_task(%{
        "title" => "Late-added chore",
        "estimated_duration" => 1,
        "estimated_duration_unit" => "days"
      })

    {:ok, _} =
      Projects.create_assignment(%{"project_uuid" => project.uuid, "task_uuid" => t3.uuid})

    assert unassigned_count(render(view)) == 3
  end

  test "a project_deleted broadcast flashes and leaves the page", %{conn: conn, actor_uuid: actor} do
    {project, _a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    render(view)

    send(view.pid, {:projects, :project_deleted, %{uuid: project.uuid}})
    assert_redirect(view, Paths.projects())
  end

  test "picking an unknown person uuid is a no-op (no chip, view alive)", %{
    conn: conn,
    actor_uuid: actor
  } do
    {project, _a1, _a2} = started_project_with_tasks()

    {:ok, view, _html} =
      live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

    render(view)

    # scope_for_person/2 can't resolve the uuid → AssigneeFilter returns
    # :noop — no chip appears and nothing crashes.
    html = render_click(view, "assignee_pick", %{"uuid" => Ecto.UUID.generate()})
    refute html =~ "remove_assignee_person"
    assert Process.alive?(view.pid)
  end

  defp event_titles(view),
    do: Enum.map(:sys.get_state(view.pid).socket.assigns.events, & &1.title)

  defp unassigned_count(html) do
    [_, count] = Regex.run(~r/Unassigned\s*<span[^>]*>(\d+)<\/span>/, html)
    String.to_integer(count)
  end

  describe "what others change while the calendar is open" do
    setup do
      {project, _a1, _a2} = started_project_with_tasks()
      {:ok, _} = Extensions.enable(project, "events")
      {:ok, project: project}
    end

    defp meeting!(project) do
      at = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, event} =
        ProjectEvents.create(project, %{
          title: "Meet the client",
          starts_at: at,
          ends_at: DateTime.add(at, 3600),
          all_day: false
        })

      event
    end

    # The project's own events the page holds, by title.
    defp meetings(view) do
      for %{id: "event:" <> _, title: title} <-
            :sys.get_state(view.pid).socket.assigns[:events] || [],
          do: title
    end

    test "an event added, called off and taken away",
         %{conn: conn, actor_uuid: actor, project: project} do
      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive, session: view_session(project.uuid, actor))

      assert meetings(view) == []
      event = meeting!(project)
      assert meetings(view) == ["Meet the client"]

      {:ok, event} = ProjectEvents.cancel(event)
      assert meetings(view) == ["✕ Meet the client"]

      :ok = ProjectEvents.delete(event)
      assert meetings(view) == []
    end

    test "the group's grant that let the viewer in", %{conn: conn, project: project} do
      %{user: user, key: {"team", team_uuid}} = PhoenixKitProjects.AssigneeFixtures.worker!(:team)
      {:ok, grant} = PhoenixKitProjects.Grants.grant(project, "team", team_uuid, "viewer")

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive,
          session: %{"id" => project.uuid, "current_user_uuid" => user.uuid}
        )

      render(view)
      PhoenixKitProjects.Grants.revoke(grant.uuid)

      assert %{"error" => "You no longer have access to this project."} =
               assert_redirect(view, Paths.projects())
    end
  end
end
