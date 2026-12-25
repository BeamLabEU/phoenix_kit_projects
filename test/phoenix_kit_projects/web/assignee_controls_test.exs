defmodule PhoenixKitProjects.Web.AssigneeControlsTest do
  @moduledoc """
  Under `assignee_access` the page draws only what the viewer may do: someone
  who is there for their own tasks is offered no plan, project or people
  controls anywhere. A role holder keeps what their role gives; with the flag
  off nothing changes.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Members, Projects}
  alias PhoenixKitProjects.Test.Repo

  # Each of these acts on the plan, the project or other people's work.
  @controls [
    "[id^=quick-add-]",
    "[data-id=add-task-sheet]",
    "[id^=project-add-menu-]",
    "a[href*='/assignments/new']",
    "a[href$='/edit']",
    "a[href$='/members']",
    "a[href$='/api']",
    "a[href$='/files']",
    "[phx-value-event=archive_project]",
    "[phx-click=open_health_modal]",
    "[phx-click=move_project_open]",
    "[phx-change=change_workflow_status]",
    "[phx-click=open_start_modal]",
    "[phx-click=insert_block_open]",
    "[phx-value-event=remove_dependency]",
    "[phx-value-event=remove_assignment]",
    "[phx-value-event=make_task]",
    "[phx-value-event=make_subproject]",
    "[phx-value-event=toggle_tracking]",
    "[phx-click=toggle_tracking]",
    "[phx-click=edit_duration]",
    "[id^=row-deadline-pop-]",
    "[id^=project-quick-top-]",
    "[id^=project-show-timeline-] .pk-drag-handle",
    "[phx-click=outline_nest]"
  ]

  defp drawn(lv), do: Enum.filter(@controls, &has_element?(lv, &1))

  # A tree with something for every control: a dependency, a deadline, a
  # duration, a tracked task.
  defp tree(opts \\ []) do
    ctx = tree!(:person, opts)
    # Where a row has its next step as a button.
    quick!(ctx.route)

    {:ok, _} = Projects.add_dependency(ctx.others.uuid, ctx.mine.uuid)

    for row <- [ctx.others, ctx.mine] do
      {:ok, _} =
        row.uuid
        |> Projects.get_assignment()
        |> Ecto.Changeset.change(
          deadline: ~U[2027-01-01 10:00:00Z],
          estimated_duration: 2,
          estimated_duration_unit: "hours"
        )
        |> Repo.update()
    end

    ctx
  end

  # No module key and no role: there through the tasks alone.
  defp assignee(conn, ctx),
    do: put_test_scope(conn, fake_scope(user_uuid: ctx.user.uuid, permissions: [], roles: []))

  defp open(conn, project, expand \\ nil) do
    {:ok, lv, _} = live(conn, "/en/admin/projects/#{project.uuid}")
    if expand, do: render_click(lv, "toggle_subproject", %{"uuid" => expand.uuid})
    lv
  end

  defp tab(lv, id) do
    render_click(lv, "switch_tab", %{"tab" => id})
    lv
  end

  describe "an assignee with no role" do
    test "on the root page", %{conn: conn} do
      ctx = tree()
      assert drawn(open(assignee(conn, ctx), ctx.route)) == []
    end

    test "inside an expanded block", %{conn: conn} do
      ctx = tree()
      lv = open(assignee(conn, ctx), ctx.route, ctx.block_link)

      assert has_element?(lv, "#row-start-#{dom(lv, ctx.mine)}")
      assert drawn(lv) == []
    end

    test "on the block's page, keeping what is theirs", %{conn: conn} do
      ctx = tree()
      lv = open(assignee(conn, ctx), ctx.block)

      assert drawn(lv) == []
      assert has_element?(lv, "#row-start-#{dom(lv, ctx.mine)}")
      assert has_element?(lv, "#row-status-pop-#{dom(lv, ctx.mine)}")
      assert has_element?(lv, "#assignment-menu-#{dom(lv, ctx.mine)} [phx-click=open_log_time]")
      refute has_element?(lv, "#assignment-menu-#{dom(lv, ctx.others)} [phx-click=open_log_time]")
    end

    test "on the board: only their own cards move", %{conn: conn} do
      ctx = tree()
      lv = conn |> assignee(ctx) |> open(ctx.block) |> tab("board")

      assert drawn(lv) == []
      assert has_element?(lv, "#board-card-#{dom(lv, ctx.mine)}.sortable-item")
      refute has_element?(lv, "#board-card-#{dom(lv, ctx.others)}.sortable-item")
      refute has_element?(lv, "#board-card-#{dom(lv, ctx.others)} [phx-click=complete]")
      refute has_element?(lv, "#board-card-#{dom(lv, ctx.others)} [phx-click=ask_ready]")

      # Nor the glyph that says a card can be dragged.
      assert has_element?(lv, "#board-card-#{dom(lv, ctx.mine)} .hero-bars-2")
      refute has_element?(lv, "#board-card-#{dom(lv, ctx.others)} .hero-bars-2")
    end

    for {view, id} <- [
          {PhoenixKitProjects.Web.ProjectGanttLive, "gantt"},
          {PhoenixKitProjects.Web.ProjectCalendarLive, "calendar"}
        ] do
      test "on the #{id}", %{conn: conn} do
        ctx = tree()

        {:ok, lv, _} =
          live_isolated(assignee(conn, ctx), unquote(view),
            session: %{"id" => ctx.block.uuid, "current_user_uuid" => ctx.user.uuid}
          )

        render(lv)
        assert drawn(lv) == []
        refute has_element?(lv, "[phx-click=gantt_edit]")
      end
    end

    test "in the task window", %{conn: conn} do
      ctx = tree()

      {:ok, lv, _} =
        live_isolated(assignee(conn, ctx), PhoenixKitProjects.Web.AssignmentViewLive,
          session: %{
            "project_id" => ctx.block.uuid,
            "id" => ctx.others.uuid,
            "current_user_uuid" => ctx.user.uuid
          }
        )

      assert drawn(lv) == []
      refute has_element?(lv, "[phx-click=edit]")
      refute has_element?(lv, "[phx-click=rename_start]")
    end
  end

  describe "who has a role" do
    test "a manager still sees theirs", %{conn: conn} do
      ctx = tree()
      {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "manager")
      lv = open(assignee(conn, ctx), ctx.block)

      for control <- [
            "[data-id=add-task-sheet]",
            "[id^=project-add-menu-]",
            "[phx-value-event=remove_dependency]",
            "[phx-value-event=remove_assignment]",
            "[phx-click=edit_duration]",
            "[id^=row-deadline-pop-]",
            "[id^=project-show-timeline-] .pk-drag-handle"
          ] do
        assert {control, has_element?(lv, control)} == {control, true}
      end
    end

    test "a manager keeps them inside a block they open", %{conn: conn} do
      ctx = tree()
      {:ok, _} = Members.add_member(ctx.route, ctx.user.uuid, role: "manager")
      {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "manager")
      lv = open(assignee(conn, ctx), ctx.route, ctx.block_link)

      assert has_element?(
               lv,
               "#assignment-menu-#{dom(lv, ctx.others)} [phx-value-event=remove_assignment]"
             )
    end

    test "a member keeps the actions their role has, and only those", %{conn: conn} do
      ctx = tree()
      {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "member")

      {:ok, _} =
        Projects.update_project(ctx.block, %{
          "settings" =>
            Map.put(ctx.block.settings, "authz", %{
              "edit_tasks" => "members",
              "delete_tasks" => "managers",
              "archive_project" => "managers"
            })
        })

      lv = open(assignee(conn, ctx), ctx.block)

      assert has_element?(lv, "[id^=project-show-timeline-] .pk-drag-handle")
      assert has_element?(lv, "[phx-value-event=remove_dependency]")
      refute has_element?(lv, "[phx-value-event=remove_assignment]")
      refute has_element?(lv, "[phx-value-event=archive_project]")
      # Reading the roster stays with a role, whoever manages it.
      assert has_element?(lv, "a[href$='/members']")
    end
  end

  test "with the flag off the page is as before", %{conn: conn} do
    ctx = tree(flag: :none)
    {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "viewer")

    conn = put_test_scope(conn, worker_scope(ctx.user))
    lv = open(conn, ctx.block)

    # Drawn for a viewer then as now; the server refuses.
    assert has_element?(lv, "[phx-value-event=archive_project]")
    assert has_element?(lv, "[phx-value-event=remove_dependency]")
    assert has_element?(lv, "[data-id=add-task-sheet]")

    # The card's glyph too, for a viewer who may not move cards at all.
    {:ok, _} =
      Projects.update_project(ctx.block, %{
        "settings" => Map.put(ctx.block.settings, "authz", %{"update_status" => "managers"})
      })

    lv = conn |> open(ctx.block) |> tab("board")
    assert has_element?(lv, "#board-card-#{dom(lv, ctx.others)} .hero-bars-2")
  end
end
