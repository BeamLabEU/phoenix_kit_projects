defmodule PhoenixKitProjects.Web.MemberProjectsAssigneeTest do
  @moduledoc """
  My Projects for someone who is only on a task (`assignee_access`): the top
  project of the flagged tree is listed and opens, without the `projects`
  permission, for as long as the assignment lasts.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{AssigneeAccess, Authz, Features, Members, Notices, Paths, Projects}
  alias PhoenixKitProjects.QueryCounter
  alias PhoenixKitProjects.Test.Access
  alias PhoenixKitProjects.Web.{PopupHostLive, ProjectShowLive}
  alias PhoenixKitProjects.Web.Widgets.MyTasksWidget

  # No module permission at all: the non-admin doorway is all they have.
  defp plain(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, permissions: [], roles: []))

  defp page(ctx, conn, query \\ ""),
    do: live(plain(conn, ctx.user), "/en/dashboard/projects" <> query)

  defp entry(project), do: "a[href$='/dashboard/projects?open=#{project.uuid}']"

  # Beside the open project the page has its bell.
  defp opened(view) do
    case Enum.filter(live_children(view), &(&1.module == PopupHostLive)) do
      [host] -> live_children(host)
      [] -> []
    end
  end

  defp unassign(task),
    do: {:ok, _} = Projects.update_assignment_form(task, %{"assignees" => []})

  describe "the list" do
    for kind <- [:person, :team, :department] do
      test "holds the flagged tree's top project for an assignee by #{kind}", %{conn: conn} do
        ctx = tree!(unquote(kind))
        {:ok, view, _} = page(ctx, conn)

        assert has_element?(view, entry(ctx.route))

        for other <- [ctx.top, ctx.sibling, ctx.block],
            do: refute(has_element?(view, entry(other)))

        assert [{project, "assignee"}] = Members.listed_projects(ctx.user.uuid)
        assert Authz.can?(ctx.user.uuid, project, :view)
      end
    end

    test "is empty with the flag off, and for someone on no task" do
      ctx = tree!(:person, flag: :none)
      # Assigning seated them in the block, as it does today; nothing more.
      assert AssigneeAccess.projects_for(ctx.user.uuid) == []
      assert Members.listed_projects(ctx.user.uuid) == Members.accessible_projects(ctx.user.uuid)

      flag!(ctx.route)
      assert Members.listed_projects(user!("stranger").uuid) == []
    end

    test "never holds a template or an archived project" do
      ctx = tree!(:person)
      {:ok, _} = Projects.archive_project(ctx.route)
      assert Members.listed_projects(ctx.user.uuid) == []

      template = fixture_template()
      flag!(template)
      task!(template, "In a template", [ctx.key])
      assert Members.listed_projects(ctx.user.uuid) == []
    end

    test "keeps a member's own seat and role, once" do
      ctx = tree!(:person)
      {:ok, _} = Members.add_member(ctx.route, ctx.user.uuid, role: "member")

      assert [{_, "member"}] = Members.listed_projects(ctx.user.uuid)
    end

    test "costs the same reads however many projects" do
      ctx = tree!(:person)
      {_, one} = QueryCounter.count(fn -> AssigneeAccess.projects_for(ctx.user.uuid) end)

      for n <- 1..3 do
        project = flag!(fixture_project(%{"name" => "More #{n}-#{uniq()}"}))
        task!(project, "Work", [ctx.key])
      end

      {listed, four} = QueryCounter.count(fn -> AssigneeAccess.projects_for(ctx.user.uuid) end)
      assert length(listed) == 4
      assert four == one
    end
  end

  describe "opening" do
    test "the listed project and a block inside it, nothing above or beside", %{conn: conn} do
      ctx = tree!(:person)

      for project <- [ctx.route, ctx.block] do
        {:ok, view, _} = page(ctx, conn, "?open=#{project.uuid}")
        assert [show] = opened(view)
        refute render(show) =~ "Project not found"
      end

      for project <- [ctx.top, ctx.sibling] do
        {:ok, view, _} = page(ctx, conn, "?open=#{project.uuid}")
        assert opened(view) == []
      end
    end

    test "a Done on an own task works from there", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.block.uuid}")
      [show] = opened(view)

      render_click(show, "complete", %{"uuid" => ctx.sub_inherits.uuid})
      render_submit(show, "next_up_confirm", %{"uuid" => ctx.sub_inherits.uuid})

      assert Projects.get_assignment(ctx.sub_inherits.uuid).status == "done"
    end

    test "a block does not name what is above it and closed to the viewer", %{conn: conn} do
      top = fixture_project(%{"start_mode" => "immediate"})
      {block, _} = subproject!(top, "Closed")
      member = user!("member")
      {:ok, _} = Members.add_member(block, member.uuid, role: "member")

      {:ok, view, _} =
        live(plain(conn, member), "/en/dashboard/projects?open=#{block.uuid}")

      assert [show] = opened(view)
      refute has_element?(view, "#member-project-above")
      refute render(show) =~ top.name
    end

    test "nor the ones between it and a closed top", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.block.uuid}")

      assert has_element?(view, "#member-project-above", ctx.route.name)
      refute has_element?(view, "#member-project-above", ctx.top.name)
      refute has_element?(view, "#member-project-above a")
    end

    test "names and links the top one when it is theirs to open", %{conn: conn} do
      ctx = tree!(:person, flag: :top)
      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.block.uuid}")

      assert has_element?(
               view,
               "#member-project-above a[href$='/dashboard/projects?open=#{ctx.top.uuid}']",
               ctx.top.name
             )

      assert has_element?(view, "#member-project-above", ctx.route.name)
      refute has_element?(view, "#member-project-above a[href$='#{ctx.route.uuid}']")

      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.top.uuid}")
      refute has_element?(view, "#member-project-above")
    end

    test "with a task of a block under it named, the block is unfolded", %{conn: conn} do
      ctx = tree!(:person)

      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.route.uuid}&task=#{ctx.mine.uuid}")
      [show] = opened(view)

      assert has_element?(show, "#task-#{dom(show, ctx.mine)} .pkp-focus-ring")
      refute has_element?(show, "#task-#{dom(show, ctx.others)} .pkp-focus-ring")
    end

    test "with a task named, its row is the focused one", %{conn: conn} do
      ctx = tree!(:person)

      {:ok, view, _} =
        page(ctx, conn, "?open=#{ctx.block.uuid}&task=#{ctx.sub_inherits.uuid}")

      [show] = opened(view)

      assert has_element?(show, "#task-#{dom(show, ctx.sub_inherits)} .pkp-focus-ring") or
               has_element?(show, "#task-#{dom(show, ctx.sub_inherits)}.pkp-focus-ring") or
               has_element?(show, ".pkp-focus-ring", "Sub inherits")

      refute has_element?(show, ".pkp-focus-ring", "Others")
    end

    test "the page inside does not open what is above the tree", %{conn: conn} do
      ctx = tree!(:person)

      assert {:error, {:live_redirect, _}} =
               live_isolated(plain(conn, ctx.user), ProjectShowLive,
                 session: %{"id" => ctx.top.uuid, "current_user_uuid" => ctx.user.uuid}
               )
    end

    test "ends with the assignment", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.route.uuid}")
      assert [_] = opened(view)

      unassign(ctx.mine)
      render_patch(view, "/en/dashboard/projects?open=#{ctx.route.uuid}")

      assert opened(view) == []
      refute has_element?(view, entry(ctx.route))
    end

    test "ends in the open page too, and says why", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.block.uuid}")
      assert [show] = opened(view)
      assert render(show) =~ "Others "

      unassign(ctx.mine)
      _ = :sys.get_state(view.pid)

      assert_patch(view)
      assert opened(view) == []

      assert has_element?(
               view,
               "#my-step-refused-#{ctx.block.uuid}",
               "You no longer have access to this project."
             )

      refute has_element?(view, entry(ctx.route))
    end

    test "also in the middle of a burst", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.block.uuid}")

      task!(ctx.block, "One more")
      _ = :sys.get_state(view.pid)
      unassign(ctx.mine)
      send(view.pid, :reload_settled)
      _ = :sys.get_state(view.pid)

      assert_patch(view)
      assert opened(view) == []
    end

    test "a member who is removed, too", %{conn: conn} do
      project = fixture_project(%{"start_mode" => "immediate"})
      member = user!("member")
      {:ok, _} = Members.add_member(project, member.uuid, role: "member")

      {:ok, view, _} =
        live(plain(conn, member), "/en/dashboard/projects?open=#{project.uuid}")

      {:ok, _} = Members.remove_member(project, member.uuid)
      _ = :sys.get_state(view.pid)

      assert_patch(view)
      assert has_element?(view, "#my-step-refused-#{project.uuid}", project.name)
    end

    test "a deleted project says that it was deleted", %{conn: conn} do
      project = fixture_project(%{"start_mode" => "immediate"})
      member = user!("member")
      {:ok, _} = Members.add_member(project, member.uuid, role: "member")

      {:ok, view, _} =
        live(plain(conn, member), "/en/dashboard/projects?open=#{project.uuid}")

      {:ok, _} = Projects.delete_project(project)
      _ = :sys.get_state(view.pid)

      assert_patch(view)
      assert has_element?(view, "#my-step-refused-#{project.uuid}", "This project was deleted.")
    end

    test "the page stays while the project may be viewed", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn, "?open=#{ctx.route.uuid}")

      unassign(ctx.others)
      send(view.pid, :reload_settled)
      _ = :sys.get_state(view.pid)
      assert [_] = opened(view)

      # Archived it leaves the list, but may still be viewed.
      {:ok, _} = Projects.archive_project(ctx.route)
      send(view.pid, :reload_settled)
      _ = :sys.get_state(view.pid)
      assert [_] = opened(view)
    end
  end

  describe "what the page reads the list again for" do
    # The list is read through the viewer's staff record's tasks and seats.
    defp lists_again?(view, message) do
      send(view.pid, :reload_settled)
      send(view.pid, :reload_settled)
      _ = :sys.get_state(view.pid)

      QueryCounter.statements(fn ->
        send(view.pid, message)
        _ = :sys.get_state(view.pid)
      end)
      |> Enum.any?(&(&1 =~ "phoenix_kit_project_members"))
    end

    test "not a change in a project that has nothing to do with it", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn)
      foreign = fixture_project(%{"start_mode" => "immediate"})
      row = task!(foreign, "Theirs", [{"person", ctx.other.uuid}])
      at = %{uuid: row.uuid, project_uuid: foreign.uuid}

      again =
        for {event, payload} <- [
              {:assignment_created, at},
              {:assignment_updated, at},
              {:assignment_deleted, at},
              {:assignment_reordered, %{project_uuid: foreign.uuid}},
              {:dependency_added, at},
              {:work_logged, %{uuid: foreign.uuid}},
              {:project_labels_changed, %{uuid: foreign.uuid}},
              {:project_completed, %{uuid: foreign.uuid}},
              {:project_updated, %{uuid: Ecto.UUID.generate(), is_template: true}},
              {:task_created, %{uuid: Ecto.UUID.generate()}},
              {:task_updated, %{uuid: row.task_uuid}}
            ],
            lists_again?(view, {:projects, event, payload}),
            do: event

      assert again == []
    end

    test "a change in a listed tree, or to a task it names", %{conn: conn} do
      ctx = tree!(:person)
      for p <- [ctx.top, ctx.route, ctx.block], do: Projects.start_project(p)
      {:ok, view, _} = page(ctx, conn)
      in_block = %{uuid: ctx.others.uuid, project_uuid: ctx.block.uuid}

      missed =
        for {event, payload} <- [
              {:assignment_created, in_block},
              {:assignment_updated, in_block},
              {:assignment_deleted, in_block},
              {:assignment_reordered, %{project_uuid: ctx.route.uuid}},
              {:dependency_removed, in_block},
              {:project_completed, %{uuid: ctx.block.uuid}},
              {:project_archived, %{uuid: ctx.route.uuid}},
              {:project_deleted, %{uuid: ctx.block.uuid}},
              {:task_updated, %{uuid: ctx.mine.task_uuid}}
            ],
            not lists_again?(view, {:projects, event, payload}),
            do: event

      assert missed == []
    end

    test "what lists a project it did not list", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, view, _} = page(ctx, conn)

      shows? = fn project ->
        send(view.pid, :reload_settled)
        _ = :sys.get_state(view.pid)
        has_element?(view, entry(project))
      end

      # Put on a task there.
      flagged = flag!(fixture_project(%{"start_mode" => "immediate"}))
      row = task!(flagged, "Yours soon")
      refute shows?.(flagged)
      {:ok, _} = Projects.update_assignment_form(row, %{"assignees" => [ctx.key]})
      assert shows?.(flagged)

      # The flag comes on where they have a task; without it they had a seat.
      later = fixture_project(%{"start_mode" => "immediate"})
      task!(later, "Theirs already", [ctx.key])
      {:ok, _} = Members.remove_member(later, ctx.user.uuid)
      refute shows?.(later)
      flag!(later)
      assert shows?.(later)

      # The project with their task is made a block of a flagged one.
      within = fixture_project(%{"start_mode" => "immediate"})
      task!(within, "Theirs already", [ctx.key])
      {:ok, _} = Members.remove_member(within, ctx.user.uuid)
      whole = flag!(fixture_project(%{"start_mode" => "immediate"}))
      refute shows?.(whole)
      {:ok, _} = Projects.link_subproject(whole.uuid, within.uuid)
      assert shows?.(whole)

      # A seat.
      seated = fixture_project(%{"start_mode" => "immediate"})
      refute shows?.(seated)
      {:ok, _} = Members.add_member(seated, ctx.user.uuid, role: "member")
      assert shows?.(seated)

      # Out of the archive.
      {:ok, archived} = Projects.archive_project(flagged)
      refute shows?.(flagged)
      {:ok, _} = Projects.unarchive_project(archived)
      assert shows?.(flagged)
    end

    # The order of the blocks holds a step from a project the viewer may not
    # open: what happens there changes what the step reads as.
    test "a change in a project above a listed one", %{conn: conn} do
      ctx = tree!(:person)
      {:ok, _} = Features.set_flags(ctx.top, %{"strict_order" => true})
      gate = task!(ctx.top, "Before the route")

      link =
        Enum.find(
          Projects.list_assignments(ctx.top.uuid),
          &(&1.child_project_uuid == ctx.route.uuid)
        )

      {:ok, _} = Projects.add_dependency(link.uuid, gate.uuid)
      for p <- [ctx.top, ctx.route, ctx.block], do: Projects.start_project(p)
      {:ok, view, _} = page(ctx, conn)
      refute has_element?(view, "#my-step-#{ctx.mine.uuid}")

      {:ok, _} = Projects.complete_assignment(gate, nil)
      send(view.pid, :reload_settled)
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#my-step-#{ctx.mine.uuid}")
    end
  end

  describe "the ways in for someone without the permission" do
    test "a notice leads to My Projects; with the permission, to the admin page" do
      ctx = tree!(:person)
      link = notice_link(ctx.user, ctx.mine)

      assert link =~ Paths.member_project(ctx.block.uuid) <> "&task=" <> ctx.mine.uuid
      refute link =~ "/admin/"

      Access.grant_projects!(ctx.user)

      assert notice_link(ctx.user, ctx.mine) =~ "/admin/projects/"
    end

    test "so does the My Tasks widget", %{conn: _conn} do
      ctx = tree!(:person)
      scope = fake_scope(user_uuid: ctx.user.uuid, permissions: [], roles: [])

      html = render_component(MyTasksWidget, id: "w", scope: scope, settings: %{})

      assert html =~ Paths.member_project(ctx.block.uuid)
      refute html =~ "/admin/projects/"
    end
  end

  defp notice_link(user, assignment) do
    opts =
      Notices.decorate(
        "projects.assignment_ready",
        [target_uuid: user.uuid, resource_uuid: assignment.uuid, metadata: %{}],
        assignment
      )

    opts[:metadata]["notification_link"]
  end
end
