defmodule PhoenixKitProjects.Web.RefusalFormTest do
  @moduledoc """
  The task's form when the conditions or the strict order stop a move: the
  save says why and stays open, a subtask tick kept back says why, and a NEW
  task of a strictly ordered project cannot be offered (or forced into)
  "In progress" or "Done". Every refusal has its twin that goes through.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Checks, Features, Outline, Projects}

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "refusal-form-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    {:ok, conn: conn, project: project}
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp task!(project, title, checks \\ []) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => "todo"},
        checks: checks
      )

    a
  end

  defp edit(ctx, a),
    do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}/edit")

  defp status(a), do: Projects.get_assignment(a.uuid).status

  defp tick_all!(a),
    do: for(x <- Checks.list(a.uuid), do: {:ok, _} = Checks.tick(x.uuid, assignment_uuid: a.uuid))

  defp failed_entries(uuid),
    do: Enum.filter(list_activities(), &(&1.resource_uuid == uuid and &1.mode == "failed"))

  describe "save of a task being edited" do
    test "a status the conditions stop: the reason is said, nothing is written, no failed line",
         ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = edit(ctx, a)

      view
      |> form("#assignment-form", assignment: %{status: "in_progress"})
      |> render_submit()

      assert has_element?(view, "#assignment-form")
      assert has_element?(view, "#assignment-status-error", "Tick the conditions first")
      assert has_element?(view, "#assignment-status-error", "Keys")
      assert has_element?(view, "#assignment-save-state", "Not saved")
      assert status(a) == "todo"
      assert failed_entries(a.uuid) == []
    end

    test "the reason goes when the status is changed, not only when a save succeeds", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = edit(ctx, a)

      view |> form("#assignment-form", assignment: %{status: "in_progress"}) |> render_change()
      view |> form("#assignment-form", assignment: %{status: "in_progress"}) |> render_submit()
      assert has_element?(view, "#assignment-status-error")

      # a change that leaves the status where it is keeps what was said ...
      view |> form("#assignment-form", assignment: %{status: "in_progress"}) |> render_change()
      assert has_element?(view, "#assignment-status-error", "Keys")

      # ... a different status takes it away at once, before any save
      view |> form("#assignment-form", assignment: %{status: "todo"}) |> render_change()
      refute has_element?(view, "#assignment-status-error")
      assert status(a) == "todo"
    end

    test "the twin: with the condition ticked the same save goes through", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      tick_all!(a)
      {:ok, view, _} = edit(ctx, a)

      view |> form("#assignment-form", assignment: %{status: "in_progress"}) |> render_submit()
      assert status(a) == "in_progress"
    end

    test "a tick of a subtask the conditions stop is said at the save", ctx do
      parent = task!(ctx.project, "Parent")
      child = task!(ctx.project, "Child", [c("finish", "Child paid")])
      {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)
      {:ok, view, _} = edit(ctx, parent)

      render_click(view, "subtask_toggle", %{"uuid" => child.uuid})
      result = view |> form("#assignment-form", assignment: %{status: "todo"}) |> render_submit()
      {:ok, _view, html} = follow_redirect(result, ctx.conn)

      assert html =~ "Child paid"
      assert status(child) == "todo"
      assert failed_entries(child.uuid) == []
    end

    test "the twin: the tick of a subtask with nothing to tick is written", ctx do
      parent = task!(ctx.project, "Parent")
      child = task!(ctx.project, "Child")
      {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)
      {:ok, view, _} = edit(ctx, parent)

      render_click(view, "subtask_toggle", %{"uuid" => child.uuid})
      view |> form("#assignment-form", assignment: %{status: "todo"}) |> render_submit()
      assert status(child) == "done"
    end
  end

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
          "email" => "form-kid-only-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = PhoenixKitProjects.Members.add_member(child, user.uuid, role: "member")

      %{
        child: child,
        inner: inner,
        member_scope: fake_scope(user_uuid: user.uuid, permissions: ["projects"])
      }
    end

    defp start_from_form(conn, ctx) do
      {:ok, view, _} =
        live(conn, "/en/admin/projects/#{ctx.child.uuid}/assignments/#{ctx.inner.uuid}/edit")

      view
      |> form("#assignment-form", assignment: %{status: "in_progress"})
      |> render_submit()

      view
    end

    test "the sub-project's member is not told the title of the row above", ctx do
      view = start_from_form(put_test_scope(ctx.conn, ctx.member_scope), ctx)

      assert has_element?(view, "#assignment-status-error", "outside this project")
      refute has_element?(view, "#assignment-status-error", "Gate")
      assert status(ctx.inner) == "todo"
    end

    test "the twin: someone who runs the project above is told its title", ctx do
      view = start_from_form(ctx.conn, ctx)

      assert has_element?(view, "#assignment-status-error", "Gate")
      assert status(ctx.inner) == "todo"
    end
  end

  describe "a library task that pulls in another one" do
    # A library task's conditions come along where the project has conditions.
    setup ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"conditions" => true})
      :ok
    end

    defp library_pair!(root_checks) do
      {:ok, pre} = Projects.create_task(%{"title" => "Pre #{System.unique_integer([:positive])}"})

      {:ok, root} =
        Projects.create_task(%{
          "title" => "Root #{System.unique_integer([:positive])}",
          "checks" => root_checks
        })

      {:ok, _} = Projects.add_task_dependency(root.uuid, pre.uuid)
      {root, pre}
    end

    defp add_from_library(ctx, root, status) do
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/new")
      _ = view |> element("button[phx-value-tab='existing']") |> render_click()
      render_click(view, "library_toggle", %{"uuid" => root.uuid})

      {view,
       view
       |> form("#assignment-form", assignment: %{status: status}, task_mode: "existing")
       |> render_submit()}
    end

    test "made done while the library's conditions are unticked: refused, said, nothing is made",
         ctx do
      {root, _pre} = library_pair!([c("start", "Keys")])
      {view, _result} = add_from_library(ctx, root, "done")

      assert render(view) =~ "Tick the conditions first"
      assert Projects.list_assignments(ctx.project.uuid) == []
      assert Enum.filter(list_activities(), &(&1.mode == "failed")) == []
    end

    test "the twin: made todo, the root and what it pulls in are made, the conditions unticked",
         ctx do
      {root, _pre} = library_pair!([c("start", "Keys")])
      {_view, result} = add_from_library(ctx, root, "todo")

      assert {:error, {:live_redirect, _}} = result
      rows = Projects.list_assignments(ctx.project.uuid)
      assert length(rows) == 2
      made = Enum.find(rows, &(&1.task_uuid == root.uuid))
      assert [%{title: "Keys", checked_at: nil}] = Checks.list(made.uuid)
    end
  end

  describe "a new task under the strict order" do
    test "the radios stop at 'can be started'", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/new")

      assert has_element?(view, "#assignment-status-todo")
      refute has_element?(view, "#assignment-status-in_progress")
      refute has_element?(view, "#assignment-status-done")
    end

    test "the twin: without the flag the new task can be started or done", ctx do
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/new")

      assert has_element?(view, "#assignment-status-todo")
      assert has_element?(view, "#assignment-status-in_progress")
      assert has_element?(view, "#assignment-status-done")
    end

    test "a forged status is dropped, and the task is made all the same", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/new")

      view
      |> form("#assignment-form",
        assignment: %{status: "todo", estimated_duration: "1", estimated_duration_unit: "hours"},
        task_mode: "new",
        task: %{title: "Forged"}
      )
      |> render_submit(%{"assignment" => %{"status" => "done", "progress_pct" => "100"}})

      assert [%{status: status, progress_pct: 0}] = Projects.list_assignments(ctx.project.uuid)
      assert status in ["todo", "waiting"]
    end

    test "an edit of an existing task still offers every status", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      a = task!(ctx.project, "Existing")
      {:ok, view, _} = edit(ctx, a)

      assert has_element?(view, "#assignment-status-in_progress")
      assert has_element?(view, "#assignment-status-done")
    end

    test "a waiting step the order holds is not released from its form either", ctx do
      {first, second} = held!(ctx, %{"strict_order" => true})
      {:ok, view, _} = edit(ctx, second)
      release(view)

      assert has_element?(view, "#assignment-status-error", "First")
      assert has_element?(view, "#assignment-save-state", "Not saved")
      assert status(second) == "waiting"
      assert failed_entries(second.uuid) == []

      # Once the step before it is closed, the same save goes through.
      {:ok, _} = Projects.update_assignment_status(first, %{status: "done"})
      {:ok, _} = Projects.update_assignment_status(second, %{status: "waiting"})
      release(view)
      assert status(second) == "todo"
    end

    test "what else was changed is kept, and saved with a status that may be", ctx do
      {_first, second} = held!(ctx, %{"strict_order" => true})
      {:ok, view, _} = edit(ctx, second)
      release(view, %{priority: "high"})
      assert has_element?(view, "#assignment-status-error", "First")
      assert Projects.get_assignment(second.uuid).priority == "normal"

      view |> form("#assignment-form", assignment: %{status: "waiting"}) |> render_change()
      view |> form("#assignment-form") |> render_submit()
      assert %{status: "waiting", priority: "high"} = Projects.get_assignment(second.uuid)
    end

    test "the twin: without the flag it is", ctx do
      {_first, second} = held!(ctx, %{})
      {:ok, view, _} = edit(ctx, second)
      release(view)
      assert status(second) == "todo"
    end

    defp held!(ctx, flags) do
      {:ok, _} = Features.set_flags(ctx.project, flags)
      first = task!(ctx.project, "First")
      second = task!(ctx.project, "Second")
      {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)
      {:ok, second} = Projects.update_assignment_status(second, %{status: "waiting"})
      {first, second}
    end

    defp release(view, more \\ %{}) do
      fields = Map.put(more, :status, "todo")
      view |> form("#assignment-form", assignment: fields) |> render_change()
      view |> form("#assignment-form", assignment: fields) |> render_submit()
    end
  end
end
