defmodule PhoenixKitProjects.Web.BlockPageOverProjectTest do
  @moduledoc """
  A project's page with its running block unfolded, and that block's own page
  opened over it: the same steps twice in one document, no id twice.

      root    now: n1 (a condition), n2 (after n1)    later: l    last
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Checks, Features, Members, Projects, QuickDone}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    :ok = QuickDone.reset()
    on_exit(&QuickDone.reset/0)
    admin = user!("admin")
    root = fixture_project(%{"start_mode" => "immediate"})
    flags = %{"strict_order" => true, "view_board" => true}
    {:ok, root} = Features.set_flags(root, flags)
    root = root |> passing!() |> quick!()
    {now, now_link} = subproject!(root, "Now one")
    dated = %{"status" => "todo", "deadline" => ~U[2030-01-01 10:00:00Z]}

    checks = [checks: [%{"phase" => "start", "title" => "Keys"}]]
    n1 = task!(now, "n1", [], Map.put(dated, "optional", true), checks)
    n2 = task!(now, "n2", [], dated)
    n3 = task!(now, "n3", [], Map.put(dated, "optional", true))
    {later, later_link} = subproject!(root, "Later one")
    task!(later, "l", [], dated)
    last = task!(root, "last", [], dated)

    for {row, on} <- [{n2, n1}, {later_link, now_link}, {last, later_link}],
        do: {:ok, _} = Projects.add_dependency(row.uuid, on.uuid)

    {:ok, root} = Projects.start_project(root)

    for project <- [root, now],
        do: {:ok, _} = Members.add_member(project, admin.uuid, role: "owner")

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid)),
     root: root,
     now: now,
     now_link: now_link,
     admin: admin,
     later_link: later_link,
     n1: n1,
     n2: n2,
     n3: n3,
     last: last}
  end

  defp eventually(fun, tries \\ 100) do
    case fun.() do
      nil when tries > 0 ->
        Process.sleep(20)
        eventually(fun, tries - 1)

      nil ->
        flunk("condition never held")

      value ->
        value
    end
  end

  # My Projects with the project open: every page in it opens over the last.
  defp open_project(ctx) do
    {:ok, view, _} =
      live(ctx.conn, "/en/dashboard/projects?open=#{ctx.root.uuid}", on_error: :warn)

    host = find_live_child(view, "member-project-host-#{ctx.root.uuid}")
    [page] = live_children(host)
    {view, host, page}
  end

  defp open_block(host, page, ctx) do
    page
    |> element("#task-#{ctx.now_link.uuid} button[role=menuitem]", "Open sub-project")
    |> render_click()

    eventually(fn ->
      Enum.find(live_children(host), &has_element?(&1, "#project-page-#{ctx.now.uuid}"))
    end)
  end

  # Every id drawn more than once in the whole document.
  defp doubled(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[id]")
    |> LazyHTML.attribute("id")
    |> Enum.frequencies()
    |> Enum.filter(fn {_, n} -> n > 1 end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  # The rest a row can have: its conditions open, a held Done.
  defp press(page, ctx) do
    # A condition's list stands open by itself.
    assert has_element?(page, "#checks-#{ctx.n1.uuid}")
    render_click(page, "complete", %{"uuid" => ctx.n3.uuid})
    assert has_element?(page, "#row-held-#{ctx.n3.uuid}")
  end

  for tab <- ~w(list board timeline) do
    test "no id twice: the project's #{tab}, the block's list and its board", ctx do
      {view, host, page} = open_project(ctx)
      render_click(page, "switch_tab", %{"tab" => unquote(tab)})
      block = open_block(host, page, ctx)
      press(block, ctx)
      assert doubled(view) == []
      render_click(block, "switch_tab", %{"tab" => "board"})
      assert has_element?(block, "#board-card-#{ctx.n1.uuid}")
      assert has_element?(block, "#board-held-#{ctx.n3.uuid}")
      assert doubled(view) == []
      render_click(block, "switch_tab", %{"tab" => "timeline"})
      assert doubled(view) == []
    end
  end

  test "a Done in the task's window is asked by the page it was opened from, not by both", ctx do
    quick!(ctx.root, false)
    {view, host, page} = open_project(ctx)
    block = open_block(host, page, ctx)

    block
    |> element("#task-#{ctx.n3.uuid} [phx-click='open_embed']", "n3")
    |> render_click()

    window = eventually(fn -> Enum.find(live_children(host), &done_button?(&1, ctx.n3)) end)
    window |> element("#view-status-#{ctx.n3.uuid}-done") |> render_click()

    eventually(fn -> if has_element?(block, "[phx-submit='next_up_confirm']"), do: true end)
    refute has_element?(page, "[phx-submit='next_up_confirm']")
    assert doubled(view) == []
  end

  # The other way round: a step of a block opened from its line on the
  # project's page. Alone, and with the block's own page under it.
  for place <- [:my_projects, :routed] do
    test "a Done in the window of a block's step is asked by the project's page, #{place}", ctx do
      quick!(ctx.root, false)
      {host, page} = opened(unquote(place), ctx)

      page
      |> element("#task-#{dom(page, ctx.n3)} [phx-click='open_embed']", "n3")
      |> render_click()

      window = eventually(fn -> Enum.find(live_children(host), &done_button?(&1, ctx.n3)) end)
      window |> element("#view-status-#{ctx.n3.uuid}-done") |> render_click()
      eventually(fn -> if has_element?(page, "[phx-submit='next_up_confirm']"), do: true end)
    end
  end

  defp opened(:my_projects, ctx) do
    {_view, host, page} = open_project(ctx)
    {host, page}
  end

  defp opened(:routed, ctx) do
    {:ok, page, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    [host] = live_children(page)
    {host, page}
  end

  test "the block ended from its page: what that opens is asked there, and once", ctx do
    root = ctx.root |> passing!(false) |> quick!(false)
    {view, host, page} = open_project(%{ctx | root: root})
    block = open_block(host, page, ctx)
    finish_all_but(ctx.n2, ctx)
    put_back!(ctx.later_link)

    render_click(block, "complete", %{"uuid" => ctx.n2.uuid})

    if has_element?(block, "[phx-submit='next_up_confirm']"),
      do: render_submit(block, "next_up_confirm", %{"uuid" => ctx.n2.uuid})

    assert asking([page, block]) == 1
    assert doubled(view) == []
  end

  defp asking(pages),
    do: Enum.count(pages, &has_element?(&1, "[phx-submit='next_up_confirm']"))

  defp finish_all_but(row, ctx),
    do: for(r <- [ctx.n1, ctx.n2, ctx.n3], r.uuid != row.uuid, do: finish!(r, ctx))

  defp finish!(row, ctx) do
    for c <- Checks.list(row.uuid),
        do: {:ok, _} = Checks.tick(c.uuid, actor_uuid: ctx.admin.uuid, assignment_uuid: row.uuid)

    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(row.uuid), ctx.admin.uuid)
  end

  defp put_back!(row) do
    {:ok, _} =
      Projects.update_assignment_status(Projects.get_assignment(row.uuid), %{status: "waiting"})
  end

  defp done_button?(view, row), do: has_element?(view, "#view-status-#{row.uuid}-done")
end
