defmodule PhoenixKitProjects.Web.RefusalLiveTest do
  @moduledoc """
  What the project page does when the conditions or the strict order stop a
  move: the reason is said (a flash, or the typed list's own reply), nothing
  is written, the "Done" dialogs are not opened for a task that cannot be
  closed, and no failed line is left in the history — nothing was tried.
  Each refusal has its twin that goes through, since a crash in the rule
  would look like a silent refusal.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Checks, Extensions, Features, Outline, Projects}
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Test.Repo

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "refusal-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    {:ok, conn: conn, project: project}
  end

  defp task!(project, title, checks \\ [], status \\ "todo") do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => status},
        checks: checks
      )

    a
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}
  defp show(ctx), do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}")
  defp status(a), do: Projects.get_assignment(a.uuid).status
  defp dialog(ctx), do: "#project-next-up-#{ctx.project.uuid}"

  defp tick_all!(a),
    do: for(x <- Checks.list(a.uuid), do: {:ok, _} = Checks.tick(x.uuid, assignment_uuid: a.uuid))

  defp failed_entries(uuid),
    do: Enum.filter(list_activities(), &(&1.resource_uuid == uuid and &1.mode == "failed"))

  describe "a blocker in a project the viewer cannot open" do
    setup ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      gate = task!(ctx.project, "Gate")

      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(ctx.project.uuid, %{"name" => "Kid"})

      {:ok, _} = Projects.start_project(child)
      inner = task!(child, "Inner")
      {:ok, _} = Projects.add_dependency(link.uuid, gate.uuid)

      {:ok, user} =
        Auth.register_user(%{
          "email" => "kid-only-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = PhoenixKitProjects.Members.add_member(child, user.uuid, role: "member")

      %{
        child: child,
        inner: inner,
        member_scope: fake_scope(user_uuid: user.uuid, permissions: ["projects"])
      }
    end

    test "the member of the sub-project alone is not told the title of the row above", ctx do
      conn = put_test_scope(ctx.conn, ctx.member_scope)
      {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.child.uuid}")

      html = render_click(view, "start_task", %{"uuid" => ctx.inner.uuid})

      assert html =~ "outside this project"
      refute html =~ "Gate"
      assert status(ctx.inner) == "todo"
    end

    test "the twin: someone who runs the project above is told its title", ctx do
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.child.uuid}")

      html = render_click(view, "start_task", %{"uuid" => ctx.inner.uuid})

      assert html =~ "Close these first"
      assert html =~ "Gate"
    end
  end

  describe "start" do
    test "start_task: the reason is said, the task stays, no failed line", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = show(ctx)

      html = render_click(view, "start_task", %{"uuid" => a.uuid})
      assert html =~ "Tick the conditions first"
      assert html =~ "Keys"
      assert status(a) == "todo"
      assert failed_entries(a.uuid) == []
    end

    test "the twin: ticked, the same click starts it", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      tick_all!(a)
      {:ok, view, _} = show(ctx)

      render_click(view, "start_task", %{"uuid" => a.uuid})
      assert status(a) == "in_progress"
    end

    test "set_status from the card's menu is refused the same way", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = show(ctx)

      html =
        render_click(view, "set_status", %{
          "uuid" => a.uuid,
          "status" => "in_progress",
          "from" => "todo"
        })

      assert html =~ "Tick the conditions first"
      assert status(a) == "todo"
    end

    test "a drop on the board is refused and the card goes back", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = show(ctx)

      render_hook(view, "board_move", %{
        "fromStatus" => "todo",
        "moved_id" => a.uuid,
        "status" => "in_progress",
        "ordered_ids" => [a.uuid]
      })

      assert status(a) == "todo"
      assert_push_event(view, "pkp-board:revert", %{uuid: uuid})
      assert uuid == a.uuid
    end

    test "the slider moving off zero starts the task, so it is judged", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = show(ctx)

      html = render_click(view, "update_progress", %{"uuid" => a.uuid, "progress_pct" => "50"})
      assert html =~ "Tick the conditions first"
      assert Projects.get_assignment(a.uuid).progress_pct == 0
      assert failed_entries(a.uuid) == []
    end
  end

  describe "done" do
    test "complete: no dialog for a task that cannot be closed", ctx do
      a = task!(ctx.project, "Measure", [c("finish", "Paid")])
      {:ok, view, _} = show(ctx)

      html = render_click(view, "complete", %{"uuid" => a.uuid})
      refute has_element?(view, dialog(ctx))
      assert html =~ "Paid"
      assert status(a) == "todo"
      assert failed_entries(a.uuid) == []
    end

    test "the twin: with the condition ticked the same click opens the dialog", ctx do
      a = task!(ctx.project, "Measure", [c("finish", "Paid")])
      tick_all!(a)
      {:ok, view, _} = show(ctx)

      render_click(view, "complete", %{"uuid" => a.uuid})
      assert has_element?(view, dialog(ctx))

      render_submit(view, "next_up_confirm", %{"uuid" => a.uuid})
      assert status(a) == "done"
    end

    test "a parent whose subtask cannot close: refused before the subtasks question", ctx do
      parent = task!(ctx.project, "Parent")
      child = task!(ctx.project, "Child", [c("finish", "Child paid")])
      {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)
      {:ok, view, _} = show(ctx)

      html = render_click(view, "complete", %{"uuid" => parent.uuid})
      refute has_element?(view, dialog(ctx))
      refute has_element?(view, "#confirm-action-modal")
      assert html =~ "Child paid"
      assert status(parent) == "todo"
      assert status(child) == "todo"
    end

    test "a condition added while the dialog is open: the confirm is refused and nothing is written",
         ctx do
      a = task!(ctx.project, "Measure")
      waiting = task!(ctx.project, "Waits for Measure", [], "waiting")
      {:ok, _} = Projects.add_dependency(waiting.uuid, a.uuid)
      {:ok, view, _} = show(ctx)

      render_click(view, "complete", %{"uuid" => a.uuid})
      assert has_element?(view, dialog(ctx))
      assert has_element?(view, dialog(ctx), "Waits for Measure")

      {:ok, _} = Checks.replace(Projects.get_assignment(a.uuid), [c("finish", "Paid")])

      html = render_submit(view, "next_up_confirm", %{"uuid" => a.uuid})

      assert html =~ "Tick the conditions first"
      assert html =~ "Paid"
      assert status(a) == "todo"
      # What the same confirm would have released is as it was.
      assert status(waiting) == "waiting"
      assert failed_entries(a.uuid) == []
    end

    test "a refused confirm keeps the dialog with what was typed, and the next one goes through",
         ctx do
      :ok = PhoenixKitProjects.DataCase.with_comments_module()
      a = task!(ctx.project, "Measure")
      waiting = task!(ctx.project, "Waits for Measure", [], "waiting")
      {:ok, _} = Projects.add_dependency(waiting.uuid, a.uuid)
      {:ok, view, _} = show(ctx)
      render_click(view, "complete", %{"uuid" => a.uuid})
      {:ok, _} = Checks.replace(Projects.get_assignment(a.uuid), [c("finish", "Paid")])

      typed = %{
        "uuid" => a.uuid,
        "done_note" => "The keys are in the office.",
        "notes" => %{waiting.uuid => "Mind the step."}
      }

      render_submit(view, "next_up_confirm", typed)

      # Why, inside the dialog: a flash would sit under it.
      assert has_element?(view, dialog(ctx) <> " [role=alert]", "Paid")
      assert has_element?(view, ~s([name=done_note][value="The keys are in the office."]))
      assert has_element?(view, ~s([name="notes[#{waiting.uuid}]"][value="Mind the step."]))
      assert PhoenixKitComments.list_comments("assignment", a.uuid) == []

      {:ok, _} = Checks.replace(Projects.get_assignment(a.uuid), [])
      view |> element("[phx-submit='next_up_confirm']") |> render_submit()

      refute has_element?(view, dialog(ctx))
      assert status(a) == "done"
      assert [note] = PhoenixKitComments.list_comments("assignment", a.uuid)
      assert note.content == "The keys are in the office."
      assert [next] = PhoenixKitComments.list_comments("assignment", waiting.uuid)
      assert next.content == "Mind the step."
    end

    test "outline_tick: the list's own reply carries the reason, and no dialog opens", ctx do
      a = task!(ctx.project, "Measure", [c("finish", "Paid")])
      {:ok, view, _} = show(ctx)

      render_hook(view, "outline_tick", %{"id" => a.uuid, "done" => true})
      assert_reply(view, %{error: message})
      assert message =~ "Paid"
      refute has_element?(view, dialog(ctx))
      assert status(a) == "todo"
    end

    test "outline_tick: the twin asks, as before", ctx do
      a = task!(ctx.project, "Measure", [c("finish", "Paid")])
      tick_all!(a)
      {:ok, view, _} = show(ctx)

      render_hook(view, "outline_tick", %{"id" => a.uuid, "done" => true})
      assert_reply(view, %{asked: true})
    end

    test "the refusal does not leak into the next tick", ctx do
      stuck = task!(ctx.project, "Stuck", [c("finish", "Paid")])
      free = task!(ctx.project, "Free")
      {:ok, view, _} = show(ctx)

      render_hook(view, "outline_tick", %{"id" => stuck.uuid, "done" => true})
      assert_reply(view, %{error: _})

      render_hook(view, "outline_tick", %{"id" => free.uuid, "done" => true})
      assert_reply(view, %{asked: true})
    end
  end

  describe "outline_tick the page does not take" do
    test "a step of a feature that is off answers the list itself, not only a flash", ctx do
      a = task!(ctx.project, "Measure")
      {:ok, _} = Extensions.disable(ctx.project, "tasks")
      {:ok, view, _} = show(ctx)

      render_hook(view, "outline_tick", %{"id" => a.uuid, "done" => true})
      assert_reply(view, %{error: message})
      assert message =~ "turned off"
      assert status(a) == "todo"
    end
  end

  describe "the strict order" do
    test "an order refusal names the task to close first", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      first = task!(ctx.project, "Walls")
      second = task!(ctx.project, "Paint")
      {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)
      {:ok, view, _} = show(ctx)

      html = render_click(view, "start_task", %{"uuid" => second.uuid})
      assert html =~ "Close these first"
      assert html =~ "Walls"
      assert status(second) == "todo"

      {1, _} =
        Repo.update_all(
          from(x in Assignment, where: x.uuid == ^first.uuid),
          set: [status: "done"]
        )

      render_click(view, "start_task", %{"uuid" => second.uuid})
      assert status(second) == "in_progress"
    end
  end
end
