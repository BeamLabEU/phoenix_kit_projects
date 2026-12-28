defmodule PhoenixKitProjects.Web.ReopenAsksAgainTest do
  @moduledoc """
  A done task reopened asks its "before it is closed" confirmations again, on
  every path that reopens. "Before it starts" ticks and the system's own stay.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Checks, Features, Projects}
  alias PhoenixKitProjects.Schemas.AssignmentCheck
  alias PhoenixKitProjects.Test.Repo

  setup %{conn: conn} do
    admin = user!("admin")
    project = fixture_project(%{"start_mode" => "immediate"})

    %{
      admin: admin,
      project: project,
      conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid))
    }
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  # Done, with every condition ticked: "Signed" by a person, "Scanned" by the system.
  defp done!(ctx, before \\ fn _ -> :ok end) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        ctx.project.uuid,
        %{"title" => "Fit the doors", "ad_hoc" => true},
        %{"status" => "todo"},
        checks: [c("start", "Keys"), c("finish", "Signed"), c("finish", "Scanned")]
      )

    before.(Projects.get_assignment(a.uuid))
    tick_all!(a, ctx)
    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(a.uuid), ctx.admin.uuid)
    Projects.get_assignment(a.uuid)
  end

  defp tick_all!(a, ctx) do
    for check <- Checks.list(a.uuid) do
      {:ok, _} =
        Checks.tick(check.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.admin.uuid)
    end

    Repo.update_all(
      from(x in AssignmentCheck, where: x.assignment_uuid == ^a.uuid and x.title == "Scanned"),
      set: [checked_by_system: true, checked_by_uuid: nil]
    )
  end

  defp ticked(a),
    do: for(check <- Checks.list(a.uuid), check.checked_at, do: check.title)

  defp asked_again(a), do: assert(ticked(a) == ["Keys", "Scanned"])

  test "a status write (the board and the list's tick)", ctx do
    a = done!(ctx)
    {:ok, _} = Projects.update_assignment_status(a, %{status: "in_progress"})
    asked_again(a)
  end

  test "the API's reopen", ctx do
    a = done!(ctx)
    {:ok, _} = Projects.reopen_assignment(a)
    asked_again(a)
  end

  test "the form", ctx do
    a = done!(ctx)
    {:ok, _} = Projects.update_assignment_form(a, %{"status" => "todo"})
    asked_again(a)
  end

  test "the page's reasoned reopen, with no history line per condition", ctx do
    a = done!(ctx)
    unticked = fn -> Repo.aggregate(activity("projects.check_unticked"), :count) end
    before = unticked.()
    {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}")

    render_submit(lv, "reopen", %{"uuid" => a.uuid, "reason" => "Loose hinge"})

    asked_again(a)
    assert unticked.() == before
  end

  test "a parent reopened by its subtask", ctx do
    {:ok, _} = Features.set_flags(ctx.project, %{"subtasks" => true})
    parent = done!(ctx, &subtask!(&1, "Sand"))

    [sub] =
      Enum.filter(Projects.list_assignments(ctx.project.uuid), &(&1.parent_uuid == parent.uuid))

    assert sub.status == "done"
    {:ok, _} = Projects.update_assignment_status(sub, %{status: "todo"})

    assert Projects.get_assignment(parent.uuid).status == "in_progress"
    asked_again(parent)
  end

  test "a write that leaves it done keeps them", ctx do
    a = done!(ctx)
    {:ok, _} = Projects.update_assignment_status(a, %{status: "done"})
    {:ok, _} = Projects.update_assignment_form(a, %{"description" => "Words"})

    assert ticked(a) == ["Keys", "Signed", "Scanned"]
  end

  test "an open task moved back keeps them", ctx do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        ctx.project.uuid,
        %{"title" => "Sand", "ad_hoc" => true},
        %{"status" => "todo"},
        checks: [c("finish", "Signed")]
      )

    tick_all!(a, ctx)
    {:ok, _} = Projects.update_assignment_status(a, %{status: "waiting"})

    assert ticked(a) == ["Signed"]
  end

  defp activity(action),
    do: from(e in PhoenixKit.Activity.Entry, where: e.action == ^action)
end
