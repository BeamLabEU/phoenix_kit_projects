defmodule PhoenixKitProjects.Web.HubPermissionEnforcementTest do
  @moduledoc """
  The project's "who can do what" floors have to bind on the hub, not just
  in the form that sets them.

  Before this, every mutating event on the show page went through a gate
  that asked only "is this feature enabled for the project" and never "may
  this person do it" — so the permission matrix was a decoration, and
  archiving (owner-only and deliberately not overridable) had no check at
  all. These tests pin the enforcement, including the case that makes a
  blanket deny wrong: the person a task is assigned to may still move it.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Authz, Members, Projects}
  alias PhoenixKitStaff.Staff

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()

    # Registered for real: completing a task stamps completed_by_uuid,
    # which FKs to the users table.
    {:ok, owner_user} =
      Auth.register_user(%{
        "email" => "owner-#{System.unique_integer([:positive])}@example.com",
        "password" => "ActorPass123!"
      })

    owner = fake_scope(user_uuid: owner_user.uuid)
    project = fixture_project(%{"start_mode" => "immediate"})
    task = fixture_task()

    {:ok, assignment} =
      Projects.create_assignment(%{
        "project_uuid" => project.uuid,
        "task_uuid" => task.uuid,
        "status" => "todo"
      })

    # A plain module-reacher: holds "projects" but NOT projects.admin_all,
    # so nothing here passes on the site-admin override. Registered for
    # real because project_members carries a user FK.
    {:ok, viewer_user} =
      Auth.register_user(%{
        "email" => "viewer-#{System.unique_integer([:positive])}@example.com",
        "password" => "ActorPass123!"
      })

    viewer = fake_scope(user_uuid: viewer_user.uuid, permissions: ["projects"])
    {:ok, _} = Members.add_member(project, viewer_user.uuid, role: "viewer")

    {:ok,
     conn: conn,
     owner: owner,
     viewer: viewer,
     project: project,
     assignment: assignment,
     task: task}
  end

  defp show_path(project), do: "/en/admin/projects/#{project.uuid}"

  describe "work floors bind on the hub" do
    test "a viewer cannot complete a task when the floor says managers", ctx do
      {:ok, project} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

      {:ok, lv, _} =
        ctx.conn |> put_test_scope(ctx.viewer) |> live(show_path(project))

      render_click(lv, "complete", %{"uuid" => ctx.assignment.uuid})

      assert Projects.get_assignment(ctx.assignment.uuid).status == "todo",
             "a viewer completed a task the floor reserved for managers"
    end

    test "the same event succeeds for the owner — the deny isn't blanket", ctx do
      {:ok, project} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

      {:ok, lv, _} =
        ctx.conn |> put_test_scope(ctx.owner) |> live(show_path(project))

      render_click(lv, "complete", %{"uuid" => ctx.assignment.uuid})
      render_submit(lv, "next_up_confirm", %{"uuid" => ctx.assignment.uuid})

      assert Projects.get_assignment(ctx.assignment.uuid).status == "done"
    end

    test "a viewer cannot archive — owner-only and never overridable", ctx do
      {:ok, lv, _} =
        ctx.conn |> put_test_scope(ctx.viewer) |> live(show_path(ctx.project))

      render_click(lv, "archive_project", %{})

      refute Projects.get_project(ctx.project.uuid).archived_at,
             "a viewer archived the project"
    end

    test "a viewer cannot start the project — the lifecycle flag is not a permission", ctx do
      # `confirm_start_project` sat in the FEATURE table and nowhere in the
      # permission one, so having the lifecycle flag on was the whole check:
      # any viewer could stamp `started_at` and cement the status catalog on
      # somebody else's project.
      refute Projects.get_project(ctx.project.uuid).started_at

      {:ok, lv, _} =
        ctx.conn |> put_test_scope(ctx.viewer) |> live(show_path(ctx.project))

      render_click(lv, "confirm_start_project", %{"start_at" => "2026-08-09T10:00"})

      refute Projects.get_project(ctx.project.uuid).started_at,
             "a viewer started the project"
    end

    test "the owner still starts it — the deny isn't blanket", ctx do
      {:ok, lv, _} =
        ctx.conn |> put_test_scope(ctx.owner) |> live(show_path(ctx.project))

      render_click(lv, "confirm_start_project", %{"start_at" => "2026-08-09T10:00"})

      assert Projects.get_project(ctx.project.uuid).started_at,
             "the owner was blocked from starting their own project"
    end

    test "a viewer cannot remove a task when the floor says managers", ctx do
      {:ok, project} = Authz.set_overrides(ctx.project, %{"delete_tasks" => "managers"})

      {:ok, lv, _} =
        ctx.conn |> put_test_scope(ctx.viewer) |> live(show_path(project))

      render_click(lv, "remove_assignment", %{"uuid" => ctx.assignment.uuid})

      assert Projects.get_assignment(ctx.assignment.uuid),
             "a viewer deleted a task the floor reserved for managers"
    end
  end

  describe "a sub-project's task shown on the parent's page" do
    # Expanding a sub-project row draws its tasks on the parent's page, and
    # the page's buttons (and a board drag) act on them. The right is the
    # sub-project's own: one held in the parent never writes there.
    setup ctx do
      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(ctx.project.uuid, %{"name" => "Buildout"})

      task = fixture_task(%{"title" => "Pour the child foundation"})

      {:ok, child_task} =
        Projects.create_assignment(%{
          "project_uuid" => child.uuid,
          "task_uuid" => task.uuid,
          "status" => "todo"
        })

      {:ok, child} = Authz.set_overrides(child, %{"update_status" => "managers"})
      {:ok, child: child, link: link, child_task: child_task}
    end

    defp expanded(ctx, scope) do
      {:ok, lv, _} = ctx.conn |> put_test_scope(scope) |> live(show_path(ctx.project))
      html = render_click(lv, "toggle_subproject", %{"uuid" => ctx.link.uuid})
      assert html =~ "Pour the child foundation"
      lv
    end

    test "the parent's right does not complete, idle or move the child's task", ctx do
      lv = expanded(ctx, ctx.viewer)

      render_click(lv, "complete", %{"uuid" => ctx.child_task.uuid})
      render_click(lv, "make_idle", %{"uuid" => ctx.child_task.uuid})

      render_click(lv, "board_move", %{
        "fromStatus" => "todo",
        "moved_id" => ctx.child_task.uuid,
        "status" => "waiting",
        "ordered_ids" => [ctx.child_task.uuid]
      })

      assert Projects.get_assignment(ctx.child_task.uuid).status == "todo",
             "a right held in the parent changed a sub-project's task"
    end

    test "another spelling of the child's task is judged by the child's rights too", ctx do
      # The handlers resolve a task ref and an upper-case or padded uuid;
      # the child check compared the raw string, read any other spelling
      # as "not on this page", and let the parent's right write.
      lv = expanded(ctx, ctx.viewer)
      child = Projects.get_project(ctx.child.uuid)
      ref = "#{child.key}-#{Projects.get_assignment(ctx.child_task.uuid).number}"

      for spelling <- [String.upcase(ctx.child_task.uuid), " #{ctx.child_task.uuid} ", ref] do
        render_click(lv, "complete", %{"uuid" => spelling})
        render_click(lv, "make_idle", %{"uuid" => spelling})
      end

      assert Projects.get_assignment(ctx.child_task.uuid).status == "todo",
             "a right held in the parent changed a sub-project's task"
    end

    test "the owner, who holds the child's right, still acts on it", ctx do
      lv = expanded(ctx, ctx.owner)

      render_click(lv, "make_idle", %{"uuid" => ctx.child_task.uuid})

      assert Projects.get_assignment(ctx.child_task.uuid).status == "waiting"
    end
  end

  describe "the add/edit task form answers the same question the hub does" do
    # The form is its own ROUTE. The hub refusing to show the "Add task"
    # link is not a control — `/list/<uuid>/assignments/new` is one URL
    # away, and it used to load for anyone holding the module permission,
    # on any project, with the project's floors never consulted.
    setup do
      {:ok, user} =
        Auth.register_user(%{
          "email" => "outsider-#{System.unique_integer([:positive])}@example.com",
          "password" => "ActorPass123!"
        })

      # Holds "projects" (may enter the module) and nothing else — the
      # contractor shape the permission split exists to make possible.
      {:ok, outsider: fake_scope(user_uuid: user.uuid, permissions: ["projects"])}
    end

    test "a non-member cannot open the add-task form", ctx do
      assert {:error, {:live_redirect, %{flash: %{"error" => flash}}}} =
               ctx.conn
               |> put_test_scope(ctx.outsider)
               |> live("#{show_path(ctx.project)}/assignments/new")

      # Shaped like not-found: existence is information.
      assert flash =~ "not found"
    end

    test "a non-member cannot open the edit form for an existing task", ctx do
      assert {:error, {:live_redirect, %{flash: %{"error" => flash}}}} =
               ctx.conn
               |> put_test_scope(ctx.outsider)
               |> live("#{show_path(ctx.project)}/assignments/#{ctx.assignment.uuid}/edit")

      assert flash =~ "not found"
    end

    test "a member the floor allows still opens it — the deny isn't blanket", ctx do
      {:ok, lv, _} =
        ctx.conn
        |> put_test_scope(ctx.viewer)
        |> live("#{show_path(ctx.project)}/assignments/new")

      assert render(lv) =~ "Add task"
    end

    test "a viewer cannot open it when the floor says managers", ctx do
      {:ok, project} = Authz.set_overrides(ctx.project, %{"create_tasks" => "managers"})

      assert {:error, {:live_redirect, _}} =
               ctx.conn
               |> put_test_scope(ctx.viewer)
               |> live("#{show_path(project)}/assignments/new")
    end
  end

  describe "the assignee exception is about the task, not the project" do
    setup ctx do
      PhoenixKitProjects.StatusFixtures.seed_shared_status_entity!()
      {:ok, _} = Projects.start_project(ctx.project)
      {:ok, project} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

      {:ok, person} =
        Staff.create_person(%{
          "user_uuid" => ctx.viewer.user.uuid,
          "name" => "Vera Viewer",
          "employment_type" => "full_time"
        })

      {:ok, mine} =
        Projects.create_assignment(%{
          "project_uuid" => project.uuid,
          "task_uuid" => fixture_task().uuid,
          "status" => "todo",
          "assigned_person_uuid" => person.uuid
        })

      {:ok, mine: mine}
    end

    defp opened(ctx, scope) do
      {:ok, lv, _} = ctx.conn |> put_test_scope(scope) |> live(show_path(ctx.project))
      lv
    end

    test "their task's uuid does not change the project's workflow status", ctx do
      params = %{"status_slug" => "backlog", "uuid" => ctx.mine.uuid}

      html = ctx |> opened(ctx.viewer) |> render_click("change_workflow_status", params)

      assert Projects.get_project(ctx.project.uuid).current_status_slug == nil
      assert html =~ "You don&#39;t have permission to do that here."

      # The one the floor asks for still does, with the same event.
      ctx |> opened(ctx.owner) |> render_click("change_workflow_status", params)
      assert Projects.get_project(ctx.project.uuid).current_status_slug == "backlog"
    end

    test "whether their task is tracked in percent stays the floor's to say", ctx do
      ctx |> opened(ctx.viewer) |> render_click("toggle_tracking", %{"uuid" => ctx.mine.uuid})
      refute Projects.get_assignment(ctx.mine.uuid).track_progress

      ctx |> opened(ctx.owner) |> render_click("toggle_tracking", %{"uuid" => ctx.mine.uuid})
      assert Projects.get_assignment(ctx.mine.uuid).track_progress
    end
  end

  describe "the assignee exception survives the gate" do
    test "the assignee moves their own task despite a managers-only floor", ctx do
      # The interceptor resolves the task and passes it to can?/5 — without
      # that record the relationship grant can't fire and this person, who
      # the work was handed to, would be locked out of their own task.
      n = System.unique_integer([:positive])

      # A REAL auth user: create_person requires the link, and the
      # relationship grant resolves through person.user_uuid.
      {:ok, user} =
        Auth.register_user(%{
          "email" => "assignee-#{n}@example.com",
          "password" => "ActorPass123!"
        })

      {:ok, person} =
        Staff.create_person(%{
          "user_uuid" => user.uuid,
          "name" => "Anna Assignee",
          "employment_type" => "full_time"
        })

      {:ok, assignment} =
        Projects.create_assignment(%{
          "project_uuid" => ctx.project.uuid,
          "task_uuid" => fixture_task().uuid,
          "status" => "todo",
          "assigned_person_uuid" => person.uuid
        })

      {:ok, project} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

      # No project role at all — the ONLY thing that lets them act is
      # being the assignee.
      assignee_scope = fake_scope(user_uuid: user.uuid, permissions: ["projects"])
      {:ok, _} = Members.add_member(project, user.uuid, role: "viewer")

      {:ok, lv, _} =
        ctx.conn |> put_test_scope(assignee_scope) |> live(show_path(project))

      render_click(lv, "complete", %{"uuid" => assignment.uuid})
      render_submit(lv, "next_up_confirm", %{"uuid" => assignment.uuid})

      assert Projects.get_assignment(assignment.uuid).status == "done",
             "the assignee was blocked from their own task"
    end
  end
end
