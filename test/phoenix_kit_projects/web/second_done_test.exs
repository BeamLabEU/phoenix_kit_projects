defmodule PhoenixKitProjects.Web.SecondDoneTest do
  @moduledoc """
  A Done on a task somebody has closed already: nothing is written, the
  first person stays on it, and the second is told who and when. A comment
  typed in a dialog that was open meanwhile is kept on the task's thread.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{ApiKeys, Projects, QueryCounter}
  alias PhoenixKitProjects.Test.Repo

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("owner")
    first = user!("first")
    person!(first, %{name: "Fay First"})
    second = user!("second")
    person!(second, %{name: "Sam Second"})

    project = fixture_project(%{"start_mode" => "immediate"})
    task = task!(project, "Paint the hall")

    {:ok, project: project, task: task, first: first, second: second, conn: conn}
  end

  defp show(ctx) do
    conn = put_test_scope(ctx.conn, fake_scope(user_uuid: ctx.second.uuid))
    {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.project.uuid}")
    view
  end

  defp close!(ctx) do
    {:ok, done} = Projects.complete_assignment(ctx.task, ctx.first.uuid)
    done
  end

  defp stamps(ctx) do
    a = Projects.get_assignment(ctx.task.uuid)
    {a.status, a.completed_by_uuid, a.completed_at}
  end

  for {name, event, params} <- [
        {"the button's Done", "complete", %{}},
        {"the status menu's Done", "set_status", %{"status" => "done", "from" => "todo"}}
      ] do
    test "#{name} writes nothing and says who closed it", ctx do
      view = show(ctx)
      close!(ctx)
      before = stamps(ctx)

      html =
        render_click(
          view,
          unquote(event),
          Map.put(unquote(Macro.escape(params)), "uuid", ctx.task.uuid)
        )

      assert html =~ "Already done by Fay First"
      assert stamps(ctx) == before
      assert {"done", by, _} = before
      assert by == ctx.first.uuid
      refute_activity_logged("projects.assignment_completed", actor_uuid: ctx.second.uuid)
    end
  end

  test "a list tick on a closed task writes nothing", ctx do
    view = show(ctx)
    close!(ctx)
    before = stamps(ctx)

    render_hook(view, "outline_tick", %{"id" => ctx.task.uuid, "done" => true})
    assert_reply(view, %{asked: false})
    assert stamps(ctx) == before
  end

  test "a dialog open meanwhile says the same and keeps its comment", ctx do
    :ok = PhoenixKitProjects.DataCase.with_comments_module()
    view = show(ctx)
    render_click(view, "complete", %{"uuid" => ctx.task.uuid})
    close!(ctx)
    before = stamps(ctx)

    html =
      render_submit(view, "next_up_confirm", %{
        "uuid" => ctx.task.uuid,
        "done_note" => "The keys are in the office."
      })

    assert html =~ "Already done by Fay First"
    assert stamps(ctx) == before
    refute has_element?(view, "#project-next-up-#{ctx.project.uuid}")
    assert [comment] = PhoenixKitComments.list_comments("assignment", ctx.task.uuid)
    assert comment.content == "The keys are in the office."
    assert comment.user_uuid == ctx.second.uuid
  end

  test "the comment is not kept for someone who may not comment", ctx do
    :ok = PhoenixKitProjects.DataCase.with_comments_module()

    {:ok, _} =
      PhoenixKitProjects.Extensions.disable(ctx.project, "discussions", actor_uuid: nil)

    view = show(ctx)
    render_click(view, "complete", %{"uuid" => ctx.task.uuid})
    close!(ctx)

    render_submit(view, "next_up_confirm", %{"uuid" => ctx.task.uuid, "done_note" => "Lost"})

    assert PhoenixKitComments.list_comments("assignment", ctx.task.uuid) == []
  end

  test "the context's completion keeps the first person too", ctx do
    close!(ctx)
    before = stamps(ctx)

    # `ctx.task` still says it is open.
    assert {:ok, %{status: "done"}} = Projects.complete_assignment(ctx.task, ctx.second.uuid)
    assert stamps(ctx) == before
  end

  # Closed after the caller read it as open, before it writes.
  describe "closed at the very moment" do
    @status_read ~s(SELECT p0."status", p0."project_uuid" FROM "phoenix_kit_project_assignments")

    defp closed_between(ctx, task, fun),
      do:
        QueryCounter.between(
          @status_read,
          fn -> {:ok, _} = Projects.complete_assignment(task, ctx.first.uuid) end,
          fun
        )

    test "the context says it was closed already", ctx do
      assert {:already, %{status: "done"} = a} =
               closed_between(ctx, ctx.task, fn ->
                 Projects.close_assignment(ctx.task, ctx.second.uuid)
               end)

      assert a.completed_by_uuid == ctx.first.uuid
      assert {:already, _} = Projects.close_assignment(ctx.task, ctx.second.uuid)
    end

    test "a deleted task is not found", ctx do
      Repo.delete!(ctx.task)
      assert Projects.close_assignment(ctx.task, ctx.second.uuid) == {:error, :not_found}
      assert Projects.complete_assignment(ctx.task, ctx.second.uuid) == {:error, :not_found}
    end

    test "the task form's tick leaves no line of the second person", ctx do
      sub = subtask!(ctx.task, "Prime")
      conn = put_test_scope(ctx.conn, fake_scope(user_uuid: ctx.second.uuid))
      path = "/en/admin/projects/#{ctx.project.uuid}/assignments/#{ctx.task.uuid}/edit"
      {:ok, view, _} = live(conn, path)
      render_click(view, "subtask_toggle", %{"uuid" => sub.uuid})

      closed_between(ctx, sub, fn -> view |> form("#assignment-form") |> render_submit() end)

      a = Projects.get_assignment(sub.uuid)
      assert {a.status, a.completed_by_uuid} == {"done", ctx.first.uuid}

      # The step's own line; the parent that closed with it has another.
      refute_activity_logged("projects.assignment_completed",
        actor_uuid: ctx.second.uuid,
        resource_uuid: sub.uuid
      )
    end

    test "a task started at that moment keeps the dialog and its comment", ctx do
      view = show(ctx)
      render_click(view, "complete", %{"uuid" => ctx.task.uuid})
      started = fn -> Projects.update_assignment_status(ctx.task, %{status: "in_progress"}) end

      # After the page read the task for the confirm, before it writes.
      QueryCounter.between(~s(FROM "phoenix_kit_project_modules"), started, fn ->
        render_submit(view, "next_up_confirm", %{
          "uuid" => ctx.task.uuid,
          "done_note" => "The keys are in the office."
        })
      end)

      assert has_element?(view, "#project-next-up-#{ctx.project.uuid} [role=alert]", "changed")
      assert has_element?(view, ~s([name=done_note][value="The keys are in the office."]))

      view |> element("[phx-submit='next_up_confirm']") |> render_submit()
      assert {"done", _, _} = stamps(ctx)
    end

    test "the API answers as for a task already done, with no line", ctx do
      {:ok, _key, token} =
        ApiKeys.create(ctx.project, %{"name" => "Agent", "role" => "manager"},
          actor_uuid: ctx.second.uuid
        )

      post = fn ->
        ctx.conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("idempotency-key", Ecto.UUID.generate())
        |> post("/api/projects/v1/tasks/#{ctx.task.uuid}/complete", "{}")
        |> json_response(409)
      end

      late = closed_between(ctx, ctx.task, post)
      assert late["error"]["code"] == "invalid_transition"
      assert late["error"] == post.()["error"]
      refute_activity_logged("projects.assignment_completed", actor_uuid: ctx.second.uuid)
    end
  end

  test "a task closed by nobody known is only said to be done", ctx do
    view = show(ctx)
    {:ok, _} = Projects.complete_assignment(ctx.task, nil)

    html = render_click(view, "complete", %{"uuid" => ctx.task.uuid})
    assert html =~ "Already done."
    refute html =~ "Already done by"
  end
end
