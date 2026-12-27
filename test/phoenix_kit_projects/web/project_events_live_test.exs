defmodule PhoenixKitProjects.Web.ProjectEventsLiveTest do
  @moduledoc """
  The Events extension TAB, mounted the way the hub mounts it
  (`live_isolated` + the extension-tab session contract), plus the
  show-page tab-strip integration.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Extensions, ProjectEvents}
  alias PhoenixKitProjects.Test.Access
  alias PhoenixKitProjects.Web.ProjectEventsLive

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    conn = put_test_scope(conn, fake_scope())
    {:ok, conn: conn, project: fixture_project()}
  end

  # A writer re-asked at every write (`WebHelpers.tab_write?/5`): a real
  # account that may add events here, on a project with the tab on.
  defp writer!(project) do
    {:ok, user} =
      Auth.register_user(%{
        email: "events-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    Access.grant_projects!(user)
    {:ok, _} = Extensions.enable(project, "events")
    user.uuid
  end

  defp mount_tab(conn, project) do
    live_isolated(conn, ProjectEventsLive,
      session: %{
        "project_uuid" => project.uuid,
        "ext_key" => "events",
        "instance_key" => "default",
        "config" => %{},
        "current_user_uuid" => writer!(project),
        "can_write" => true,
        "locale" => "en"
      }
    )
  end

  defp mount_tab_readonly(conn, project) do
    live_isolated(conn, ProjectEventsLive,
      session: %{
        "project_uuid" => project.uuid,
        "ext_key" => "events",
        "instance_key" => "default",
        "config" => %{},
        "current_user_uuid" => Ecto.UUID.generate(),
        "can_write" => false,
        "locale" => "en"
      }
    )
  end

  test "a writer whose rights were taken away meanwhile writes nothing",
       %{conn: conn, project: project} do
    # The hub hands `can_write` once, at the tab's first mount, and keeps the
    # tab mounted: the write itself asks again.
    user_uuid = writer!(project)

    {:ok, view, _html} =
      live_isolated(conn, ProjectEventsLive,
        session: %{
          "project_uuid" => project.uuid,
          "ext_key" => "events",
          "instance_key" => "default",
          "config" => %{},
          "current_user_uuid" => user_uuid,
          "can_write" => true,
          "locale" => "en"
        }
      )

    user_uuid |> Auth.get_user() |> Access.revoke_all!()

    html =
      render_submit(view, "create_event", %{
        "title" => "Sprint review",
        "date" => "2026-08-20",
        "all_day" => "true"
      })

    assert html =~ "You don&#39;t have permission to change events."
    assert ProjectEvents.list_for_project(project.uuid) == []
  end

  test "the tab appears only when the events extension is enabled",
       %{conn: conn, project: project} do
    path = "/en/admin/projects/#{project.uuid}"

    {:ok, _view, html} = live(conn, path)
    refute html =~ "ext:events:events"

    {:ok, _} = Extensions.enable(project, "events")
    {:ok, _view, html} = live(conn, path)
    assert html =~ "ext:events:events"
  end

  test "renders the calendar, creates an all-day event through the modal",
       %{conn: conn, project: project} do
    {:ok, view, html} = mount_tab(conn, project)

    assert html =~ "Nothing scheduled."

    render_click(view, "open_new_event", %{})

    html =
      render_submit(view, "create_event", %{
        "title" => "Sprint review",
        "date" => "2026-08-20",
        "end_date" => "",
        "all_day" => "true",
        "start_time" => "",
        "end_time" => "",
        "location" => "Room 4",
        "description" => ""
      })

    assert [event] = ProjectEvents.list_for_project(project.uuid)
    assert event.title == "Sprint review"
    assert event.all_day
    assert event.location == "Room 4"
    assert DateTime.to_date(event.starts_at) == ~D[2026-08-20]

    # Upcoming list + the calendar chip both show it; flash confirms.
    assert html =~ "Event added."
    assert html =~ "Sprint review"
  end

  test "a timed event gets its HH:MM prefix on the grid",
       %{conn: conn, project: project} do
    {:ok, view, _} = mount_tab(conn, project)

    html =
      render_submit(view, "create_event", %{
        "title" => "Standup",
        "date" => "2026-08-21",
        "all_day" => "false",
        "start_time" => "09:30",
        "end_time" => "",
        "location" => "",
        "description" => ""
      })

    assert [event] = ProjectEvents.list_for_project(project.uuid)
    refute event.all_day
    assert event.starts_at == elem(DateTime.from_iso8601("2026-08-21T09:30:00Z"), 1)
    assert html =~ "09:30 Standup"
  end

  # "All day" comes ticked: a start time picked beside it was dropped in
  # silence, a timed event with no start time saved at 00:00, and a time that
  # did not read became midnight.
  describe "the event form's times" do
    defp submit_event(view, extra) do
      render_submit(
        view,
        "create_event",
        Map.merge(
          %{
            "title" => "Planning",
            "date" => "2026-08-22",
            "end_date" => "",
            "start_time" => "",
            "end_time" => "",
            "location" => "",
            "description" => ""
          },
          extra
        )
      )
    end

    test "a start time picked while All day is ticked makes the event timed",
         %{conn: conn, project: project} do
      {:ok, view, _} = mount_tab(conn, project)
      submit_event(view, %{"all_day" => "true", "start_time" => "09:30"})

      assert [event] = ProjectEvents.list_for_project(project.uuid)
      refute event.all_day
      assert event.starts_at == elem(DateTime.from_iso8601("2026-08-22T09:30:00Z"), 1)
    end

    test "a timed event without a start time is refused, not saved at midnight",
         %{conn: conn, project: project} do
      {:ok, view, _} = mount_tab(conn, project)
      html = submit_event(view, %{"all_day" => "false"})

      assert html =~ "Pick a start time, or tick All day."
      assert ProjectEvents.list_for_project(project.uuid) == []
    end

    test "a time that does not read is refused; an explicit 00:00 is a time",
         %{conn: conn, project: project} do
      {:ok, view, _} = mount_tab(conn, project)

      html = submit_event(view, %{"all_day" => "false", "start_time" => "27:00"})
      assert html =~ "A time could not be read; type it as 09:30."
      assert ProjectEvents.list_for_project(project.uuid) == []

      submit_event(view, %{"all_day" => "false", "start_time" => "00:00"})
      assert [event] = ProjectEvents.list_for_project(project.uuid)
      refute event.all_day
    end

    # An end date with no end time was read as 00:00 that day: on the start
    # day the event was refused as backwards, on a later day it ended as that
    # day began. Refused with a message instead (D8: no time is read as
    # midnight).
    test "a timed event with an end date but no end time is refused",
         %{conn: conn, project: project} do
      {:ok, view, _} = mount_tab(conn, project)

      for end_date <- ["2026-08-22", "2026-08-24"] do
        html =
          submit_event(view, %{
            "all_day" => "false",
            "start_time" => "09:00",
            "end_date" => end_date
          })

        assert html =~ "Pick an end time, or clear the end date."
        assert ProjectEvents.list_for_project(project.uuid) == []
      end

      submit_event(view, %{
        "all_day" => "false",
        "start_time" => "09:00",
        "end_date" => "2026-08-24",
        "end_time" => "17:00"
      })

      assert [event] = ProjectEvents.list_for_project(project.uuid)
      assert event.ends_at == elem(DateTime.from_iso8601("2026-08-24T17:00:00Z"), 1)
    end

    # With All day ticked and no start time, an end time typed alone was
    # dropped without a word.
    test "an end time without a start time is refused, not dropped",
         %{conn: conn, project: project} do
      {:ok, view, _} = mount_tab(conn, project)
      html = submit_event(view, %{"all_day" => "true", "end_time" => "17:00"})

      assert html =~ "An end time needs a start time. Pick one, or clear the end time."
      assert ProjectEvents.list_for_project(project.uuid) == []
    end

    test "an all-day event over several days still needs no times",
         %{conn: conn, project: project} do
      {:ok, view, _} = mount_tab(conn, project)
      submit_event(view, %{"all_day" => "true", "end_date" => "2026-08-24"})

      assert [event] = ProjectEvents.list_for_project(project.uuid)
      assert event.all_day
      assert DateTime.to_date(event.ends_at) == ~D[2026-08-24]
    end
  end

  test "the times are the site's clock, typed, and their parts are saved",
       %{conn: conn, project: project} do
    {:ok, view, _} = mount_tab(conn, project)
    html = render_click(view, "open_new_event", %{})

    # Not the browser's time field (it drew the device's 12/24-hour clock).
    refute html =~ ~s(type="time")
    assert has_element?(view, "input[name='start_time[time]']")
    assert has_element?(view, "input[name='end_time[time]']")

    render_submit(view, "create_event", %{
      "title" => "Fitting",
      "date" => "2026-08-21",
      "end_date" => "",
      "all_day" => "false",
      "start_time" => %{"time" => "14:15"},
      "end_time" => %{"time" => "15"},
      "location" => "",
      "description" => ""
    })

    assert [event] = ProjectEvents.list_for_project(project.uuid)
    assert event.starts_at == elem(DateTime.from_iso8601("2026-08-21T14:15:00Z"), 1)
    assert event.ends_at == elem(DateTime.from_iso8601("2026-08-21T15:00:00Z"), 1)
  end

  test "a backwards range is refused with a flash, nothing written",
       %{conn: conn, project: project} do
    {:ok, view, _} = mount_tab(conn, project)

    html =
      render_submit(view, "create_event", %{
        "title" => "Backwards",
        "date" => "2026-08-22",
        "end_date" => "2026-08-21",
        "all_day" => "true",
        "start_time" => "",
        "end_time" => "",
        "location" => "",
        "description" => ""
      })

    assert html =~ "The end must not be before the start."
    assert ProjectEvents.list_for_project(project.uuid) == []
  end

  # Panel round (Grok): three real defects pinned below.

  test "an all-day event TODAY stays in Upcoming all day", %{conn: conn, project: project} do
    {:ok, _} =
      ProjectEvents.create(project, %{
        title: "Company picnic",
        starts_at: DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC"),
        all_day: true
      })

    {:ok, _view, html} = mount_tab(conn, project)

    # It's the only event: if the midnight comparison dropped it, the
    # Upcoming section would fall back to the empty state.
    refute html =~ "Nothing scheduled."
    assert html =~ "Company picnic"
  end

  test "a timed end WITHOUT an end date persists on the start date",
       %{conn: conn, project: project} do
    {:ok, view, _} = mount_tab(conn, project)

    render_submit(view, "create_event", %{
      "title" => "Standup",
      "date" => "2026-08-21",
      "end_date" => "",
      "all_day" => "false",
      "start_time" => "09:00",
      "end_time" => "10:00",
      "location" => "",
      "description" => ""
    })

    assert [event] = ProjectEvents.list_for_project(project.uuid)
    assert event.ends_at == elem(DateTime.from_iso8601("2026-08-21T10:00:00Z"), 1)
  end

  test "a PubSub delete clears a stale open detail panel", %{conn: conn, project: project} do
    {:ok, event} =
      ProjectEvents.create(project, %{
        title: "Doomed",
        starts_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    {:ok, view, _} = mount_tab(conn, project)
    render_click(view, "select_event", %{"uuid" => event.uuid})
    assert has_element?(view, "dialog[id^=event-detail-]", "Doomed")

    # Another session deletes it; the broadcast must close the panel.
    :ok = ProjectEvents.delete(event)
    send(view.pid, {:projects, :project_event_deleted, %{uuid: project.uuid}})

    refute has_element?(view, "dialog[id^=event-detail-]")
  end

  test "can_write false hides the buttons and refuses forged writes",
       %{conn: conn, project: project} do
    {:ok, event} =
      ProjectEvents.create(project, %{
        title: "Kept",
        starts_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    {:ok, view, html} = mount_tab_readonly(conn, project)

    refute html =~ "New event"

    html =
      render_submit(view, "create_event", %{
        "title" => "Forged",
        "date" => "2026-08-25",
        "all_day" => "true"
      })

    assert html =~ "permission to change events"

    # A refused delete says so (it used to do nothing at all).
    html = render_click(view, "delete_event", %{"uuid" => event.uuid})
    assert length(ProjectEvents.list_for_project(project.uuid)) == 1
    assert html =~ "permission to change events"
  end

  test "detail panel opens from the upcoming list and delete removes the event",
       %{conn: conn, project: project} do
    {:ok, event} =
      ProjectEvents.create(project, %{
        title: "Kickoff",
        starts_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        location: "HQ"
      })

    {:ok, view, html} = mount_tab(conn, project)
    assert html =~ "Kickoff"

    html = render_click(view, "select_event", %{"uuid" => event.uuid})
    assert html =~ "HQ"

    html = render_click(view, "delete_event", %{"uuid" => event.uuid})
    assert html =~ "Event removed."
    assert ProjectEvents.list_for_project(project.uuid) == []
  end
end
