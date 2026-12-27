defmodule PhoenixKitProjects.Web.AssigneeAccessReviewTest do
  @moduledoc """
  `assignee_access`, the finer points: a page already open closes when the
  access goes; what the roll-up of subtasks does; the typed list and the
  Hours page agree with the grant; what stays shut.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Authz, Features, Ledger, Projects, QueryCounter}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitStaff.Schemas.TeamMembership

  defp open(conn, ctx, path) do
    {:ok, lv, _} = conn |> put_test_scope(worker_scope(ctx.user)) |> live(path)
    lv
  end

  defp project_page(conn, ctx, project),
    do: open(conn, ctx, "/en/admin/projects/#{project.uuid}")

  defp window(conn, ctx, row),
    do: open(conn, ctx, "/en/admin/projects/#{ctx.block.uuid}/assignments/#{row.uuid}")

  defp unassign(row) do
    {:ok, _} =
      Projects.update_assignment_form(Projects.get_assignment(row.uuid), %{"assignees" => []})
  end

  defp closed?(lv, text \\ "You no longer have access to this project.") do
    {path, flash} = assert_redirect(lv)
    assert path =~ "/admin/projects"
    assert flash["error"] == text
  end

  describe "a page already open" do
    test "closes when its viewer is taken off the task", %{conn: conn} do
      ctx = tree!(:person)
      lv = project_page(conn, ctx, ctx.block)
      window = window(conn, ctx, ctx.mine)

      unassign(ctx.mine)

      closed?(lv)
      closed?(window, "Task not found.")
    end

    test "closes when the flag is switched off", %{conn: conn} do
      ctx = tree!(:person)
      lv = project_page(conn, ctx, ctx.route)

      flag!(ctx.route, false)

      closed?(lv)
    end

    test "that hears nothing of the change closes at its next event", %{conn: conn} do
      ctx = tree!(:team)
      lv = project_page(conn, ctx, ctx.route)
      window = window(conn, ctx, ctx.mine)

      Repo.delete_all(TeamMembership)
      render_click(lv, "switch_tab", %{"tab" => "board"})
      render_click(window, "toggle_checks", %{"uuid" => ctx.mine.uuid})

      closed?(lv)
      closed?(window, "Task not found.")
    end

    test "stays open while the access holds", %{conn: conn} do
      ctx = tree!(:person)
      lv = project_page(conn, ctx, ctx.block)

      unassign(ctx.others)
      render_click(lv, "switch_tab", %{"tab" => "board"})

      assert render(lv) =~ "Mine"
    end
  end

  describe "the roll-up of subtasks is a rule, not the worker's write" do
    test "closing the last own subtask closes the parent, reopening reopens it",
         %{conn: conn} do
      ctx = tree!(:person, flag: :none)
      flag!(ctx.route)
      parent = task!(ctx.block, "Theirs", [{"person", ctx.other.uuid}])
      child = subtask!(parent, "My part", [ctx.key])
      lv = project_page(conn, ctx, ctx.block)

      render_click(lv, "complete", %{"uuid" => child.uuid})
      render_submit(lv, "next_up_confirm", %{"uuid" => child.uuid})
      assert Projects.get_assignment(parent.uuid).status == "done"

      render_click(lv, "reopen", %{"uuid" => child.uuid})
      refute Projects.get_assignment(parent.uuid).status == "done"

      render_click(lv, "complete", %{"uuid" => parent.uuid})
      refute Projects.get_assignment(parent.uuid).status == "done"
    end
  end

  test "tracking a task in percent is not the assignee's to switch", %{conn: conn} do
    ctx = tree!(:person)
    lv = project_page(conn, ctx, ctx.block)

    render_click(lv, "toggle_tracking", %{"uuid" => ctx.mine.uuid})

    assert Projects.get_assignment(ctx.mine.uuid).track_progress == ctx.mine.track_progress
  end

  test "the percent buttons are drawn only for who may press them", %{conn: conn} do
    ctx = tree!(:person)
    {:ok, block} = Features.set_flags(ctx.block, %{"progress" => true})
    button = "[phx-click=toggle_tracking]"

    refute has_element?(project_page(conn, ctx, block), button)

    admin = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
    {:ok, lv, _} = live(admin, "/en/admin/projects/#{block.uuid}")
    assert has_element?(lv, button)
  end

  test "a page opened before the flag was on watches once it is", %{conn: conn} do
    ctx = tree!(:person, flag: :none)
    {:ok, _} = PhoenixKitProjects.Members.add_member(ctx.block, ctx.user.uuid, role: "member")
    lv = project_page(conn, ctx, ctx.block)

    flag!(ctx.block)
    unassign(ctx.mine)
    render(lv)
    :ok = PhoenixKitProjects.Members.remove_member(ctx.block, ctx.user.uuid) |> elem(0)

    closed?(lv)
  end

  test "a step done earlier does not offer its followers again" do
    ctx = tree!(:person)
    child = subtask!(ctx.others, "Early", [])
    subtask!(ctx.others, "Late", [])
    follower = task!(ctx.block, "After early", [], %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(follower.uuid, child.uuid)
    {:ok, _} = Projects.update_assignment_status(child, %{status: "done"})

    offered = PhoenixKitProjects.Handoffs.would_ready(ctx.block.uuid, ctx.others.uuid)

    refute Enum.any?(offered, &(&1.uuid == follower.uuid))
  end

  test "the Hours tab leaves out a template found under the project", %{conn: conn} do
    ctx = tree!(:person)
    {:ok, block} = Features.set_flags(ctx.block, %{"ledger" => true})
    {under, _} = subproject!(block, "Under")
    row = task!(under, "Template work")
    {:ok, _} = Ledger.log_time(under, 30, assignment_uuid: row.uuid)
    Repo.update!(Ecto.Changeset.change(Projects.get_project(under.uuid), is_template: true))

    {:ok, lv, _} =
      conn
      |> put_test_scope(worker_scope(ctx.user))
      |> live_isolated(PhoenixKitProjects.Web.ProjectHoursLive,
        session: %{"project_uuid" => block.uuid, "current_user_uuid" => ctx.user.uuid}
      )

    refute render(lv) =~ "Template work"
  end

  test "a staff record that is not active gives nothing" do
    ctx = tree!(:person)
    scope = worker_scope(ctx.user)
    assert Authz.can?(scope, ctx.block, :view)

    Repo.update!(Ecto.Changeset.change(ctx.person, status: "inactive"))

    refute Authz.can?(scope, ctx.block, :view)
    refute Authz.assignee_may?(scope, ctx.block, :update_status, ctx.mine)
  end

  test "a Done refused for somebody else's subtask keeps the typed comment", %{conn: conn} do
    ctx = tree!(:person)
    lv = project_page(conn, ctx, ctx.block)
    render_click(lv, "complete", %{"uuid" => ctx.mine.uuid})
    # Added while the dialog stood open.
    subtask!(ctx.mine, "Theirs", [{"person", ctx.other.uuid}])

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.mine.uuid, "done_note" => "All cut"})

    assert Projects.get_assignment(ctx.mine.uuid).status == "todo"
    assert has_element?(lv, "[role=alert]", "permission to do that here")
    assert has_element?(lv, ~s([name=done_note][value="All cut"]))
  end

  test "the typed list offers its box to someone with a task of their own", %{conn: conn} do
    ctx = tree!(:person)
    {:ok, block} = Features.set_flags(ctx.block, %{})

    {:ok, _} =
      Projects.update_project(block, %{
        "settings" => Map.put(block.settings, "outline", %{"style" => "text"})
      })

    lv = project_page(conn, ctx, ctx.block)

    assert has_element?(
             lv,
             "#pkp-outline-#{ctx.block.uuid}[data-can-tick='1'][data-can-edit='0']"
           )

    render_click(lv, "outline_tick", %{"id" => ctx.others.uuid, "done" => true})
    assert Projects.get_assignment(ctx.others.uuid).status == "todo"

    render_click(lv, "outline_tick", %{"id" => ctx.mine.uuid, "done" => true})
    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.mine.uuid})
    assert Projects.get_assignment(ctx.mine.uuid).status == "done"
  end

  describe "the Hours page" do
    defp hours(conn, ctx) do
      {:ok, block} = Features.set_flags(ctx.block, %{"ledger" => true, "project_time" => true})

      {:ok, lv, _} =
        live_isolated(conn, PhoenixKitProjects.Web.ProjectHoursLive,
          session: %{"project_uuid" => block.uuid, "current_user_uuid" => ctx.user.uuid}
        )

      lv
    end

    defp log(lv, ctx, task_uuid) do
      render_click(lv, "open_log", %{})

      render_submit(lv, "save_log", %{
        "project" => ctx.block.uuid,
        "task" => task_uuid,
        "date" => Date.to_iso8601(Date.utc_today()),
        "person" => "me",
        "duration" => %{"amount" => "30", "unit" => "minutes"}
      })
    end

    test "takes no entry from someone here for their own tasks only", %{conn: conn} do
      ctx = tree!(:person)
      lv = hours(conn, ctx)

      for task <- [ctx.others.uuid, "", ctx.mine.uuid], do: log(lv, ctx, task)

      assert Ledger.list_entries(ctx.block.uuid) == []
    end

    defp own_entry(ctx, task_uuid, person_uuid) do
      {:ok, entry} =
        Ledger.log_time(ctx.block, 30, assignment_uuid: task_uuid, actor_uuid: person_uuid)

      entry
    end

    test "lets them amend and delete an entry they logged on the task", %{conn: conn} do
      ctx = tree!(:person)
      entry = own_entry(ctx, ctx.mine.uuid, ctx.user.uuid)
      lv = hours(conn, ctx)

      assert has_element?(lv, "[phx-click='edit_entry'][phx-value-uuid='#{entry.uuid}']")
      render_click(lv, "edit_entry", %{"uuid" => entry.uuid})
      render_submit(lv, "save_edit", %{"duration" => %{"amount" => "12", "unit" => "minutes"}})

      assert [%{amount: amount}] = Ledger.list_entries(ctx.block.uuid)
      assert Decimal.to_integer(amount) == 12

      render_click(lv, "delete_entry", %{"uuid" => entry.uuid})
      assert Ledger.list_entries(ctx.block.uuid) == []
    end

    test "nobody else's entry, and none of a task that is no longer theirs", %{conn: conn} do
      ctx = tree!(:person)
      task!(ctx.block, "Second", [ctx.key])
      theirs = own_entry(ctx, ctx.mine.uuid, ctx.other.user_uuid)
      mine = own_entry(ctx, ctx.mine.uuid, ctx.user.uuid)
      lv = hours(conn, ctx)

      refute has_element?(lv, "[phx-click='edit_entry'][phx-value-uuid='#{theirs.uuid}']")
      render_click(lv, "delete_entry", %{"uuid" => theirs.uuid})

      unassign(ctx.mine)
      render_click(lv, "delete_entry", %{"uuid" => mine.uuid})

      assert length(Ledger.list_entries(ctx.block.uuid)) == 2
    end
  end

  test "a deeper project costs a refused view no more reads per level of roles" do
    ctx = tree!(:person, flag: :top)
    scope = worker_scope(user!("stranger"))

    count = fn project ->
      elem(QueryCounter.count(fn -> Authz.can?(scope, project, :view) end), 1)
    end

    # Three projects deep: the flag's reads are paid once, not per ancestor.
    assert count.(ctx.block) - count.(ctx.route) <= count.(ctx.route) - count.(ctx.top)
  end
end
