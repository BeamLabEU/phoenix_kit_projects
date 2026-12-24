defmodule PhoenixKitProjects.Web.RouteLayoutLiveTest do
  @moduledoc """
  The pages that draw `ScheduleLayout`, on a started project whose steps go one
  after another: a step done long ago stands on its own days, not where the plan
  put it, and a late step is late there as it is on the project page.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{CalendarDisplay, Features, L10n, Projects, ScheduleLayout}
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.{ProjectCalendarLive, ProjectGanttLive}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user = user!("reader")

    project = fixture_project(%{"start_mode" => "immediate", "counts_weekends" => "true"})
    {:ok, project} = Features.set_flags(project, %{"strict_order" => true})
    {:ok, project} = Projects.start_project(project, ago(20))
    done = days!(project, "Survey", 2)
    open = days!(project, "Drawings", 10)

    from(a in Assignment, where: a.uuid == ^done.uuid)
    |> Repo.update_all(set: [status: "done", completed_at: ago(3), started_at: ago(4)])

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid)),
     session: %{
       "id" => project.uuid,
       "current_user_uuid" => user.uuid
     },
     project: project,
     done: done,
     open: open}
  end

  defp ago(days),
    do: DateTime.utc_now() |> DateTime.add(-days * 86_400) |> DateTime.truncate(:second)

  defp days!(project, title, n) do
    task!(project, title, [], %{"estimated_duration" => n, "estimated_duration_unit" => "days"})
  end

  test "the timeline and the calendar tab draw it", ctx do
    for page <- [ProjectGanttLive, ProjectCalendarLive] do
      {:ok, view, _} = live_isolated(ctx.conn, page, session: ctx.session)
      html = render(view)
      assert html =~ "Survey"
      assert html =~ "Drawings"
    end
  end

  test "a list of projects gets the same days, and the late step is late", ctx do
    now = DateTime.utc_now() |> DateTime.to_naive()

    {events, meta} =
      [Projects.get_project(ctx.project.uuid)]
      |> ScheduleLayout.trees()
      |> CalendarDisplay.calendar_items()
      |> CalendarDisplay.task_events(L10n.current_content_lang(), "0", now: now)

    done = Enum.find(events, &(&1.id == ctx.done.uuid))
    assert Date.compare(as_date(done.start), DateTime.to_date(ago(4))) == :eq

    refute meta[ctx.done.uuid].late
    assert meta[ctx.open.uuid].late
  end

  defp as_date(%Date{} = d), do: d
  defp as_date(%NaiveDateTime{} = t), do: NaiveDateTime.to_date(t)
end
