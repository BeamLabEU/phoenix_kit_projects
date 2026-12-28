defmodule PhoenixKitProjects.Web.CheckTicksViewTest do
  @moduledoc """
  The ticks in a task's window (`AssignmentViewLive`): shown with who and
  when, pressed by whoever may move the task — on its own page too, with no
  project page under a drawer — and written for this task only.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Authz, Checks, Members, Projects}
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.Components.CheckList

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "view-ticks-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!",
        "first_name" => "Vera",
        "last_name" => "Viewer"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    {:ok, conn: conn, project: project, user: user}
  end

  defp task!(project, title, checks) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => "todo"},
        checks: checks
      )

    a
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp page(ctx, a),
    do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}")

  test "the window lists both phases; a task with none shows no section", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys"), c("finish", "Paid")])
    plain = task!(ctx.project, "Plain", [])

    {:ok, view, _} = page(ctx, a)
    assert has_element?(view, "#task-view-checks-#{a.uuid}")
    assert has_element?(view, "#task-view-check-lists-#{a.uuid}-start")
    assert has_element?(view, "#task-view-check-lists-#{a.uuid}-finish")

    {:ok, view, _} = page(ctx, plain)
    refute has_element?(view, "[id^=task-view-checks-]")
  end

  test "a template's task shows its list; nothing to press", ctx do
    template = fixture_template()

    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        template.uuid,
        %{"title" => "Step", "ad_hoc" => true},
        %{},
        checks: [c("start", "Keys")]
      )

    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{template.uuid}/assignments/#{a.uuid}")

    assert has_element?(view, "#task-view-check-lists-#{a.uuid}-row-#{keys.uuid}")
    assert has_element?(view, "#task-view-check-lists-#{a.uuid}-tick-#{keys.uuid}[disabled]")
  end

  test "a tick is written for this task, with who; the twin takes it back", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = page(ctx, a)

    render_click(view, "tick_check", %{"check_uuid" => keys.uuid})

    assert [%{checked_by_uuid: by}] = Checks.list(a.uuid)
    assert by == ctx.user.uuid

    assert has_element?(
             view,
             "#task-view-check-lists-#{a.uuid}-tick-#{keys.uuid}[aria-checked=true]"
           )

    assert has_element?(view, "#task-view-check-lists-#{a.uuid}-who-#{keys.uuid}", "Vera Viewer")

    render_click(view, "untick_check", %{"check_uuid" => keys.uuid})
    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end

  test "a condition of another task is refused: nothing written", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    b = task!(ctx.project, "Other", [c("start", "Plan")])
    [theirs] = Checks.list(b.uuid)
    {:ok, view, _} = page(ctx, a)

    html = render_click(view, "tick_check", %{"check_uuid" => theirs.uuid})

    assert html =~ "changed since this page was opened"
    assert [%{checked_at: nil}] = Checks.list(b.uuid)
  end

  test "a task moved to another project since the window opened is not ticked by the old rights",
       ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = page(ctx, a)

    # What `TaskConversion` does to a row: it now lies in another project.
    elsewhere = fixture_project()

    {1, _} =
      Repo.update_all(
        from(r in Assignment, where: r.uuid == ^a.uuid),
        set: [project_uuid: elsewhere.uuid]
      )

    render_click(view, "tick_check", %{"check_uuid" => keys.uuid})

    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end

  test "someone who may not move the task sees the ticks and cannot press them", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)

    {:ok, other} =
      Auth.register_user(%{
        "email" => "view-ticks-no-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    {:ok, _} = Members.add_member(ctx.project, other.uuid, role: "viewer")
    {:ok, _} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})
    conn = put_test_scope(ctx.conn, fake_scope(user_uuid: other.uuid, permissions: ["projects"]))

    {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}")

    assert has_element?(view, "#task-view-check-lists-#{a.uuid}-tick-#{keys.uuid}[disabled]")
    render_click(view, "tick_check", %{"check_uuid" => keys.uuid})
    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end

  test "the right is asked again at the tick: lost while the window was open, refused", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)

    {:ok, other} =
      Auth.register_user(%{
        "email" => "view-ticks-late-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    {:ok, _} = Members.add_member(ctx.project, other.uuid, role: "viewer")
    conn = put_test_scope(ctx.conn, fake_scope(user_uuid: other.uuid, permissions: ["projects"]))
    {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}")

    refute has_element?(view, "#task-view-check-lists-#{a.uuid}-tick-#{keys.uuid}[disabled]")

    {:ok, _} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})
    render_click(view, "tick_check", %{"check_uuid" => keys.uuid})
    assert [%{checked_at: nil}] = Checks.list(a.uuid)

    {:ok, _} = Authz.set_overrides(ctx.project, %{"update_status" => "anyone"})
    render_click(view, "tick_check", %{"check_uuid" => keys.uuid})
    assert [%{checked_at: %DateTime{}}] = Checks.list(a.uuid)
  end

  test "a done task: shown, not pressed, a forged untick is refused", ctx do
    a = task!(ctx.project, "Measure", [c("finish", "Paid")])
    [paid] = Checks.list(a.uuid)
    {:ok, _} = Checks.tick(paid.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)

    {:ok, _} =
      Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{"status" => "done"})

    {:ok, view, _} = page(ctx, a)

    assert has_element?(view, "#task-view-check-lists-#{a.uuid}-tick-#{paid.uuid}[disabled]")
    html = render_click(view, "untick_check", %{"check_uuid" => paid.uuid})
    assert html =~ "can no longer be changed"
    assert [%{checked_at: %DateTime{}}] = Checks.list(a.uuid)
  end

  test "a tick written elsewhere reaches the open window", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = page(ctx, a)

    {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)
    _ = :sys.get_state(view.pid)

    assert has_element?(
             view,
             "#task-view-check-lists-#{a.uuid}-tick-#{keys.uuid}[aria-checked=true]"
           )
  end

  test "the lists and the refusals are named in the viewer's language" do
    for {locale, start, finish, closed} <- [
          {"ru", "До начала", "До закрытия", "Задача выполнена"},
          {"et", "Enne algust", "Enne sulgemist", "Ülesanne on tehtud"}
        ] do
      Gettext.with_locale(PhoenixKitProjects.Gettext, locale, fn ->
        assert CheckList.phase_title("start") == start
        assert CheckList.phase_title("finish") == finish
        assert Checks.error_message(:closed) =~ closed
      end)
    end
  end
end
