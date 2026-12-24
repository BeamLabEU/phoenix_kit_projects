defmodule PhoenixKitProjects.Web.RouteBoardTest do
  @moduledoc """
  The board of a route project: the steps of the running block are the cards,
  each with its block's name; every other block is one card.

      root    done_one: d    now_one: n1, n2 (after n1)    later: l    (one after another)
              last (after later)
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Members, Projects, QuickDone}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    :ok = QuickDone.reset()
    on_exit(&QuickDone.reset/0)
    worker = worker!(:person)
    admin = user!("admin")

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid)), admin: admin, worker: worker}
  end

  defp plan!(ctx, strict \\ true) do
    root = fixture_project(%{"start_mode" => "immediate"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => strict, "view_board" => true})
    {done, done_link} = subproject!(root, "Done one")
    d = step!(done, "d")
    {now, now_link} = subproject!(root, "Now one")
    [n1, n2] = [step!(now, "n1"), step!(now, "n2")]
    {later, later_link} = subproject!(root, "Later one")
    l = step!(later, "l")
    last = step!(root, "last")

    for {row, on} <- [{now_link, done_link}, {n2, n1}, {later_link, now_link}, {last, later_link}],
        do: {:ok, _} = Projects.add_dependency(row.uuid, on.uuid)

    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(d.uuid), ctx.admin.uuid)
    Projects.recompute_project_completion(done.uuid)
    {:ok, root} = Projects.start_project(root)

    Map.merge(ctx, %{
      root: root,
      done_link: done_link,
      now: now,
      now_link: now_link,
      later_link: later_link,
      d: d,
      n1: n1,
      n2: n2,
      l: l,
      last: last
    })
  end

  defp step!(project, title), do: task!(project, title, [], %{"status" => "todo"})

  defp board(ctx) do
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    render_click(view, "switch_tab", %{"tab" => "board"})
    view
  end

  defp card?(view, ctx, column, row),
    do: has_element?(view, "#board-column-#{column}-#{ctx.root.uuid} #board-card-#{row.uuid}")

  defp drop(view, row, column, order \\ []) do
    render_hook(view, "board_move", %{
      "moved_id" => row.uuid,
      "status" => column,
      "ordered_ids" => Enum.map(order, & &1.uuid)
    })
  end

  defp stored(row), do: Projects.get_assignment(row.uuid)

  test "the running block's steps are the cards, the other blocks one card each", ctx do
    ctx = plan!(ctx)
    view = board(ctx)

    assert card?(view, ctx, "todo", ctx.n1)
    assert card?(view, ctx, "waiting", ctx.n2)
    assert has_element?(view, "#board-card-#{ctx.n1.uuid} [data-card-block]", "Now one")
    refute has_element?(view, "#board-card-#{ctx.now_link.uuid}")

    assert card?(view, ctx, "done", ctx.done_link)
    assert card?(view, ctx, "waiting", ctx.later_link)
    refute has_element?(view, "#board-card-#{ctx.d.uuid}")
    refute has_element?(view, "#board-card-#{ctx.l.uuid}")

    # The project's own step has no block to name.
    assert card?(view, ctx, "waiting", ctx.last)
    refute has_element?(view, "#board-card-#{ctx.last.uuid} [data-card-block]")
  end

  test "folding the block in the list does not take its steps off the board", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    render_click(view, "toggle_subproject", %{"uuid" => ctx.now_link.uuid})
    refute has_element?(view, "#task-#{ctx.n1.uuid}")
    assert card?(view, ctx, "todo", ctx.n1)
    assert card?(view, ctx, "waiting", ctx.n2)
    assert drop(view, ctx.n2, "in_progress") =~ "Close these first: n1"
    assert stored(ctx.n2).status == "todo"
    assert card?(view, ctx, "waiting", ctx.n2)

    {:ok, _} = Projects.update_assignment_form(ctx.n1, %{"priority" => "urgent"})
    assert has_element?(view, "#board-card-#{ctx.n1.uuid}", "Urgent")
    refute has_element?(view, "#task-#{ctx.n1.uuid}")
  end

  test "a block's card does not say it is unassigned, a step's does", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    refute has_element?(view, "#board-card-#{ctx.later_link.uuid}", "Unassigned")
    assert has_element?(view, "#board-card-#{ctx.n1.uuid}", "Unassigned")
  end

  test "a step is moved from its card, to the end of the block and on to the next", ctx do
    ctx = plan!(ctx)
    view = board(ctx)

    drop(view, ctx.n1, "in_progress")
    assert stored(ctx.n1).status == "in_progress"
    assert card?(view, ctx, "in_progress", ctx.n1)

    {:ok, _} = Projects.complete_assignment(stored(ctx.n1), ctx.admin.uuid)
    assert card?(view, ctx, "done", ctx.n1)
    assert card?(view, ctx, "todo", ctx.n2)

    {:ok, _} = Projects.complete_assignment(stored(ctx.n2), ctx.admin.uuid)
    Projects.recompute_project_completion(ctx.now.uuid)
    assert card?(view, ctx, "done", ctx.now_link)
    refute has_element?(view, "#board-card-#{ctx.n2.uuid}")
    assert card?(view, ctx, "todo", ctx.l)
  end

  for column <- ~w(todo in_progress done) do
    test "a held step dragged to #{column} says why and stores nothing", ctx do
      ctx = plan!(ctx)
      view = board(ctx)

      for {row, reason} <- [{ctx.n2, "n1"}, {ctx.last, "Later one"}] do
        before = stored(row)
        html = drop(view, row, unquote(column), [row])
        assert html =~ "Close these first: #{reason}"
        assert_push_event(view, "pkp-board:revert", %{})
        assert stored(row) == before
        assert card?(view, ctx, "waiting", row)
      end
    end
  end

  test "the status menu of a held step's card marks \"Waiting\"", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    item = &"#board-status-#{&1.uuid}-#{&2}[aria-checked=true]"
    assert has_element?(view, item.(ctx.n2, "waiting"))
    refute has_element?(view, item.(ctx.n2, "todo"))
    assert has_element?(view, item.(ctx.n1, "todo"))
  end

  test "reordering a block's step from its card keeps a subtask of the block in its place", ctx do
    ctx = plan!(ctx)
    n3 = step!(ctx.now, "n3")
    {:ok, _} = Projects.add_dependency(n3.uuid, ctx.n1.uuid)

    {:ok, sub} =
      Projects.create_assignment(%{
        "project_uuid" => ctx.now.uuid,
        "task_uuid" => ctx.n2.task_uuid,
        "parent_uuid" => ctx.n2.uuid,
        "status" => "todo"
      })

    view = board(ctx)
    drop(view, n3, "waiting", [n3, ctx.n2])

    assert Enum.map(Projects.list_assignments(ctx.now.uuid), & &1.uuid) ==
             Enum.map([ctx.n1, n3, ctx.n2, sub], & &1.uuid)
  end

  test "a held step moved within its column is only reordered, inside its own block", ctx do
    ctx = plan!(ctx)
    n3 = step!(ctx.now, "n3")
    {:ok, _} = Projects.add_dependency(n3.uuid, ctx.n1.uuid)
    view = board(ctx)
    root_order = Enum.map(Projects.list_assignments(ctx.root.uuid), & &1.uuid)

    html = drop(view, n3, "waiting", [n3, ctx.n2, ctx.later_link, ctx.last])

    refute html =~ "Close these first"
    refute_push_event(view, "pkp-board:revert", %{})
    assert stored(n3).status == "todo"
    assert stored(n3).position < stored(ctx.n2).position
    assert Enum.map(Projects.list_assignments(ctx.root.uuid), & &1.uuid) == root_order
  end

  test "a held Done stays on its card with Undo, and is not said a second time", ctx do
    ctx = plan!(ctx)
    quick!(passing!(ctx.root))
    # The write asks the account, not the page's scope.
    for project <- [ctx.root, ctx.now],
        do: {:ok, _} = Members.add_member(project, ctx.admin.uuid, role: "owner")

    view = board(ctx)
    drop(view, ctx.n1, "done")

    assert has_element?(view, "#board-card-#{ctx.n1.uuid} #board-held-#{ctx.n1.uuid}", "Done")
    assert has_element?(view, "#board-held-#{ctx.n1.uuid}-undo", "Undo")
    refute has_element?(view, "#board-start-#{ctx.n1.uuid}")
    refute has_element?(view, "#held-elsewhere-#{ctx.n1.uuid}")
    assert stored(ctx.n1).status == "todo"
    assert card?(view, ctx, "waiting", ctx.n2)

    # A step of the block folded in the list: there the strip has it.
    render_click(view, "switch_tab", %{"tab" => "list"})
    render_click(view, "toggle_subproject", %{"uuid" => ctx.now_link.uuid})
    assert has_element?(view, "#held-elsewhere-#{ctx.n1.uuid}")

    assert {:ok, {:done, _}} = QuickDone.write_now(ctx.n1.uuid)
    assert card?(view, ctx, "done", ctx.n1)
    assert card?(view, ctx, "todo", ctx.n2)
  end

  test "whose task it is may drag it, and nobody else's", ctx do
    ctx = plan!(ctx)
    flag!(ctx.root)
    {:ok, _} = Projects.update_assignment_form(ctx.n1, %{"assignees" => [ctx.worker.key]})
    other = step!(ctx.now, "other")
    ctx = %{ctx | conn: put_test_scope(ctx.conn, worker_scope(ctx.worker.user))}
    view = board(ctx)

    assert has_element?(view, "#board-card-#{ctx.n1.uuid}.sortable-item")
    refute has_element?(view, "#board-card-#{other.uuid}.sortable-item")

    drop(view, other, "in_progress")
    assert stored(other).status == "todo"
    drop(view, ctx.n1, "in_progress")
    assert stored(ctx.n1).status == "in_progress"
  end

  test "a card of a block that is not running is not a step to move", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    drop(view, ctx.l, "in_progress")
    assert stored(ctx.l).status == "todo"
  end

  test "without the strict order every block is one card, as before", ctx do
    ctx = plan!(ctx, false)
    view = board(ctx)

    for link <- [ctx.done_link, ctx.now_link, ctx.later_link],
        do: assert(has_element?(view, "#board-card-#{link.uuid}"))

    for row <- [ctx.n1, ctx.n2, ctx.l], do: refute(has_element?(view, "#board-card-#{row.uuid}"))
    assert has_element?(view, "#board-card-#{ctx.later_link.uuid}", "Unassigned")
  end
end
