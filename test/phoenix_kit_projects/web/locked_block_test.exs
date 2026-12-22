defmodule PhoenixKitProjects.Web.LockedBlockTest do
  @moduledoc """
  Under `strict_order` a block whose predecessors are open does not read
  "Can be started": it shows as waiting, and for what. Display only.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.Projects

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    route = fixture_project(%{"start_mode" => "immediate"})

    {:ok, route} =
      Projects.update_project(route, %{
        "settings" => Map.put(route.settings || %{}, "features", %{"strict_order" => true})
      })

    {one, one_link} = subproject!(route, "One")
    x = task!(one, "x", [], %{"status" => "todo"})
    {two, two_link} = subproject!(route, "Two")
    {inner, inner_link} = subproject!(two, "Inner")
    task!(inner, "z")
    {:ok, _} = Projects.add_dependency(two_link.uuid, one_link.uuid)

    %{
      conn: put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid)),
      route: route,
      x: x,
      one_link: one_link,
      two_link: two_link,
      inner_link: inner_link
    }
  end

  defp page(ctx) do
    {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{ctx.route.uuid}")
    lv
  end

  defp row(lv, link),
    do: lv |> element("#task-#{link.uuid} [data-row-status] [data-pop-trigger]") |> render()

  defp finish!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.complete_assignment(row, nil)
    Projects.recompute_project_completion(row.project_uuid)
  end

  test "a block behind an open one reads waiting, and for what", ctx do
    lv = page(ctx)

    assert row(lv, ctx.one_link) =~ "Can be started"
    assert row(lv, ctx.two_link) =~ "Waiting"
    refute row(lv, ctx.two_link) =~ "Can be started"
    assert has_element?(lv, "#block-waits-#{ctx.two_link.uuid}", "One")

    # Display only.
    assert Projects.get_assignment(ctx.two_link.uuid).status == "todo"
  end

  test "a block inside it too", ctx do
    lv = page(ctx)
    render_click(lv, "toggle_subproject", %{"uuid" => ctx.two_link.uuid})

    nested = lv |> element("[data-nested-block='#{ctx.inner_link.uuid}']") |> render()
    assert nested =~ "Waiting"
    refute nested =~ "Can be started"
  end

  test "on the board it stands in the Waiting column", ctx do
    lv = page(ctx)
    render_click(lv, "switch_tab", %{"tab" => "board"})

    assert has_element?(
             lv,
             "#board-column-waiting-#{ctx.route.uuid} #board-card-#{ctx.two_link.uuid}"
           )
  end

  test "once its predecessor is done it can be started", ctx do
    finish!(ctx.x)
    lv = page(ctx)

    assert row(lv, ctx.two_link) =~ "Can be started"
    refute has_element?(lv, "#block-waits-#{ctx.two_link.uuid}")
  end

  test "without the strict order nothing changes", ctx do
    {:ok, _} =
      Projects.update_project(ctx.route, %{
        "settings" => Map.put(ctx.route.settings, "features", %{"strict_order" => false})
      })

    lv = page(ctx)

    assert row(lv, ctx.two_link) =~ "Can be started"
    refute has_element?(lv, "#block-waits-#{ctx.two_link.uuid}")
  end
end
