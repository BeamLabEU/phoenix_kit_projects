defmodule PhoenixKitProjects.Web.EmbedGatesTest do
  @moduledoc """
  Every embeddable page, mounted with a forged session for someone who only
  has a task in one project and no `projects` permission. Any of them can be
  opened from a project page on My Projects, so each asks for itself: what
  such a viewer may not open is neither shown nor answered to their events.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Extensions, Features, Ledger, Members, Projects, QueryCounter}
  alias PhoenixKitProjects.StatusFixtures
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web, as: W

  setup do
    ctx = tree!(:person)
    tag = uniq()

    other = fixture_project(%{"name" => "Secretproject#{tag}"})
    stranger = person!(user!("stranger"), %{name: "Secretperson#{tag}"})
    theirs = task!(other, "Secrettask#{tag}", [{"person", stranger.uuid}])

    template = fixture_template(%{"name" => "Secrettemplate#{tag}"})
    in_template = task!(template, "Secretstep#{tag}")

    {:ok, library} = Projects.create_task(%{"title" => "Secretlibrary#{tag}"})

    Map.merge(ctx, %{
      other: other,
      theirs: theirs,
      template: template,
      in_template: in_template,
      library: library,
      stranger: stranger,
      tag: tag
    })
  end

  defp embed(conn, ctx, lv, session) do
    session =
      Map.merge(
        %{
          "mode" => "emit",
          "pubsub_topic" => "gates-#{uniq()}",
          "frame_ref" => 1,
          "current_user_uuid" => ctx.user.uuid
        },
        session
      )

    live_isolated(put_test_scope(conn, fake_scope(permissions: [], roles: [])), lv,
      session: session
    )
  end

  defp picked(view),
    do: Enum.map(:sys.get_state(view.pid).socket.assigns.assignee_selected, & &1.uuid)

  defp secrets(html), do: Regex.scan(~r/Secret[a-z]+\d+/, html) |> List.flatten() |> Enum.uniq()

  defp pages(ctx) do
    [
      {W.OverviewLive, %{}},
      {W.ProjectsLive, %{}},
      {W.TemplatesLive, %{}},
      {W.TasksLive, %{}},
      {W.TasksLive, %{"view" => "groups"}},
      {W.ProjectShowLive, %{"id" => ctx.other.uuid}},
      {W.ProjectShowLive, %{"id" => ctx.template.uuid}},
      {W.ProjectGanttLive, %{"id" => ctx.other.uuid}},
      {W.ProjectGanttLive, %{"id" => ctx.template.uuid}},
      {W.ProjectCalendarLive, %{"id" => ctx.other.uuid}},
      {W.ProjectCalendarLive, %{"id" => ctx.template.uuid}},
      {W.ProjectFormLive, %{"live_action" => "new"}},
      {W.ProjectFormLive, %{"live_action" => "edit", "id" => ctx.other.uuid}},
      {W.ProjectFormLive, %{"live_action" => "edit", "id" => ctx.template.uuid}},
      {W.TaskFormLive, %{"live_action" => "edit", "id" => ctx.library.uuid}},
      {W.TemplateFormLive, %{"live_action" => "new"}},
      {W.TemplateFormLive, %{"live_action" => "edit", "id" => ctx.template.uuid}},
      {W.AssignmentFormLive, %{"live_action" => "new", "project_id" => ctx.other.uuid}},
      {W.AssignmentFormLive, %{"live_action" => "new", "project_id" => ctx.template.uuid}},
      {W.AssignmentFormLive,
       %{"live_action" => "edit", "project_id" => ctx.other.uuid, "id" => ctx.theirs.uuid}},
      {W.AssignmentFormLive,
       %{
         "live_action" => "edit",
         "project_id" => ctx.template.uuid,
         "id" => ctx.in_template.uuid
       }},
      # A foreign task named under the viewer's own project.
      {W.AssignmentFormLive,
       %{"live_action" => "edit", "project_id" => ctx.route.uuid, "id" => ctx.theirs.uuid}},
      {W.AssignmentViewLive, %{"project_id" => ctx.other.uuid, "id" => ctx.theirs.uuid}},
      {W.AssignmentViewLive, %{"project_id" => ctx.template.uuid, "id" => ctx.in_template.uuid}},
      {W.AssignmentViewLive, %{"project_id" => ctx.route.uuid, "id" => ctx.theirs.uuid}}
    ]
  end

  test "no page shows a forged session's record, or a list it may not", %{conn: conn} = ctx do
    open =
      for {lv, session} <- pages(ctx),
          {:ok, view, html} = embed(conn, ctx, lv, session),
          found = secrets(html <> render(view)),
          found != [],
          do: {lv, session["live_action"], found}

    assert open == []
  end

  describe "the events of a page that lists or searches" do
    test "the overview counts no library and finds no one outside the viewer's projects",
         %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.OverviewLive, %{})

      assert Projects.count_templates() > 0
      refute has_element?(view, "div.text-xl.font-bold", ~r/[1-9]/)

      render_click(view, "assignee_search", %{"q" => ""})
      assert_push_event(view, "assignee_results", %{results: rows})
      refute Enum.any?(rows, &(&1.uuid == ctx.stranger.uuid))
    end

    test "a forged pick names no one outside the viewer's projects", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.OverviewLive, %{})

      render_click(view, "assignee_pick", %{"uuid" => ctx.stranger.uuid})
      assert picked(view) == []

      # Someone on a task of a project the viewer is a member of still is.
      {:ok, _} = Members.add_member(ctx.route, ctx.user.uuid, role: "member")
      {:ok, view, _} = embed(conn, ctx, W.OverviewLive, %{})
      render_click(view, "assignee_pick", %{"uuid" => ctx.person.uuid})
      assert picked(view) == [ctx.person.uuid]
    end

    test "a refused calendar finds no one", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.ProjectCalendarLive, %{"id" => ctx.other.uuid})
      render_click(view, "assignee_search", %{"q" => ""})

      refute_push_event(view, "assignee_results", %{results: [_ | _]})
    end

    test "a refused new-project form previews no template", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.ProjectFormLive, %{"live_action" => "new"})

      html =
        render_change(view, "validate", %{
          "project" => %{"name" => "x"},
          "template_uuid" => ctx.template.uuid
        })

      assert secrets(html) == []
    end
  end

  test "a refused project or template form reads no list of its choices", %{conn: conn} = ctx do
    StatusFixtures.seed_shared_status_entity!()

    held =
      for {lv, session} <- [
            {W.ProjectFormLive, %{"live_action" => "new"}},
            {W.ProjectFormLive, %{"live_action" => "edit", "id" => ctx.other.uuid}},
            {W.ProjectFormLive, %{"live_action" => "edit"}},
            {W.TemplateFormLive, %{"live_action" => "new"}},
            {W.TemplateFormLive, %{"live_action" => "edit", "id" => ctx.template.uuid}}
          ],
          {:ok, view, _} = embed(conn, ctx, lv, session),
          assigns = :sys.get_state(view.pid).socket.assigns,
          key <- [
            :participant_people,
            :team_options,
            :department_options,
            :status_entities,
            :status_preview
          ],
          assigns[key] not in [nil, []],
          do: {lv, session["live_action"], key}

    assert held == []
  end

  describe "a refused add-task form" do
    setup %{conn: conn} = ctx do
      {:ok, view, _} =
        embed(conn, ctx, W.AssignmentFormLive, %{
          "live_action" => "new",
          "project_id" => ctx.other.uuid
        })

      {:ok, view: view}
    end

    test "holds no library, team or department", %{view: view} do
      assigns = :sys.get_state(view.pid).socket.assigns

      for key <- [:library_tasks, :task_options, :team_options, :department_options],
          do: assert(assigns[key] == [], inspect(key))
    end

    test "does not open the library tab", %{view: view} do
      assert_unanswered(view, "set_task_mode", %{"tab" => "existing"})
    end

    test "takes no tick on a library task", %{view: view} = ctx do
      assert_unanswered(view, "library_toggle", %{"uuid" => ctx.library.uuid})
    end

    test "suggests no library task for a typed title", %{view: view} do
      assert_unanswered(view, "validate", %{
        "assignment" => %{"description" => "x"},
        "task" => %{"title" => "Secretlibrary"},
        "task_mode" => "new"
      })
    end
  end

  # An event a sealed page would otherwise act on, per refused page.
  defp refusals(ctx) do
    missing = Ecto.UUID.generate()

    [
      {W.ProjectShowLive, %{"id" => ctx.other.uuid}, "side_panel_wide", %{"wide" => true}},
      {W.ProjectShowLive, %{"id" => missing}, "side_panel_wide", %{"wide" => true}},
      {W.ProjectShowLive, %{}, "side_panel_wide", %{"wide" => true}},
      {W.ProjectGanttLive, %{"id" => ctx.other.uuid}, "toggle_subproject", %{"event-id" => "x"}},
      {W.ProjectGanttLive, %{"id" => missing}, "toggle_subproject", %{"event-id" => "x"}},
      {W.ProjectCalendarLive, %{"id" => ctx.other.uuid}, "toggle_unassigned", %{}},
      {W.ProjectCalendarLive, %{"id" => missing}, "toggle_unassigned", %{}},
      {W.AssignmentViewLive, %{"project_id" => ctx.other.uuid, "id" => ctx.theirs.uuid},
       "toggle_desc", %{}},
      {W.TaskFormLive, %{"live_action" => "edit", "id" => ctx.library.uuid}, "validate",
       %{"task" => %{"title" => "Typed"}}},
      {W.TaskFormLive, %{"live_action" => "new"}, "validate", %{"task" => %{"title" => "Typed"}}},
      {W.TemplateFormLive, %{"live_action" => "new"}, "validate",
       %{"project" => %{"name" => "Typed"}}},
      {W.TemplateFormLive, %{"live_action" => "edit", "id" => ctx.template.uuid}, "validate",
       %{"project" => %{"name" => "Typed"}}},
      {W.ProjectFormLive, %{"live_action" => "new"}, "validate",
       %{"project" => %{"name" => "Typed"}}},
      {W.ProjectFormLive, %{"live_action" => "edit", "id" => ctx.other.uuid}, "validate",
       %{"project" => %{"name" => "Typed"}}},
      {W.ProjectFormLive, %{"live_action" => "edit"}, "validate",
       %{"project" => %{"name" => "Typed"}}},
      {W.AssignmentFormLive, %{"live_action" => "new", "project_id" => ctx.other.uuid},
       "library_search", %{"library_q" => "a"}},
      {W.AssignmentFormLive,
       %{"live_action" => "edit", "project_id" => ctx.other.uuid, "id" => ctx.theirs.uuid},
       "library_search", %{"library_q" => "a"}},
      {W.AssignmentFormLive,
       %{"live_action" => "edit", "project_id" => ctx.route.uuid, "id" => ctx.theirs.uuid},
       "library_search", %{"library_q" => "a"}}
    ]
  end

  test "no refused page acts on a later event", %{conn: conn} = ctx do
    answered =
      for {lv, session, event, params} <- refusals(ctx),
          {:ok, view, _} = embed(conn, ctx, lv, session),
          not unanswered?(view, event, params),
          do: {lv, session["live_action"], event}

    assert answered == []
  end

  # A component's events run past the page's hooks, sealed or not (the editor
  # asks the page for mention matches), so a refused page renders none.
  test "a refused page holds no component", %{conn: conn} = ctx do
    holding =
      for {lv, session, _event, _params} <- refusals(ctx),
          {:ok, view, _} = embed(conn, ctx, lv, session),
          components(view) != %{},
          do: {lv, session["live_action"]}

    assert holding == []
  end

  describe "a page refused after it opened" do
    # The page's own refusal, not the access guard's (whose event hook would
    # halt these without a seal): the project's task list is switched off.
    test "takes no further event: the task view", %{conn: conn} = ctx do
      {:ok, view, _} =
        embed(conn, ctx, W.AssignmentViewLive, %{
          "project_id" => ctx.block.uuid,
          "id" => ctx.mine.uuid
        })

      refute unanswered?(view, "toggle_desc", %{})

      {:ok, _} = Extensions.disable(ctx.block, "tasks")
      send(view.pid, {:projects, :project_updated, %{uuid: ctx.block.uuid}})
      assert :sys.get_state(view.pid).socket.assigns.not_found?

      assert_unanswered(view, "toggle_desc", %{})
    end

    test "takes no further event: the project page", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.block.uuid})

      refute unanswered?(view, "side_panel_wide", %{"wide" => true})
      unassign_and_tell(view, ctx)

      assert :sys.get_state(view.pid).socket.assigns.flash["error"] ==
               "You no longer have access to this project."

      assert_unanswered(view, "side_panel_wide", %{"wide" => false})
    end

    test "holds no component and no task: the task view", %{conn: conn} = ctx do
      PhoenixKitProjects.DataCase.with_comments_module()

      {:ok, view, _} =
        embed(conn, ctx, W.AssignmentViewLive, %{
          "project_id" => ctx.block.uuid,
          "id" => ctx.mine.uuid
        })

      assert components(view) != %{}
      assert render(view) =~ "task-view-#{ctx.mine.uuid}"

      unassign_and_tell(view, ctx)

      assert components(view) == %{}
      refute render(view) =~ "task-view-#{ctx.mine.uuid}"
    end

    test "holds no component and no task: the project page", %{conn: conn} = ctx do
      PhoenixKitProjects.DataCase.with_comments_module()
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.block.uuid})
      assert render(view) =~ "Others "

      unassign_and_tell(view, ctx)

      refute render(view) =~ "Others "
      assert components(view) == %{}
    end

    # LiveView keeps a component that is no longer drawn until the browser says
    # it has let it go, and answers it until then. This client never says so.
    test "takes no comment from a client that keeps the box, and shows it none",
         %{conn: conn} do
      PhoenixKitProjects.DataCase.with_comments_module()
      {:ok, _} = PhoenixKit.Settings.update_setting("comments_rich_text", "false")

      for {lv, type, open} <- [
            {W.AssignmentViewLive, "assignment", [{"activity_tab", %{"tab" => "comments"}}]},
            {W.AssignmentViewLive, PhoenixKitProjects.TaskNotes.resource_type(),
             [{"activity_tab", %{"tab" => "notes"}}]},
            {W.ProjectShowLive, "project", [{"switch_tab", %{"tab" => "comments"}}]},
            {W.ProjectShowLive, "project",
             [
               {"side_panel_toggle", %{}},
               {"side_panel_view", %{"view" => "discussion"}},
               {"side_panel_wide", %{"wide" => true}}
             ]}
          ] do
        ctx = tree!(:person)
        on = if type == "project", do: ctx.block.uuid, else: ctx.mine.uuid

        {:ok, _} =
          PhoenixKitComments.create_comment(type, on, ctx.other.user_uuid, %{content: "Early"})

        session =
          if type == "project",
            do: %{"id" => on},
            else: %{"project_id" => ctx.block.uuid, "id" => on}

        # Commenting on the project itself takes a seat in it.
        {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "member")
        {:ok, view, _} = embed(conn, ctx, lv, session)
        for {event, params} <- open, do: render_click(view, event, params)
        # The box of the tab before is gone first.
        _ = components(view)
        {_ref, topic, client} = view.proxy

        post = fn text ->
          send(view.pid, %Phoenix.Socket.Message{
            topic: topic,
            event: "event",
            ref: "9",
            payload: %{
              "type" => "click",
              "event" => "add_comment",
              "cid" => cid(view),
              "value" => %{"comment" => text}
            }
          })

          _ = :sys.get_state(view.pid)
          PhoenixKitComments.count_comments(type, on, status: "published")
        end

        assert post.("While I may") == 2, "#{inspect(lv)} took no comment at all"

        :sys.suspend(client)
        {:ok, _} = Members.remove_member(ctx.block, ctx.user.uuid)
        {:ok, _} = Projects.update_assignment_form(ctx.mine, %{"assignees" => []})
        assert :sys.get_state(view.pid).socket.assigns[:refused?]

        assert post.("No longer") == 2, "#{inspect(lv)} took a comment"

        {:ok, _} =
          PhoenixKitComments.create_comment(type, on, ctx.other.user_uuid, %{content: "Late"})

        {_, _, held, _, _} = held(view)[cid(view)]
        assert held.comments == [], inspect(lv)
        assert held.current_user == nil

        # The right is back, and with it the thread and who writes.
        {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "member")
        refute :sys.get_state(view.pid).socket.assigns[:refused?]
        assert post.("Again") == 4, "#{inspect(lv)} took no comment again"
        {_, _, held, _, _} = held(view)[cid(view)]
        assert length(held.comments) == 4, inspect(lv)
        :sys.resume(client)
      end
    end

    # Leaving a team is announced to no page: the click is what finds out.
    test "at a click, says why and closes once", %{conn: conn} do
      for {lv, event, params, text} <- [
            {W.ProjectShowLive, "side_panel_wide", %{"wide" => true},
             "You no longer have access to this project."},
            {W.AssignmentViewLive, "toggle_desc", %{}, "Task not found."}
          ] do
        ctx = tree!(:team)
        topic = "gates-click-#{uniq()}"

        session =
          if lv == W.ProjectShowLive,
            do: %{"id" => ctx.block.uuid},
            else: %{"project_id" => ctx.block.uuid, "id" => ctx.mine.uuid}

        {:ok, view, _} = embed(conn, ctx, lv, Map.put(session, "pubsub_topic", topic))
        PhoenixKitProjects.PubSub.subscribe(topic)
        Repo.delete_all(PhoenixKitStaff.Schemas.TeamMembership)

        assert_unanswered_but_refused(view, event, params)
        assert render(view) =~ text
        assert components(view) == %{}
        assert_receive {:projects, :closed, _}

        tell(view, ctx.block)
        render_click(view, event, params)
        refute_received {:projects, :closed, _}
      end
    end

    # The step comes as a message from the window over the page.
    test "takes no step the window asks for either", %{conn: conn} do
      ctx = tree!(:team)
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.block.uuid})
      Repo.delete_all(PhoenixKitStaff.Schemas.TeamMembership)

      send(
        view.pid,
        {:projects, :intent, %{event: "ask_ready", uuid: ctx.mine.uuid, user_uuid: ctx.user.uuid}}
      )

      assert render(view) =~ "You no longer have access to this project."
    end

    test "takes no further event: the calendar", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.ProjectCalendarLive, %{"id" => ctx.block.uuid})

      refute unanswered?(view, "toggle_unassigned", %{})
      unassign_and_tell(view, ctx)

      assert_unanswered(view, "toggle_unassigned", %{})
    end

    test "shows no new change and keeps none: the timeline", %{conn: conn} = ctx do
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectGanttLive, %{"id" => ctx.other.uuid})
      assert secrets(render(view)) != []

      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      task!(ctx.other, "Secretlater#{uniq()}")
      tell(view, ctx.other)

      assert secrets(render(view)) == []
      assert_unanswered(view, "toggle_subproject", %{"event-id" => "x"})
    end

    test "a sub-project's deletion shows the timeline nothing either", %{conn: conn} = ctx do
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectGanttLive, %{"id" => ctx.other.uuid})
      assert secrets(render(view)) != []

      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      send(view.pid, {:projects, :project_deleted, %{uuid: Ecto.UUID.generate()}})

      assert secrets(render(view)) == []
    end

    test "shows nothing as soon as the member is removed: the project page",
         %{conn: conn} = ctx do
      add_viewer!(ctx)
      topic = "gates-show-#{uniq()}"

      {:ok, view, _} =
        embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.other.uuid, "pubsub_topic" => topic})

      assert secrets(render(view)) != []

      PhoenixKitProjects.PubSub.subscribe(topic)
      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      html = render(view)

      assert secrets(html) == []
      assert html =~ "You no longer have access to this project."
      assert_receive {:projects, :closed, _}
      assert_unanswered(view, "side_panel_wide", %{"wide" => true})

      # Said and closed once, however many changes follow.
      tell(view, ctx.other)
      refute_received {:projects, :closed, _}
    end

    # Nothing else in the project changes meanwhile.
    test "hears of the seat itself, taken and given back: its other pages",
         %{conn: conn} = ctx do
      id = %{"id" => ctx.other.uuid}

      for {page, session} <- [
            {W.ProjectCalendarLive, id},
            {W.ProjectGanttLive, id},
            {W.AssignmentViewLive, %{"project_id" => ctx.other.uuid, "id" => ctx.theirs.uuid}}
          ] do
        add_viewer!(ctx)
        {:ok, view, _} = embed(conn, ctx, page, session)
        assert {page, true} == {page, secrets(render(view)) != []}

        {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
        assert {page, []} == {page, secrets(render(view))}

        add_viewer!(ctx)
        assert {page, true} == {page, secrets(render(view)) != []}
        {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      end
    end

    test "opens again with what came meanwhile: the project page", %{conn: conn} = ctx do
      {:ok, _} = Features.set_flags(ctx.other, %{"ledger" => true})
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.other.uuid})
      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      render(view)

      later = task!(ctx.other, "Secretlater#{uniq()}")
      {:ok, _} = Ledger.log_time(ctx.other, 90, assignment_uuid: later.uuid)
      add_viewer!(ctx)

      assert render(view) =~ later.task.title
      assert :sys.get_state(view.pid).socket.assigns.ledger_minutes[later.uuid] == 90
    end

    # The project's own page is told of the removal; a sub-project's is not:
    # it learns with the next change there, whatever kind it is.
    test "asks at every kind of change it reads again for: the project page",
         %{conn: conn} = ctx do
      own = %{uuid: ctx.other.uuid}

      kept =
        for {event, payload} <- [
              {:assignment_updated, own},
              {:task_updated, %{uuid: ctx.theirs.task_uuid}},
              {:project_grants_changed, own},
              {:project_updated, own},
              {:project_features_changed, own},
              {:project_deleted, %{uuid: Ecto.UUID.generate()}},
              {:comment_added, own},
              {:work_logged, own},
              {:project_labels_changed, own}
            ] do
          add_viewer!(ctx)
          {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.other.uuid})
          remove_unheard!(ctx)

          send(view.pid, {:projects, event, payload})
          if secrets(render(view)) != [], do: event
        end

      assert Enum.reject(kept, &is_nil/1) == []
    end

    test "takes no step asked for by the task view: the project page", %{conn: conn} = ctx do
      # Without the flag, who may move a task outlives who may view it.
      add_viewer!(ctx)
      mine = task!(ctx.other, "Mine #{uniq()}", [ctx.key])
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.other.uuid})
      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)

      send(
        view.pid,
        {:projects, :intent, %{event: "start_task", uuid: mine.uuid, user_uuid: ctx.user.uuid}}
      )

      render(view)
      assert Projects.get_assignment(mine.uuid).status == "todo"
    end
  end

  describe "an open project page" do
    test "tells somebody who may view it nothing", %{conn: conn} = ctx do
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.other.uuid})
      before = secrets(render(view))

      {:ok, _} = Members.add_member(ctx.other, user!("another").uuid, role: "member")
      tell(view, ctx.other)

      assert secrets(render(view)) == before
      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.flash == %{}
      refute assigns[:refused?]
    end

    # A template has no members: the module's permission opens it.
    test "asks a template what its mount asked", %{conn: conn} = ctx do
      scope = fake_scope(user_uuid: ctx.user.uuid, permissions: ["projects"], roles: [])

      {:ok, view, _} =
        live(put_test_scope(conn, scope), "/en/admin/projects/templates/#{ctx.template.uuid}")

      tell(view, ctx.template)
      assert secrets(render(view)) != []

      :sys.replace_state(view.pid, fn %{socket: socket} = state ->
        nobody = fake_scope(user_uuid: ctx.user.uuid, permissions: [], roles: [])
        %{state | socket: Phoenix.Component.assign(socket, :phoenix_kit_current_scope, nobody)}
      end)

      send(view.pid, {:projects, :project_updated, %{uuid: ctx.template.uuid}})
      assert_redirect(view)
    end

    test "asks once for a burst of changes", %{conn: conn} = ctx do
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.other.uuid})
      render(view)

      reads = fn n ->
        :sys.suspend(view.pid)

        for _ <- 1..n,
            do: send(view.pid, {:projects, :assignment_updated, %{uuid: ctx.other.uuid}})

        {_, count} =
          QueryCounter.count(fn ->
            :sys.resume(view.pid)
            render(view)
          end)

        count
      end

      assert reads.(40) == reads.(1)
    end

    # Where the flag acts, a guard asks before every click; what a message
    # makes the page read again, the page asks for itself.
    test "in a flagged project a burst is one question, and no question is asked for nothing",
         %{conn: conn} = ctx do
      for {lv, session} <- [
            {W.ProjectShowLive, %{"id" => ctx.block.uuid}},
            {W.AssignmentViewLive, %{"project_id" => ctx.block.uuid, "id" => ctx.mine.uuid}}
          ] do
        {:ok, view, _} = embed(conn, ctx, lv, session)
        render(view)

        one = message_reads(view, List.duplicate(:assignment_updated, 1), ctx)
        assert one > 0

        assert message_reads(view, List.duplicate(:assignment_updated, 40), ctx) == one,
               inspect(lv)

        assert message_reads(view, [:assignment_status_changed], ctx) == 0, inspect(lv)
      end
    end
  end

  # What the page reads for these messages, all waiting before it takes one.
  defp message_reads(view, events, ctx) do
    :sys.suspend(view.pid)

    for event <- events do
      payload = %{uuid: ctx.nobody.uuid, project_uuid: ctx.block.uuid}
      send(view.pid, {:projects, event, payload})
    end

    {_, count} =
      QueryCounter.count(fn ->
        :sys.resume(view.pid)
        render(view)
      end)

    count
  end

  # A refusal after opening lasts only while the right is missing; one at
  # mount is final.
  describe "refused, then given back, the page answers" do
    test "the project page: the task moved away and back", %{conn: conn} = ctx do
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.block.uuid})

      unassign_and_tell(view, ctx)
      assert_unanswered(view, "side_panel_wide", %{"wide" => true})

      # Nobody tells it more than that.
      mine = Projects.get_assignment(ctx.mine.uuid)
      {:ok, _} = Projects.update_assignment_form(mine, %{"assignees" => [ctx.key]})

      assert render(view) =~ "Others "
      refute unanswered?(view, "side_panel_wide", %{"wide" => true})
    end

    test "the task view: the task moved away and back", %{conn: conn} = ctx do
      {:ok, view, _} =
        embed(conn, ctx, W.AssignmentViewLive, %{
          "project_id" => ctx.block.uuid,
          "id" => ctx.mine.uuid
        })

      unassign_and_tell(view, ctx)
      mine = Projects.get_assignment(ctx.mine.uuid)
      {:ok, _} = Projects.update_assignment_form(mine, %{"assignees" => [ctx.key]})

      assert render(view) =~ "task-view-#{ctx.mine.uuid}"
      refute unanswered?(view, "toggle_desc", %{})
    end

    test "both: the flag switched off and on", %{conn: conn} do
      for lv <- [W.ProjectShowLive, W.AssignmentViewLive] do
        ctx = tree!(:person)
        row = task!(ctx.route, "Mine above #{uniq()}", [ctx.key])
        session = %{"id" => ctx.route.uuid}

        session =
          if lv == W.ProjectShowLive,
            do: session,
            else: %{"project_id" => ctx.route.uuid, "id" => row.uuid}

        {:ok, view, _} = embed(conn, ctx, lv, session)
        assert render(view) =~ "Mine above"

        route = flag!(ctx.route, false)
        refute render(view) =~ "Mine above"

        flag!(route)
        assert render(view) =~ "Mine above"
        refute :sys.get_state(view.pid).socket.assigns.flash["error"]
      end
    end

    test "the calendar: a member removed and added back", %{conn: conn} = ctx do
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectCalendarLive, %{"id" => ctx.other.uuid})
      render(view)
      assert components(view) != %{}

      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      assert secrets(render(view)) == []
      assert components(view) == %{}
      assert_unanswered(view, "toggle_unassigned", %{})

      add_viewer!(ctx)

      assert components(view) != %{}
      refute unanswered?(view, "toggle_unassigned", %{})
      refute :sys.get_state(view.pid).socket.assigns.flash["error"]
    end

    test "the timeline: a member removed and added back", %{conn: conn} = ctx do
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectGanttLive, %{"id" => ctx.other.uuid})

      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      tell(view, ctx.other)
      add_viewer!(ctx)
      tell(view, ctx.other)

      assert secrets(render(view)) != []
      refute unanswered?(view, "toggle_subproject", %{"event-id" => "x"})
      refute :sys.get_state(view.pid).socket.assigns.flash["error"]
    end

    # Nothing is followed while it is refused, so all of it is read again.
    test "the project page: a member removed and added back", %{conn: conn} = ctx do
      add_viewer!(ctx)
      {:ok, view, _} = embed(conn, ctx, W.ProjectShowLive, %{"id" => ctx.other.uuid})

      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      assert secrets(render(view)) == []

      later = "Secretlater#{uniq()}"
      task!(ctx.other, later)
      {:ok, _} = Features.set_flags(ctx.other, %{"view_board" => false})

      add_viewer!(ctx)

      assert later in secrets(render(view))
      assigns = :sys.get_state(view.pid).socket.assigns
      refute assigns.fx.view_board
      refute assigns.flash["error"]
      refute unanswered?(view, "side_panel_wide", %{"wide" => true})
    end

    test "the task view: a member removed and added back", %{conn: conn} = ctx do
      add_viewer!(ctx)
      topic = "gates-view-#{uniq()}"

      {:ok, view, _} =
        embed(conn, ctx, W.AssignmentViewLive, %{
          "project_id" => ctx.other.uuid,
          "id" => ctx.theirs.uuid,
          "pubsub_topic" => topic
        })

      {:ok, _} = Members.remove_member(ctx.other, ctx.user.uuid)
      assert :sys.get_state(view.pid).socket.assigns.not_found?
      assert render(view) =~ "Task not found."
      assert_unanswered(view, "toggle_desc", %{})

      # The host's window can still close it.
      PhoenixKitProjects.PubSub.subscribe(topic)
      render_click(view, "close", %{})
      assert_receive {:projects, :closed, _}

      add_viewer!(ctx)

      refute :sys.get_state(view.pid).socket.assigns.not_found?
      refute unanswered?(view, "toggle_desc", %{})
    end
  end

  test "cancel still closes a refused form", %{conn: conn} = ctx do
    for {lv, session} <- [
          {W.AssignmentFormLive, %{"live_action" => "new", "project_id" => ctx.other.uuid}},
          {W.ProjectFormLive, %{"live_action" => "new"}},
          {W.TemplateFormLive, %{"live_action" => "new"}},
          {W.TaskFormLive, %{"live_action" => "new"}}
        ] do
      topic = "gates-cancel-#{uniq()}"
      {:ok, view, _} = embed(conn, ctx, lv, Map.put(session, "pubsub_topic", topic))

      PhoenixKitProjects.PubSub.subscribe(topic)
      render_click(view, "cancel", %{})
      assert_receive {:projects, :closed, _}, 500, "#{inspect(lv)} did not close"
    end
  end

  defp add_viewer!(ctx),
    do: {:ok, _} = Members.add_member(ctx.other, ctx.user.uuid, role: "member")

  # A right that goes where the page hears nothing of it (a seat in the
  # project above, a team's membership): the row, without the message.
  defp remove_unheard!(ctx) do
    Repo.delete_all(
      from(m in PhoenixKitProjects.Schemas.ProjectMember,
        where: m.project_uuid == ^ctx.other.uuid and m.user_uuid == ^ctx.user.uuid
      )
    )
  end

  # The browser is asked twice before a component goes, one render each.
  defp components(view) do
    for _ <- 1..3, do: render(view)
    held(view)
  end

  defp held(view), do: elem(:sys.get_state(view.pid).components, 0)

  defp cid(view) do
    [cid] =
      for {cid, held} <- held(view),
          elem(held, 0) == PhoenixKitComments.Web.CommentsComponent,
          do: cid

    cid
  end

  defp assert_unanswered_but_refused(view, event, params) do
    render_click(view, event, params)
    assert :sys.get_state(view.pid).socket.assigns[:refused?], "answered #{event}"
  end

  defp tell(view, project) do
    send(view.pid, {:projects, :project_updated, %{uuid: project.uuid}})
    render(view)
  end

  test "a member's add-task form keeps the library", %{conn: conn} = ctx do
    {:ok, _} = Members.add_member(ctx.other, ctx.user.uuid, role: "member")

    {:ok, view, _} =
      embed(conn, ctx, W.AssignmentFormLive, %{
        "live_action" => "new",
        "project_id" => ctx.other.uuid
      })

    html = render_click(view, "set_task_mode", %{"tab" => "existing"})
    assert ctx.library.title in secrets(html)
  end

  # The viewer's access ends and the page hears of it.
  defp unassign_and_tell(view, ctx) do
    {:ok, _} = Projects.update_assignment_form(ctx.mine, %{"assignees" => []})

    for row <- Projects.list_assignments(ctx.block.uuid),
        row.uuid != ctx.mine.uuid,
        do: {:ok, _} = Projects.update_assignment_form(row, %{"assignees" => []})

    for m <- Members.list_members(ctx.block.uuid),
        m.user_uuid == ctx.user.uuid,
        do: {:ok, _} = Members.remove_member(ctx.block, ctx.user.uuid)

    send(view.pid, {:projects, :project_updated, %{uuid: ctx.block.uuid}})
    render(view)
  end

  defp unanswered?(view, event, params) do
    before = :sys.get_state(view.pid).socket.assigns
    render_click(view, event, params)
    Map.delete(:sys.get_state(view.pid).socket.assigns, :flash) == Map.delete(before, :flash)
  end

  defp assert_unanswered(view, event, params),
    do: assert(unanswered?(view, event, params), "answered #{event}")
end
