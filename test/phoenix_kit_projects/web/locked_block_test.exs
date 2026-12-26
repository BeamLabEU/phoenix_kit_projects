defmodule PhoenixKitProjects.Web.LockedBlockTest do
  @moduledoc """
  Under `strict_order` a block whose predecessors are open does not read
  "Can be started": it shows as waiting, and for what. Display only.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Members, Projects}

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
      one: one,
      two: two,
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

  # Such a block is never done by itself: what it needs is a task, or to go.
  test "a block without a task holds the next one, and the caption says it has none", ctx do
    {empty, empty_link} = subproject!(ctx.route, "Empty")
    after_it = task!(ctx.route, "After it", [], %{"status" => "todo"})
    {:ok, _} = Projects.add_dependency(after_it.uuid, empty_link.uuid)
    {_, block_link} = subproject!(ctx.route, "Block after it")
    {:ok, _} = Projects.add_dependency(block_link.uuid, empty_link.uuid)

    lv = page(ctx)

    assert lv |> element("#task-#{after_it.uuid}") |> render() =~
             ~r/waiting for: Empty \d+ \(has no tasks\)/

    block_waits = lv |> element("#block-waits-#{block_link.uuid}") |> render()
    assert block_waits =~ ~r/Empty \d+ \(has no tasks\)/
    refute lv |> element("#block-waits-#{ctx.two_link.uuid}") |> render() =~ "has no tasks"

    # And the answer to a press says so too.
    refused = fn ->
      {:error, {:refused, reasons}} =
        Projects.update_assignment_status(Projects.get_assignment(after_it.uuid), %{
          status: "in_progress"
        })

      Projects.refusal_text(reasons, :unrestricted)
    end

    assert refused.() =~ ~r/Close these first: Empty \d+ \(has no tasks\)/

    task!(empty, "a step")
    refute refused.() =~ "has no tasks"
    refute render(page(ctx)) =~ "has no tasks"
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

  test "a start sent for its row is refused with what it waits for", ctx do
    lv = page(ctx)
    html = render_click(lv, "start_task", %{"uuid" => ctx.two_link.uuid})
    assert html =~ "One"
    assert Projects.get_assignment(ctx.two_link.uuid).status == "todo"

    # Its turn has come: as before.
    finish!(ctx.x)
    render_click(lv, "start_task", %{"uuid" => ctx.two_link.uuid})
    assert Projects.get_assignment(ctx.two_link.uuid).status == "in_progress"
  end

  # The page draws no Done for such a row; the event can still be sent.
  test "a Done sent for a block that follows its tasks is refused", ctx do
    lv = page(ctx)
    status = &Projects.get_assignment(&1.uuid).status
    words = "Sub-project status follows its tasks"

    # Held, one whose turn it is, and one inside another block.
    render_click(lv, "toggle_subproject", %{"uuid" => ctx.two_link.uuid})

    for link <- [ctx.two_link, ctx.one_link, ctx.inner_link] do
      was = status.(link)
      assert render_click(lv, "complete", %{"uuid" => link.uuid}) =~ words
      refute has_element?(lv, "#project-next-up-#{ctx.route.uuid}")
      render_click(lv, "update_progress", %{"uuid" => link.uuid, "progress_pct" => "100"})
      refute has_element?(lv, "#project-next-up-#{ctx.route.uuid}")
      assert status.(link) == was
    end

    # Its own tasks close it as before.
    finish!(ctx.x)
    assert status.(ctx.one_link) == "done"
  end

  test "without the strict order as well; by hand it is closed where it does not follow", ctx do
    {:ok, route} = Features.set_flags(ctx.route, %{"strict_order" => false})
    html = render_click(page(ctx), "complete", %{"uuid" => ctx.one_link.uuid})
    assert html =~ "Sub-project status follows its tasks"
    assert Projects.get_assignment(ctx.one_link.uuid).status == "todo"

    {:ok, _} = Features.set_flags(route, %{"subproject_auto" => false})
    lv = page(ctx)
    html = render_click(lv, "complete", %{"uuid" => ctx.one_link.uuid})
    refute html =~ "Sub-project status follows its tasks"
    assert has_element?(lv, "#project-next-up-#{ctx.route.uuid}")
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

  defp drop(lv, link, column, order),
    do:
      render_hook(lv, "board_move", %{
        "moved_id" => link.uuid,
        "status" => column,
        "fromStatus" => column_of(lv, link),
        "ordered_ids" => Enum.map(order, & &1.uuid)
      })

  # Dragged from the column the card stands in.
  defp column_of(lv, row) do
    Enum.find(~w(waiting todo in_progress done), fn column ->
      has_element?(lv, "[data-board-status=#{column}] #board-card-#{row.uuid}")
    end)
  end

  defp board(ctx) do
    lv = page(ctx)
    render_click(lv, "switch_tab", %{"tab" => "board"})
    lv
  end

  defp stored(link), do: Projects.get_assignment(link.uuid)

  for flag <- [false, true] do
    test "reordering a held block's card writes no status (assignee access: #{flag})", ctx do
      if unquote(flag), do: flag!(ctx.route)
      # A second held block, so the column has an order to change.
      {three, three_link} = subproject!(ctx.route, "Three")
      task!(three, "t")
      {:ok, _} = Projects.add_dependency(three_link.uuid, ctx.one_link.uuid)
      lv = board(ctx)

      html = drop(lv, ctx.two_link, "waiting", [three_link, ctx.two_link])

      assert stored(ctx.two_link).status == "todo"
      assert stored(three_link).position < stored(ctx.two_link).position
      refute html =~ "This task cannot move there."
      refute_push_event(lv, "pkp-board:revert", %{})
    end

    test "a held card dragged to \"Can be started\" goes back and says why (assignee access: #{flag})",
         ctx do
      if unquote(flag), do: flag!(ctx.route)
      lv = board(ctx)

      html = drop(lv, ctx.two_link, "todo", [ctx.two_link])

      assert stored(ctx.two_link).status == "todo"
      assert html =~ "Close these first: One"
      assert_push_event(lv, "pkp-board:revert", %{})
    end
  end

  test "what it waits for is said in the reader's language", ctx do
    {:ok, _} =
      Projects.update_project(ctx.one, %{"translations" => %{"et" => %{"name" => "Üks"}}})

    {:ok, lv, _} =
      live(with_request_locale(ctx.conn, "et"), "/en/admin/projects/#{ctx.route.uuid}")

    assert has_element?(lv, "#block-waits-#{ctx.two_link.uuid}", "Üks")
  end

  test "a name in a project the viewer cannot open is not said", ctx do
    flag!(ctx.route)
    member = user!("member")
    {:ok, _} = Members.add_member(ctx.two, member.uuid, role: "member")

    conn =
      put_test_scope(ctx.conn, fake_scope(user_uuid: member.uuid, permissions: [], roles: []))

    {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.two.uuid}")

    waits = lv |> element("#block-waits-#{ctx.inner_link.uuid}") |> render()
    assert waits =~ "outside this project"
    refute waits =~ "One"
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
