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
  alias PhoenixKitProjects.Web.HeldDone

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
    do:
      has_element?(view, "#board-column-#{column}-#{ctx.root.uuid} #board-card-#{dom(view, row)}")

  defp drop(view, row, column, order \\ []),
    do: drop_from(view, row, column_of(view, row), column, order)

  defp drop_from(view, row, from, column, order \\ []) do
    render_hook(view, "board_move", %{
      "fromStatus" => from,
      "moved_id" => row.uuid,
      "status" => column,
      "ordered_ids" => Enum.map(order, & &1.uuid)
    })
  end

  # Dragged from the column the card stands in.
  defp column_of(view, row) do
    Enum.find(~w(waiting todo in_progress done), fn column ->
      has_element?(view, "[data-board-status=#{column}] #board-card-#{dom(view, row)}")
    end)
  end

  defp stored(row), do: Projects.get_assignment(row.uuid)

  test "the running block's steps are the cards, the other blocks one card each", ctx do
    ctx = plan!(ctx)
    view = board(ctx)

    assert card?(view, ctx, "todo", ctx.n1)
    assert card?(view, ctx, "waiting", ctx.n2)
    assert has_element?(view, "#board-card-#{dom(view, ctx.n1)} [data-card-block]", "Now one")
    refute has_element?(view, "#board-card-#{dom(view, ctx.now_link)}")

    assert card?(view, ctx, "done", ctx.done_link)
    assert card?(view, ctx, "waiting", ctx.later_link)
    refute has_element?(view, "#board-card-#{dom(view, ctx.d)}")
    refute has_element?(view, "#board-card-#{dom(view, ctx.l)}")

    # The project's own step has no block to name.
    assert card?(view, ctx, "waiting", ctx.last)
    refute has_element?(view, "#board-card-#{dom(view, ctx.last)} [data-card-block]")
  end

  test "folding the block in the list does not take its steps off the board", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    render_click(view, "toggle_subproject", %{"uuid" => ctx.now_link.uuid})
    refute has_element?(view, "#task-#{dom(view, ctx.n1)}")
    assert card?(view, ctx, "todo", ctx.n1)
    assert card?(view, ctx, "waiting", ctx.n2)
    assert drop(view, ctx.n2, "in_progress") =~ "Close these first: n1"
    assert stored(ctx.n2).status == "todo"
    assert card?(view, ctx, "waiting", ctx.n2)

    {:ok, _} = Projects.update_assignment_form(ctx.n1, %{"priority" => "urgent"})
    assert has_element?(view, "#board-card-#{dom(view, ctx.n1)}", "Urgent")
    refute has_element?(view, "#task-#{dom(view, ctx.n1)}")
  end

  test "a block's card does not say it is unassigned, a step's does", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    refute has_element?(view, "#board-card-#{dom(view, ctx.later_link)}", "Unassigned")
    assert has_element?(view, "#board-card-#{dom(view, ctx.n1)}", "Unassigned")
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
    refute has_element?(view, "#board-card-#{dom(view, ctx.n2)}")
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
    item = &"#board-status-#{dom(view, &1)}-#{&2}[aria-checked=true]"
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

  # The steps of a project in the plan's order, by title.
  defp order(project), do: for(a <- Projects.list_assignments(project.uuid), do: a.task.title)

  test "a drop into another column changes the status, never the order of the steps", ctx do
    ctx = plan!(ctx)
    [n3, n4] = for title <- ~w(n3 n4), do: step!(ctx.now, title)
    view = board(ctx)

    # Into an empty column, and above and below another card of the block.
    drop(view, ctx.n1, "in_progress", [ctx.n1])
    assert stored(ctx.n1).status == "in_progress"
    assert order(ctx.now) == ~w(n1 n2 n3 n4)

    drop(view, n4, "in_progress", [n4, ctx.n1])
    drop(view, n3, "in_progress", [n4, ctx.n1, n3])
    assert stored(n4).status == "in_progress" and stored(n3).status == "in_progress"
    assert order(ctx.now) == ~w(n1 n2 n3 n4)

    # Within the column it is the order that is meant.
    drop(view, n4, "in_progress", [n4, ctx.n1, n3])
    assert order(ctx.now) == ~w(n4 n1 n2 n3)
  end

  test "on the block's own page too, where no step waits for another", ctx do
    root = fixture_project(%{"start_mode" => "immediate"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => true})
    {block, _} = subproject!(root, "Block")
    [a, _b] = for title <- ~w(a b), do: step!(block, title)
    {:ok, _} = Projects.start_project(root)
    {:ok, block} = Features.set_flags(block, %{"view_board" => true})
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{block.uuid}")

    render_hook(view, "board_move", %{
      "fromStatus" => "todo",
      "moved_id" => a.uuid,
      "status" => "in_progress",
      "ordered_ids" => [a.uuid]
    })

    assert stored(a).status == "in_progress"
    assert order(block) == ~w(a b)
  end

  test "a refused drop stores no order either", ctx do
    ctx = plan!(ctx)
    n3 = step!(ctx.now, "n3")
    view = board(ctx)
    drop(view, n3, "in_progress")

    assert drop(view, ctx.n2, "in_progress", [n3, ctx.n2]) =~ "Close these first: n1"
    drop_from(view, ctx.n1, "done", "in_progress", [n3, ctx.n1])
    assert stored(ctx.n1).status == "todo"
    assert order(ctx.now) == ~w(n1 n2 n3)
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

    assert has_element?(
             view,
             "#board-card-#{dom(view, ctx.n1)} #board-held-#{dom(view, ctx.n1)}",
             "Done"
           )

    assert has_element?(view, "#board-held-#{dom(view, ctx.n1)}-undo", "Undo")
    refute has_element?(view, "#board-start-#{dom(view, ctx.n1)}")
    refute has_element?(view, "#held-elsewhere-#{dom(view, ctx.n1)}")
    assert stored(ctx.n1).status == "todo"
    assert card?(view, ctx, "waiting", ctx.n2)

    # A step of the block folded in the list: there the strip has it.
    render_click(view, "switch_tab", %{"tab" => "list"})
    render_click(view, "toggle_subproject", %{"uuid" => ctx.now_link.uuid})
    assert has_element?(view, "#held-elsewhere-#{dom(view, ctx.n1)}")

    assert {:ok, {:done, _}} = QuickDone.write_now(ctx.n1.uuid)
    assert card?(view, ctx, "done", ctx.n1)
    assert card?(view, ctx, "todo", ctx.n2)
  end

  test "a card with a held Done is not to be dragged", ctx do
    ctx = plan!(ctx)
    quick!(passing!(ctx.root))

    for project <- [ctx.root, ctx.now],
        do: {:ok, _} = Members.add_member(project, ctx.admin.uuid, role: "owner")

    view = board(ctx)
    drop(view, ctx.n1, "in_progress")
    assert has_element?(view, "#board-card-#{dom(view, ctx.n1)}.sortable-item .hero-bars-2")
    drop(view, ctx.n1, "done")
    refute has_element?(view, "#board-card-#{dom(view, ctx.n1)}.sortable-item")
    refute has_element?(view, "#board-card-#{dom(view, ctx.n1)} .hero-bars-2")

    for column <- ~w(todo waiting done) do
      drop(view, ctx.n1, column)
      assert_push_event(view, "pkp-board:revert", %{column: "in_progress"})
      assert stored(ctx.n1).status == "in_progress"
      assert has_element?(view, "#board-held-#{dom(view, ctx.n1)}")
    end

    assert {:ok, {:done, _}} = QuickDone.write_now(ctx.n1.uuid)
  end

  test "a drag begun before the step was done does not undo it", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    {:ok, _} = Projects.complete_assignment(stored(ctx.n1), ctx.admin.uuid)
    assert card?(view, ctx, "done", ctx.n1)
    before = stored(ctx.n1)

    html = drop_from(view, ctx.n1, "todo", "in_progress")

    assert stored(ctx.n1) == before
    assert html =~ HeldDone.changed_text()
    # Back to where it stands now, not to where it was picked up.
    assert_push_event(view, "pkp-board:revert", %{column: "done"})
    assert card?(view, ctx, "done", ctx.n1)

    # Out of the column it does stand in: reopened, as before.
    drop_from(view, ctx.n1, "done", "todo")
    assert stored(ctx.n1).status == "todo"
  end

  test "a drop that does not say where from, or says nonsense, stores nothing", ctx do
    ctx = plan!(ctx)
    view = board(ctx)
    before = stored(ctx.n1)

    for from <- [nil, "", "archived", "done", ["todo"], %{"a" => "todo"}] do
      drop_from(view, ctx.n1, from, "in_progress", [ctx.n1])
      assert_push_event(view, "pkp-board:revert", %{column: "todo"})
    end

    render_hook(view, "board_move", %{"moved_id" => ctx.n1.uuid, "status" => "in_progress"})
    assert stored(ctx.n1) == before
  end

  test "a step held by the order while it is dragged goes to Waiting", ctx do
    ctx = plan!(ctx)
    other = step!(ctx.now, "other")
    view = board(ctx)
    assert card?(view, ctx, "todo", other)
    {:ok, _} = Projects.add_dependency(other.uuid, ctx.n1.uuid)

    html = drop_from(view, other, "todo", "in_progress")
    assert stored(other).status == "todo"
    assert html =~ HeldDone.changed_text()
    assert_push_event(view, "pkp-board:revert", %{column: "waiting"})
  end

  test "the count of its subtasks is on a step's card", ctx do
    ctx = plan!(ctx)
    sub = subtask!(ctx.n1, "part")
    subtask!(ctx.n1, "another part")
    {:ok, _} = Projects.complete_assignment(sub, ctx.admin.uuid)
    view = board(ctx)
    assert has_element?(view, "#board-card-#{dom(view, ctx.n1)} [title='Subtasks done']", "1/2")
    refute has_element?(view, "#board-card-#{dom(view, sub)}")
  end

  test "an owner of the project with no right on the block moves their step, not its order",
       ctx do
    ctx = plan!(ctx)
    flag!(ctx.root)
    {:ok, _} = Members.add_member(ctx.root, ctx.worker.user.uuid, role: "owner")
    mine = step!(ctx.now, "mine")
    {:ok, _} = Projects.update_assignment_form(mine, %{"assignees" => [ctx.worker.key]})
    ctx = %{ctx | conn: put_test_scope(ctx.conn, worker_scope(ctx.worker.user))}
    view = board(ctx)
    order = fn project -> Enum.map(Projects.list_assignments(project.uuid), & &1.uuid) end
    before = order.(ctx.now)

    drop(view, mine, "todo", [mine, ctx.n1])
    assert order.(ctx.now) == before

    drop(view, mine, "in_progress", [mine, ctx.n1])
    assert stored(mine).status == "in_progress"
    assert order.(ctx.now) == before

    # The project's own rows are theirs to order.
    drop(view, ctx.last, "waiting", [ctx.last, ctx.later_link])

    assert Enum.find_index(order.(ctx.root), &(&1 == ctx.last.uuid)) <
             Enum.find_index(order.(ctx.root), &(&1 == ctx.later_link.uuid))
  end

  test "whose task it is may drag it, and nobody else's", ctx do
    ctx = plan!(ctx)
    flag!(ctx.root)
    {:ok, _} = Projects.update_assignment_form(ctx.n1, %{"assignees" => [ctx.worker.key]})
    other = step!(ctx.now, "other")
    ctx = %{ctx | conn: put_test_scope(ctx.conn, worker_scope(ctx.worker.user))}
    view = board(ctx)

    assert has_element?(view, "#board-card-#{dom(view, ctx.n1)}.sortable-item")
    refute has_element?(view, "#board-card-#{dom(view, other)}.sortable-item")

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
        do: assert(has_element?(view, "#board-card-#{dom(view, link)}"))

    for row <- [ctx.n1, ctx.n2, ctx.l],
        do: refute(has_element?(view, "#board-card-#{dom(view, row)}"))

    assert has_element?(view, "#board-card-#{dom(view, ctx.later_link)}", "Unassigned")
  end

  describe "\"Can be started\" on a step of the running block" do
    setup ctx do
      ctx = plan!(ctx)
      waiting!(ctx.n1)
      {:ok, ctx}
    end

    test "from its card, a drag to either column or the status menu: asked, and stored", ctx do
      ask = fn
        view, :card ->
          view
          |> element("#board-card-#{dom(view, ctx.n1)} [phx-click=ask_ready]")
          |> render_click()

        view, :list ->
          render_click(view, "switch_tab", %{"tab" => "list"})
          view |> element("#status-menu-#{dom(view, ctx.n1)}-todo") |> render_click()

        view, column ->
          drop(view, ctx.n1, column)
      end

      for way <- [:card, :list, "todo", "in_progress"] do
        waiting!(ctx.n1)
        view = board(ctx)
        ask.(view, way)
        assert has_element?(view, "#next-up-task-#{ctx.n1.uuid}")
        assert status(ctx.n1) == "waiting"

        view |> element("[phx-submit='next_up_confirm']") |> render_submit()
        assert {way, status(ctx.n1)} == {way, "todo"}
        assert render(view) =~ "1 task can be started now."
        refute has_element?(view, "[phx-submit='next_up_confirm']")
      end
    end

    test "a confirm that wrote nothing says so", ctx do
      own = task!(ctx.root, "own", [], %{"status" => "waiting"})

      for row <- [ctx.n1, own] do
        view = board(ctx)
        render_click(view, "ask_ready", %{"uuid" => row.uuid})
        # Released by somebody else while the dialog stood.
        {:ok, _} =
          Projects.update_assignment_status(Projects.get_assignment(row.uuid), %{status: "todo"})

        view |> element("[phx-submit='next_up_confirm']") |> render_submit()
        assert {row.uuid, render(view) =~ HeldDone.changed_text()} == {row.uuid, true}
      end
    end
  end

  describe "a step stored as waiting that the order holds" do
    setup ctx do
      ctx = plan!(ctx)
      waiting!(ctx.n2)
      {:ok, ctx}
    end

    test "its card says what it waits for, and has no \"can be started\"", ctx do
      view = board(ctx)
      card = "#board-card-#{dom(view, ctx.n2)}"
      assert card?(view, ctx, "waiting", ctx.n2)
      refute has_element?(view, "#{card} [phx-click=ask_ready]")
      assert has_element?(view, "#board-start-hint-#{dom(view, ctx.n2)}", "waiting for: n1")

      # Freed, it is offered again.
      {:ok, _} = Projects.complete_assignment(Projects.get_assignment(ctx.n1.uuid), nil)
      waiting!(ctx.n2)
      view = board(ctx)
      assert has_element?(view, "#{card} [phx-click=ask_ready]")
      refute has_element?(view, "#board-start-hint-#{dom(view, ctx.n2)}")
    end

    test "the status menus have it off, with the same reason", ctx do
      view = board(ctx)

      for prefix <- ["board-status", "status-menu"] do
        if prefix == "status-menu", do: render_click(view, "switch_tab", %{"tab" => "list"})
        id = &"##{prefix}-#{&1}#{dom(view, ctx.n2)}-#{&2}"
        assert has_element?(view, id.("", "todo") <> "[aria-disabled=true]")

        for to <- ~w(todo in_progress done),
            do: assert(has_element?(view, id.("hint-", to), "waiting for: n1"))
      end
    end

    test "dragged on, it goes back and the reason is said", ctx do
      for to <- ~w(todo in_progress) do
        view = board(ctx)
        drop(view, ctx.n2, to)
        assert render(view) =~ "n1"
        refute has_element?(view, "[phx-submit='next_up_confirm']")
        assert_push_event(view, "pkp-board:revert", %{column: "waiting"})
        assert status(ctx.n2) == "waiting"
      end
    end

    test "asked for all the same, it is refused; and so is a confirm of what is held by now",
         ctx do
      view = board(ctx)

      for event <- ~w(ask_ready make_ready) do
        html = render_click(view, event, %{"uuid" => ctx.n2.uuid})
        assert html =~ refused(ctx.n2)
        refute has_element?(view, "[phx-submit='next_up_confirm']")
        assert status(ctx.n2) == "waiting"
      end

      waiting!(ctx.n1)
      view = board(ctx)
      render_click(view, "ask_ready", %{"uuid" => ctx.n1.uuid})
      # Made to wait for another step while the dialog stood.
      other = step!(ctx.now, "other")
      {:ok, _} = Projects.add_dependency(ctx.n1.uuid, other.uuid)
      html = view |> element("[phx-submit='next_up_confirm']") |> render_submit()
      assert html =~ refused(ctx.n1)
      assert status(ctx.n1) == "waiting"
    end
  end

  test "without the strict order a waiting step that depends on another is released early", ctx do
    ctx = plan!(ctx, false)
    row = task!(ctx.root, "early", [], %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(row.uuid, ctx.last.uuid)
    view = board(ctx)
    refute has_element?(view, "#board-status-#{row.uuid}-todo[aria-disabled]")
    view |> element("#board-card-#{row.uuid} [phx-click=ask_ready]") |> render_click()
    view |> element("[phx-submit='next_up_confirm']") |> render_submit()
    assert status(row) == "todo"
  end

  # What a start of it would be refused with.
  defp refused(row) do
    row = Projects.get_assignment(row.uuid)
    reasons = PhoenixKitProjects.Gate.transition_refusals(row.project_uuid, row, "in_progress")

    reasons
    |> Projects.refusal_text(fake_scope())
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
  end

  defp waiting!(row) do
    {:ok, _} =
      Projects.update_assignment_status(Projects.get_assignment(row.uuid), %{status: "waiting"})
  end

  defp status(row), do: Projects.get_assignment(row.uuid).status
end
