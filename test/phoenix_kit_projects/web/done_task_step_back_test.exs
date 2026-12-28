defmodule PhoenixKitProjects.Web.DoneTaskStepBackTest do
  @moduledoc """
  The status menu takes a done task back to "waiting" or "in progress" only
  through the reopen's dialog, which keeps the status picked. A board drag
  and the list's tick ask nothing.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.Test.Repo, as: TestRepo
  alias PhoenixKitProjects.Web.AssignmentViewLive

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "back-#{System.unique_integer([:positive])}@example.com",
        "password" => "BackPass123!"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    project = fixture_project(%{"start_mode" => "immediate"})
    task = fixture_task(%{"title" => "Fit the doors"})

    {:ok, a} =
      Projects.create_assignment(%{
        "project_uuid" => project.uuid,
        "task_uuid" => task.uuid,
        "status" => "done"
      })

    {:ok, view, _} = live(conn, "/en/admin/projects/#{project.uuid}")

    %{conn: conn, user: user, project: project, a: a, view: view}
  end

  defp status(a), do: Projects.get_assignment(a.uuid).status

  defp pick(view, a, to),
    do: render_click(view, "set_status", %{"uuid" => a.uuid, "status" => to, "from" => "done"})

  defp logged(a) do
    import Ecto.Query, only: [from: 2]

    TestRepo.one(
      from(e in Entry,
        where: e.resource_uuid == ^a.uuid and e.action == "projects.assignment_reopened",
        where: is_nil(e.target_uuid),
        select: e.metadata
      )
    )
  end

  for to <- ~w(waiting in_progress todo) do
    test "picking #{to} asks first, then goes where picked", %{view: view, a: a} do
      html = pick(view, a, unquote(to))

      assert html =~ ~s(id="pkp-dialog-reopen-)
      assert status(a) == "done"

      view
      |> form("form[id^=reopen-form-]")
      |> render_submit(%{"reason" => "The hinge is loose"})

      assert status(a) == unquote(to)
      assert %{"reason" => "The hinge is loose"} = logged(a)

      row = Projects.get_assignment(a.uuid)
      assert {row.completed_at, row.progress_pct} == {nil, 0}
    end
  end

  test "into in progress the person is stamped as the one who started", ctx do
    pick(ctx.view, ctx.a, "in_progress")
    ctx.view |> form("form[id^=reopen-form-]") |> render_submit()

    assert Projects.get_assignment(ctx.a.uuid).started_by_uuid == ctx.user.uuid
  end

  test "a target the row is not offered is not taken", %{view: view, a: a} do
    pick(view, a, "todo")
    render_submit(view, "reopen", %{"uuid" => a.uuid, "to" => "done_twice"})

    assert status(a) == "todo"
  end

  test "in progress is not taken with that step off", %{view: view, a: a, project: p} do
    {:ok, _} = PhoenixKitProjects.Features.set_flags(p, %{"in_progress" => false})

    pick(view, a, "todo")
    render_submit(view, "reopen", %{"uuid" => a.uuid, "to" => "in_progress"})

    assert status(a) == "todo"
  end

  test "a board drag asks nothing", %{view: view, a: a} do
    render_click(view, "board_move", %{
      "fromStatus" => "done",
      "moved_id" => a.uuid,
      "status" => "waiting"
    })

    assert status(a) == "waiting"
  end

  test "a task not done is moved at once", %{view: view, a: a} do
    render_click(view, "board_move", %{
      "fromStatus" => "done",
      "moved_id" => a.uuid,
      "status" => "todo"
    })

    html =
      render_click(view, "set_status", %{
        "uuid" => a.uuid,
        "status" => "waiting",
        "from" => "todo"
      })

    refute html =~ ~s(id="pkp-dialog-reopen-)
    assert status(a) == "waiting"
  end

  test "the task window asks for the same, naming the status picked", ctx do
    topic = "back-#{System.unique_integer([:positive])}"
    PhoenixKitProjects.PubSub.subscribe(topic)

    {:ok, window, _} =
      live_isolated(ctx.conn, AssignmentViewLive,
        session: %{
          "project_id" => ctx.project.uuid,
          "id" => ctx.a.uuid,
          "current_user_uuid" => ctx.user.uuid,
          "mode" => "emit",
          "pubsub_topic" => topic,
          "frame_ref" => 7,
          "step_intents" => "1"
        }
      )

    window |> element("#view-status-#{ctx.a.uuid}-waiting") |> render_click()

    assert_receive {:projects, :intent, %{event: "ask_reopen", to: "waiting"} = intent}

    send(ctx.view.pid, {:projects, :intent, %{intent | user_uuid: ctx.user.uuid}})

    assert has_element?(ctx.view, ~s(form[id^=reopen-form-] input[name="to"][value="waiting"]))
    assert status(ctx.a) == "done"
  end
end
