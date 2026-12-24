defmodule PhoenixKitProjects.Web.MemberProjectsAssigneeTest do
  @moduledoc """
  My Projects for someone who is only on a task (`assignee_access`): the top
  project of the flagged tree is listed and opens, without the `projects`
  permission, for as long as the assignment lasts.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{AssigneeAccess, Authz, Members, Notices, Paths, Projects}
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
