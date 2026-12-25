defmodule PhoenixKitProjects.Web.RefusedMoveTest do
  @moduledoc """
  Someone who moves only their own tasks is offered no moves on another's,
  and is told why a move is refused, in an embed too.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.Projects

  @refusal "Only the people on this task can move it."

  defp menus(lv, row),
    do: {
      has_element?(lv, "#row-status-pop-#{row.uuid}"),
      has_element?(lv, "#assignment-menu-#{row.uuid} [phx-click=set_status]")
    }

  test "another's task offers no moves, one's own does", %{conn: conn} do
    ctx = tree!(:department)
    # Where a row has its next step as a button.
    quick!(ctx.route)
    conn = put_test_scope(conn, worker_scope(ctx.user))
    {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.block.uuid}")

    assert menus(lv, ctx.mine) == {true, true}
    assert menus(lv, ctx.others) == {false, false}
    assert has_element?(lv, "#row-start-#{ctx.mine.uuid}")
    refute has_element?(lv, "#row-start-#{ctx.others.uuid}")
  end

  test "a move refused is said, in an embed too", %{conn: conn} do
    ctx = tree!(:department)

    {:ok, lv, _} =
      conn
      |> put_test_scope(worker_scope(ctx.user))
      |> live_isolated(PhoenixKitProjects.Web.ProjectShowLive,
        session: %{"id" => ctx.block.uuid, "current_user_uuid" => ctx.user.uuid}
      )

    render_click(lv, "set_status", %{
      "uuid" => ctx.others.uuid,
      "status" => "done",
      "from" => "todo"
    })

    assert lv |> element("#project-flash-#{ctx.block.uuid}") |> render() =~ @refusal
    assert Projects.get_assignment(ctx.others.uuid).status == "todo"
  end
end
