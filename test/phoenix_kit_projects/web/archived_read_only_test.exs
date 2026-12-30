defmodule PhoenixKitProjects.Web.ArchivedReadOnlyTest do
  @moduledoc """
  An archived project's tasks are read-only: the resolver refuses the work
  actions to everyone, the page draws no control for them and says why, and
  restoring still works for who may archive.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Authz, Projects}

  @work ~w(create_tasks edit_tasks delete_tasks assign_tasks update_status set_health)a
  @rest ~w(view comment log_time log_time_for_others upload_files manage_members
           manage_modules edit_settings archive_project delete_project)a
  @refusal "This project is archived. Unarchive it to change its tasks."

  defp archive!(project) do
    {:ok, archived} = Projects.archive_project(Projects.get_project(project.uuid))
    archived
  end

  defp status(row), do: Projects.get_assignment(row.uuid).status

  defp open(ctx, scope, project) do
    {:ok, lv, _} =
      ctx.conn
      |> put_test_scope(scope)
      |> live("/en/admin/projects/#{project.uuid}")

    lv
  end

  describe "the resolver" do
    setup do: tree!(:person)

    test "refuses the work actions to a site admin, by struct and by uuid", ctx do
      admin = fake_scope(user_uuid: user!("admin").uuid)
      route = archive!(ctx.route)

      for action <- @work do
        refute Authz.can?(admin, route, action), "#{action}"
        refute Authz.can?(admin, route.uuid, action), "#{action} by uuid"
        refute Authz.offers?(admin, route, action), "#{action} offered"
      end

      for action <- @rest do
        assert Authz.can?(admin, route, action), "#{action}"
        assert Authz.can?(admin, route.uuid, action), "#{action} by uuid"
      end
    end

    test "refuses the assignee's own task too, through every door", ctx do
      worker = worker_scope(ctx.user)
      block = archive!(ctx.block)
      rows = [ctx.mine, ctx.others]

      refute Authz.can?(worker, block, :update_status, ctx.mine)
      refute Authz.assignee_may?(worker, block, :update_status, ctx.mine)
      assert Authz.can_each(worker, block, :update_status, rows) == MapSet.new()
      assert Authz.assignee_each(worker, block, :update_status, rows) == MapSet.new()

      # Reading and logging time stay.
      assert Authz.can?(worker, block, :view)
      assert Authz.can?(worker, block, :log_time, ctx.mine)
      assert Authz.assignee_may?(worker, block, :log_time, ctx.mine)
    end

    test "answers an API key's role the same way", ctx do
      route = archive!(ctx.route)

      for action <- @work do
        refute Authz.can_role?(route, "manager", action), "#{action}"
        refute Authz.can_role?(route, "owner", action), "#{action}"
      end

      assert Authz.can_role?(route, "manager", :view)
      assert Authz.can_role?(route, "owner", :archive_project)
      assert Authz.can_role?(Projects.get_project(ctx.block.uuid), "manager", :update_status)
    end

    test "only the project's own mark counts, not a parent's", ctx do
      admin = fake_scope(user_uuid: user!("admin").uuid)
      archive!(ctx.route)

      assert Authz.can?(admin, Projects.get_project(ctx.block.uuid), :update_status)
    end
  end

  # The flag off draws every control and refuses at the event; on, it draws
  # per viewer. An archived project reads the same either way.
  for flag? <- [false, true] do
    describe "the page, assignee_access #{if flag?, do: "on", else: "off"}" do
      setup do
        ctx = tree!(:person)
        unless unquote(flag?), do: flag!(ctx.route, false)
        admin = fake_scope(user_uuid: user!("admin").uuid)
        Map.put(ctx, :admin, admin)
      end

      test "draws no work control and refuses the events, saying why", ctx do
        block = archive!(ctx.block)
        lv = open(ctx, ctx.admin, block)

        for event <- ~w(start_task complete ask_reopen make_idle detach_subproject) do
          refute has_element?(lv, ~s([phx-click="#{event}"])), "#{event} drawn"
        end

        refute has_element?(lv, ~s([phx-value-assignment="#{ctx.mine.uuid}"]))
        refute render(lv) =~ "remove_assignment"

        for {event, params} <- [
              {"start_task", %{}},
              {"complete", %{}},
              {"set_status", %{"status" => "done"}},
              {"remove_assignment", %{}},
              {"save_deadline", %{"date" => "2030-01-01"}}
            ] do
          html = render_click(lv, event, Map.put(params, "uuid", ctx.mine.uuid))
          assert html =~ @refusal, "#{event} not refused as archived"
          assert status(ctx.mine) == "todo", "#{event} moved the task"
        end

        assert render_click(lv, "save_health", %{"status" => "concerned"}) =~ @refusal
      end

      test "who may archive still restores, and the controls come back", ctx do
        block = archive!(ctx.block)
        lv = open(ctx, ctx.admin, block)

        lv |> element(~s([phx-click="unarchive_project"])) |> render_click()

        assert Projects.get_project(block.uuid).archived_at == nil
        assert has_element?(lv, ~s([phx-click="start_task"][phx-value-uuid="#{ctx.mine.uuid}"]))
      end

      test "an archived block on a live page refuses its own rows only", ctx do
        archive!(ctx.block)
        lv = open(ctx, ctx.admin, ctx.route)
        render_click(lv, "toggle_subproject", %{"uuid" => ctx.block_link.uuid})

        refute has_element?(lv, ~s([phx-click="start_task"][phx-value-uuid="#{ctx.mine.uuid}"]))

        assert has_element?(
                 lv,
                 ~s([phx-click="start_task"][phx-value-uuid="#{ctx.root_task.uuid}"])
               )

        assert render_click(lv, "complete", %{"uuid" => ctx.mine.uuid}) =~ @refusal
        assert status(ctx.mine) == "todo"
      end
    end
  end

  test "someone who moves only their own tasks is told it is archived", ctx do
    fixtures = tree!(:person)
    ctx = Map.merge(ctx, fixtures)
    block = archive!(ctx.block)
    lv = open(ctx, worker_scope(ctx.user), block)

    assert render_click(lv, "complete", %{"uuid" => ctx.mine.uuid}) =~ @refusal
    assert status(ctx.mine) == "todo"
  end

  describe "a task window open while its project is archived" do
    setup do: tree!(:person)

    # In a drawer over the project's page: the status menu is drawn there.
    defp window(ctx) do
      viewer = user!("viewer")

      {:ok, _} =
        PhoenixKitProjects.Members.add_member(ctx.block, viewer.uuid, role: "manager")

      {:ok, lv, _} =
        live_isolated(ctx.conn, PhoenixKitProjects.Web.AssignmentViewLive,
          session: %{
            "project_id" => ctx.block.uuid,
            "id" => ctx.mine.uuid,
            "current_user_uuid" => viewer.uuid,
            "mode" => "emit",
            "pubsub_topic" => "archived-window-#{uniq()}",
            "frame_ref" => 1,
            "step_intents" => "1"
          }
        )

      lv
    end

    defp controls(lv),
      do:
        for(
          part <- [
            ~s([phx-click="edit"]),
            ~s([phx-click="rename_start"]),
            ~s([phx-click*="step"])
          ],
          do: has_element?(lv, part)
        )

    test "loses its controls, and has them back when it is restored", ctx do
      lv = window(ctx)
      assert controls(lv) == [true, true, true]

      block = archive!(ctx.block)
      assert controls(lv) == [false, false, false]

      {:ok, _} = Projects.unarchive_project(block)
      assert controls(lv) == [true, true, true]
    end
  end

  describe "the task form's address" do
    setup do: tree!(:person)

    test "of an archived project says why, not that there is none", ctx do
      route = archive!(ctx.block)
      admin = fake_scope(user_uuid: user!("admin").uuid)
      conn = put_test_scope(ctx.conn, admin)

      for path <- ["assignments/new", "assignments/#{ctx.mine.uuid}/edit"] do
        assert {:error, {:live_redirect, %{flash: flash}}} =
                 live(conn, "/en/admin/projects/#{route.uuid}/#{path}")

        assert flash["error"] == @refusal, path
      end
    end

    test "says Project not found. to someone who may not see it", ctx do
      route = archive!(ctx.block)
      user!("first")
      stranger = user!("stranger")
      conn = put_test_scope(ctx.conn, worker_scope(stranger))

      assert {:error, {:live_redirect, %{flash: flash}}} =
               live(conn, "/en/admin/projects/#{route.uuid}/assignments/new")

      assert flash["error"] == "Project not found."
    end
  end
end
