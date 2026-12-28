defmodule PhoenixKitProjects.Web.EventSliceTest do
  @moduledoc """
  The events slice (the panel's list, 2026-10-05): an event can be called off
  and put back on; an event that took place offers "Log what happened" (time
  on the project, linked to the event); the hub's "Add to project…" menu opens
  the Events tab with its form; the project's own Log time takes a day.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Extensions, Features, Ledger, ListMetrics, ProjectEvents, Projects}
  alias PhoenixKitProjects.Schemas.ProjectEvent
  alias PhoenixKitProjects.Test.{Access, Repo}
  alias PhoenixKitProjects.Web.{ProjectCalendarLive, ProjectEventsLive}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    project = fixture_project()
    {:ok, _} = Extensions.enable(project, "events")
    {:ok, conn: put_test_scope(conn, fake_scope()), project: project}
  end

  defp user! do
    {:ok, user} =
      Auth.register_user(%{
        email: "slice-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    Access.grant_projects!(user)
    user
  end

  defp mount_tab(conn, project, user, extra \\ %{}) do
    live_isolated(conn, ProjectEventsLive,
      session:
        Map.merge(
          %{
            "project_uuid" => project.uuid,
            "ext_key" => "events",
            "instance_key" => "default",
            "config" => %{},
            "current_user_uuid" => user.uuid,
            "can_write" => true,
            "locale" => "en"
          },
          extra
        )
    )
  end

  defp past_meeting!(project) do
    start = DateTime.utc_now() |> DateTime.add(-3 * 3600) |> DateTime.truncate(:second)

    {:ok, event} =
      ProjectEvents.create(project, %{
        title: "Client meeting",
        all_day: false,
        starts_at: start,
        ends_at: DateTime.add(start, 90 * 60)
      })

    event
  end

  defp attr_values(html, name) do
    ~r/#{name}="([^"]*)"/ |> Regex.scan(html) |> Enum.map(fn [_, value] -> value end)
  end

  defp logged?(action, actor_uuid) do
    import Ecto.Query

    Repo.exists?(
      from(e in Entry,
        where: e.action == ^action and e.actor_uuid == ^actor_uuid
      )
    )
  end

  describe "called off" do
    test "cancel keeps the row, marks it, logs it; restore puts it back", %{project: project} do
      event = past_meeting!(project)

      actor = Ecto.UUID.generate()
      assert {:ok, cancelled} = ProjectEvents.cancel(event, actor_uuid: actor)
      assert ProjectEvent.cancelled?(cancelled)
      assert logged?("projects.event_cancelled", actor)
      assert ProjectEvents.get(project.uuid, event.uuid).cancelled_at
      # Twice is still once.
      assert {:ok, ^cancelled} = ProjectEvents.cancel(cancelled)

      assert ProjectEvents.list_for_project(project.uuid, cancelled: false) == []
      assert [_] = ProjectEvents.list_for_project(project.uuid)

      assert {:ok, back} = ProjectEvents.restore(cancelled, actor_uuid: actor)
      refute ProjectEvent.cancelled?(back)
      assert logged?("projects.event_restored", actor)
      assert [_] = ProjectEvents.list_for_project(project.uuid, cancelled: false)
    end

    test "the tab calls an event off and back on; a called-off one leaves Upcoming",
         %{conn: conn, project: project} do
      {:ok, event} =
        ProjectEvents.create(project, %{
          title: "Site visit",
          starts_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
        })

      {:ok, view, _html} = mount_tab(conn, project, user!())
      upcoming = element(view, "button[phx-click=select_event]", "Site visit")
      assert has_element?(upcoming)

      render_click(view, "select_event", %{"uuid" => event.uuid})
      html = render_click(view, "cancel_event", %{"uuid" => event.uuid})

      assert html =~ "Event called off."
      assert html =~ "✕ Site visit"
      assert ProjectEvents.get(project.uuid, event.uuid).cancelled_at
      refute has_element?(upcoming)

      html = render_click(view, "restore_event", %{"uuid" => event.uuid})
      assert html =~ "Event is back on."
      refute ProjectEvents.get(project.uuid, event.uuid).cancelled_at
      assert has_element?(upcoming)
    end

    test "a called-off event is not the project's next event on the list", %{project: project} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, first} =
        ProjectEvents.create(project, %{title: "First", starts_at: DateTime.add(now, 86_400)})

      {:ok, second} =
        ProjectEvents.create(project, %{title: "Second", starts_at: DateTime.add(now, 172_800)})

      assert ListMetrics.load([project], [:events]).events[project.uuid] == first.starts_at

      {:ok, _} = ProjectEvents.cancel(first)
      assert ListMetrics.load([project], [:events]).events[project.uuid] == second.starts_at

      {:ok, _} = ProjectEvents.cancel(second)
      refute Map.has_key?(ListMetrics.load([project], [:events]).events, project.uuid)
    end

    test "the project calendar marks a called-off event and follows the events' broadcasts",
         %{conn: conn, project: project} do
      user = user!()
      {:ok, _} = PhoenixKitProjects.Members.add_member(project.uuid, user.uuid, role: "member")
      at = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, event} =
        ProjectEvents.create(project, %{
          title: "Site visit",
          all_day: false,
          starts_at: at,
          ends_at: DateTime.add(at, 3600)
        })

      {:ok, view, _html} =
        live_isolated(conn, ProjectCalendarLive,
          session: %{"id" => project.uuid, "current_user_uuid" => user.uuid}
        )

      drawn = fn ->
        render(view)

        Enum.find(
          :sys.get_state(view.pid).socket.assigns.events,
          &(&1.id == "event:" <> event.uuid)
        )
      end

      assert %{title: "Site visit", color: "bg-info"} = drawn.()

      # `cancel/2` broadcasts `:project_event_updated`; the calendar reads again.
      {:ok, _} = ProjectEvents.cancel(event)
      assert %{title: "✕ Site visit", color: "bg-neutral"} = drawn.()

      :ok = ProjectEvents.delete(ProjectEvents.get(project.uuid, event.uuid))
      assert drawn.() == nil
    end

    test "a reader cannot call an event off", %{conn: conn, project: project} do
      event = past_meeting!(project)
      {:ok, view, _} = mount_tab(conn, project, user!(), %{"can_write" => false})
      render_click(view, "cancel_event", %{"uuid" => event.uuid})
      refute ProjectEvents.get(project.uuid, event.uuid).cancelled_at
    end
  end

  describe "log what happened" do
    setup %{project: project} do
      {:ok, _} = Features.set_flags(project, %{"project_time" => true})
      :ok
    end

    test "a past event offers it, prefilled; the entry is linked to the event",
         %{conn: conn, project: project} do
      event = past_meeting!(project)
      user = user!()
      {:ok, view, _} = mount_tab(conn, project, user)

      html = render_click(view, "select_event", %{"uuid" => event.uuid})
      assert html =~ "Log what happened"

      html = render_click(view, "open_event_log", %{})
      assert html =~ ~s(value="Client meeting")
      # The event's own length, 90 minutes, as the duration field writes it.
      assert has_element?(view, ~s(#event-log-form-#{event.uuid} input[value="1.5"]))

      assert has_element?(
               view,
               ~s(#event-log-form-#{event.uuid} option[value="hours"][selected])
             )

      html =
        view
        |> form("#event-log-form-#{event.uuid}", %{
          "duration" => %{"amount" => "45", "unit" => "minutes"},
          "note" => "Went well"
        })
        |> render_submit()

      assert html =~ "Time logged."

      assert [entry] = Ledger.list_entries(project.uuid, metadata: %{"event_uuid" => event.uuid})
      assert Decimal.equal?(entry.amount, 45)
      assert entry.actor_uuid == user.uuid
      assert DateTime.compare(entry.started_at, event.starts_at) == :eq
      # The detail lists what was logged on it.
      assert html =~ "Went well"
    end

    test "not for an event still to come, nor for one called off", %{conn: conn, project: project} do
      {:ok, future} =
        ProjectEvents.create(project, %{
          title: "Later",
          all_day: false,
          starts_at: DateTime.add(DateTime.utc_now(), 7200, :second)
        })

      past = past_meeting!(project)
      {:ok, _} = ProjectEvents.cancel(past)
      {:ok, view, _} = mount_tab(conn, project, user!())

      refute render_click(view, "select_event", %{"uuid" => future.uuid}) =~ "Log what happened"
      refute render_click(view, "select_event", %{"uuid" => past.uuid}) =~ "Log what happened"

      render_click(view, "log_event_time", %{
        "uuid" => past.uuid,
        "duration" => %{"amount" => "30", "unit" => "minutes"}
      })

      assert Ledger.list_entries(project.uuid, metadata: %{"event_uuid" => past.uuid}) == []
    end

    test "not while the project keeps no time on itself", %{conn: conn, project: project} do
      {:ok, _} = Features.set_flags(project, %{"project_time" => false})
      event = past_meeting!(project)
      {:ok, view, _} = mount_tab(conn, project, user!())
      refute render_click(view, "select_event", %{"uuid" => event.uuid}) =~ "Log what happened"
    end

    test "the offer follows the project's features while the tab is open",
         %{conn: conn, project: project} do
      {:ok, _} = Features.set_flags(project, %{"project_time" => false})
      event = past_meeting!(project)
      {:ok, view, _} = mount_tab(conn, project, user!())
      refute render_click(view, "select_event", %{"uuid" => event.uuid}) =~ "Log what happened"

      # Switched on elsewhere: the broadcast reaches the tab, which reads the
      # project again rather than the one it was mounted with.
      {:ok, _} = Features.set_flags(Projects.get_project(project.uuid), %{"project_time" => true})
      assert render(view) =~ "Log what happened"

      {:ok, _} =
        Features.set_flags(Projects.get_project(project.uuid), %{"project_time" => false})

      refute render(view) =~ "Log what happened"
    end

    test "an all-day event: offered once its day is over, logged on that day",
         %{conn: conn, project: project} do
      day = Date.add(Date.utc_today(), -3)

      {:ok, past} =
        ProjectEvents.create(project, %{
          title: "Fair",
          all_day: true,
          starts_at: DateTime.new!(day, ~T[00:00:00], "Etc/UTC")
        })

      {:ok, ahead} =
        ProjectEvents.create(project, %{
          title: "Next fair",
          all_day: true,
          starts_at: DateTime.new!(Date.add(Date.utc_today(), 3), ~T[00:00:00], "Etc/UTC")
        })

      {:ok, view, _} = mount_tab(conn, project, user!())
      refute render_click(view, "select_event", %{"uuid" => ahead.uuid}) =~ "Log what happened"
      assert render_click(view, "select_event", %{"uuid" => past.uuid}) =~ "Log what happened"

      render_click(view, "log_event_time", %{
        "uuid" => past.uuid,
        "duration" => %{"amount" => "2", "unit" => "hours"}
      })

      assert [entry] = Ledger.list_entries(project.uuid, metadata: %{"event_uuid" => past.uuid})
      assert DateTime.to_date(entry.ended_at) == day
    end

    test "an all-day event's day is over by the viewer's date, as Upcoming judges it",
         %{conn: conn, project: project} do
      # A viewer whose date is not UTC's right now: a day ahead in the second
      # half of the UTC day, a day behind in the first.
      {zone, viewer_today} =
        if DateTime.utc_now().hour >= 12,
          do: {"12", Date.add(Date.utc_today(), 1)},
          else: {"-12", Date.add(Date.utc_today(), -1)}

      user = user!() |> Ecto.Changeset.change(user_timezone: zone) |> Repo.update!()

      all_day! = fn title, date ->
        {:ok, e} =
          ProjectEvents.create(project, %{
            title: title,
            all_day: true,
            starts_at: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
          })

        e
      end

      yesterday = all_day!.("Their yesterday", Date.add(viewer_today, -1))
      today = all_day!.("Their today", viewer_today)

      {:ok, view, html} = mount_tab(conn, project, user)
      # Upcoming holds the one on the viewer's today, not the one before it.
      assert html =~ "Their today"
      refute has_element?(view, "button[phx-click=select_event]", "Their yesterday")

      # And the offer is the other way round: never both, never neither.
      refute render_click(view, "select_event", %{"uuid" => today.uuid}) =~ "Log what happened"

      assert render_click(view, "select_event", %{"uuid" => yesterday.uuid}) =~
               "Log what happened"
    end
  end

  test "an \"add\" intent mounts the tab with the new-event form open",
       %{conn: conn, project: project} do
    {:ok, _view, html} = mount_tab(conn, project, user!(), %{"intent" => "add"})
    assert html =~ "new-event-form-#{project.uuid}"

    {:ok, _view, html} =
      mount_tab(conn, project, user!(), %{"intent" => "add", "can_write" => false})

    refute html =~ "new-event-form-#{project.uuid}"
  end

  describe "a project archived or restored under an open tab" do
    defp new_event?(view), do: has_element?(view, "[phx-click=open_new_event]")

    test "the buttons go and come back", %{conn: conn, project: project} do
      {:ok, view, _html} = mount_tab(conn, project, user!())
      assert new_event?(view)

      {:ok, archived} = Projects.archive_project(project)
      refute new_event?(view)

      {:ok, _} = Projects.unarchive_project(archived)
      assert new_event?(view)
    end

    test "opened on an archived project, it follows the restoring", %{
      conn: conn,
      project: project
    } do
      {:ok, archived} = Projects.archive_project(project)
      page = %{"can_write" => false, "can_write_restored" => true}
      {:ok, view, _html} = mount_tab(conn, archived, user!(), page)
      refute new_event?(view)

      {:ok, _} = Projects.unarchive_project(archived)
      assert new_event?(view)
    end

    # The page answers by the role the viewer acts under, the tab only by the
    # account, which may hold a stronger one.
    test "who acts under a narrower role than they hold gains nothing by the restoring",
         %{conn: conn, project: project} do
      {:ok, project} =
        Projects.update_project(project, %{
          "settings" => Map.put(project.settings, "authz", %{"create_tasks" => "managers"})
        })

      {:ok, archived} = Projects.archive_project(project)
      user!()
      strong = user!()
      member = PhoenixKitProjects.AssigneeFixtures.user!("manager")

      for {user, role, expected} <- [{strong, "viewer", false}, {member, "manager", true}] do
        {:ok, _} = PhoenixKitProjects.Members.add_member(archived, user.uuid, role: role)
        scope = PhoenixKitProjects.AssigneeFixtures.worker_scope(user)

        {:ok, page, _html} =
          conn |> put_test_scope(scope) |> live("/en/admin/projects/#{archived.uuid}/events")

        tab = Enum.find(live_children(page), &(&1.module == ProjectEventsLive))
        refute new_event?(tab)

        {:ok, _} = Projects.unarchive_project(Projects.get_project(archived.uuid))
        assert {role, new_event?(tab)} == {role, expected}
        {:ok, _} = Projects.archive_project(Projects.get_project(archived.uuid))
      end
    end

    test "restoring gives nothing to who had no right, nor to nobody",
         %{conn: conn, project: project} do
      {:ok, project} =
        Projects.update_project(project, %{
          "settings" => Map.put(project.settings, "authz", %{"create_tasks" => "managers"})
        })

      {:ok, archived} = Projects.archive_project(project)
      # The first account of a site is its Owner, who may do anything.
      user!()
      reader = PhoenixKitProjects.AssigneeFixtures.user!("reader")
      {:ok, _} = PhoenixKitProjects.Members.add_member(archived, reader.uuid, role: "viewer")
      {:ok, view, _html} = mount_tab(conn, archived, reader, %{"can_write" => false})

      {:ok, nobodys, _html} =
        mount_tab(conn, archived, reader, %{
          "can_write" => false,
          "can_write_restored" => true,
          "current_user_uuid" => nil
        })

      {:ok, _} = Projects.unarchive_project(archived)
      refute new_event?(view)
      refute new_event?(nobodys)
    end

    test "a tab the page handed no right stays without on a live project",
         %{conn: conn, project: project} do
      {:ok, view, _html} = mount_tab(conn, project, user!(), %{"can_write" => false})
      {:ok, archived} = Projects.archive_project(project)
      {:ok, _} = Projects.unarchive_project(archived)
      refute new_event?(view)
    end
  end

  describe "the project page" do
    test "\"Add to project…\" offers an event and opens the Events tab with its form",
         %{conn: conn, project: project} do
      {:ok, view, html} = live(conn, "/en/admin/projects/#{project.uuid}")
      assert html =~ "Add to project…"

      html =
        view
        |> element(~s(#project-add-menu-#{project.uuid} button[phx-click="add_via_tab"]))
        |> render_click()

      assert html =~ "new-event-form-#{project.uuid}"
    end

    test "a forged pick of a tab that offers no add does nothing", %{conn: conn, project: project} do
      {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}")
      html = render_click(view, "add_via_tab", %{"tab" => "ext:nope:nope"})
      refute html =~ "new-event-form-#{project.uuid}"
    end

    test "a viewer who may not add events is not offered one, and a forged pick does nothing",
         %{conn: conn, project: project} do
      add = ~s(#project-add-menu-#{project.uuid} button[phx-click="add_via_tab"])

      # The real tab's id, as the page hands it to someone who may add.
      {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}")
      [tab_id] = view |> element(add) |> render() |> attr_values("phx-value-tab")

      # Adding is for managers here; the reader is a plain viewer, no site admin.
      {:ok, project} =
        PhoenixKitProjects.Authz.set_overrides(project, %{"create_tasks" => "managers"})

      {:ok, reader} =
        Auth.register_user(%{
          email: "reader-#{System.unique_integer([:positive])}@example.com",
          password: "ValidPassword123!"
        })

      {:ok, _} = PhoenixKitProjects.Members.add_member(project, reader.uuid, role: "viewer")
      scope = fake_scope(user_uuid: reader.uuid, permissions: ["projects"])

      {:ok, view, _} =
        conn |> put_test_scope(scope) |> live("/en/admin/projects/#{project.uuid}")

      refute has_element?(view, add)

      html = render_click(view, "add_via_tab", %{"tab" => tab_id})
      refute html =~ "new-event-form-#{project.uuid}"
    end

    test "Log time takes the day the work was done, never a later one",
         %{conn: conn, project: project} do
      {:ok, _} = Features.set_flags(project, %{"project_time" => true})
      project = Projects.get_project(project.uuid)
      {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}")

      render_click(view, "open_log_time", %{})
      yesterday = Date.add(Date.utc_today(), -1)

      view
      |> form("#work-entry-form-#{project.uuid}", %{
        "duration" => %{"amount" => "20", "unit" => "minutes"},
        "date" => Date.to_iso8601(yesterday)
      })
      |> render_submit()

      assert [entry] = Ledger.list_entries(project.uuid)
      assert DateTime.to_date(entry.ended_at) == yesterday

      render_click(view, "open_log_time", %{})

      html =
        view
        |> form("#work-entry-form-#{project.uuid}", %{
          "duration" => %{"amount" => "20", "unit" => "minutes"},
          "date" => Date.to_iso8601(Date.add(Date.utc_today(), 2))
        })
        |> render_submit()

      assert html =~ "The day cannot be in the future."
      assert length(Ledger.list_entries(project.uuid)) == 1
    end
  end
end
