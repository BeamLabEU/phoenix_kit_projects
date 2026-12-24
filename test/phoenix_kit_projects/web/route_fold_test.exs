defmodule PhoenixKitProjects.Web.RouteFoldTest do
  @moduledoc """
  A route project opens with the block in work unfolded; after that the page
  folds nothing by itself. A done block is one line: its name, "done", the day.

      root    done_one: d      now_one: n1, n2      later: l      (one after another)
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, L10n, Members, Projects}
  alias PhoenixKitProjects.Web.ProjectShowLive

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    admin = user!("admin")
    {:ok, conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid)), admin: admin}
  end

  defp plan!(ctx, opts \\ []) do
    root = fixture_project(%{"start_mode" => "immediate"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => Keyword.get(opts, :strict, true)})
    {done, done_link} = subproject!(root, "Done one")
    d = step!(done, "d")
    {now, now_link} = subproject!(root, "Now one")
    [n1, n2] = [step!(now, "n1"), step!(now, "n2")]
    {later, later_link} = subproject!(root, "Later one")
    l = step!(later, "l")
    {:ok, _} = Projects.add_dependency(now_link.uuid, done_link.uuid)

    if Keyword.get(opts, :chain, true),
      do: {:ok, _} = Projects.add_dependency(later_link.uuid, now_link.uuid)

    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(d.uuid), ctx.admin.uuid)
    Projects.recompute_project_completion(done.uuid)

    root =
      if Keyword.get(opts, :started, true),
        do: elem(Projects.start_project(root), 1),
        else: root

    Map.merge(ctx, %{
      root: root,
      done_link: done_link,
      now_link: now_link,
      later_link: later_link,
      d: d,
      n1: n1,
      n2: n2,
      l: l,
      now: now,
      later: later
    })
  end

  defp step!(project, title), do: task!(project, title, [], %{"status" => "todo"})

  defp page(ctx) do
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    view
  end

  defp fold(view, link), do: render_click(view, "toggle_subproject", %{"uuid" => link.uuid})

  defp open?(view, row), do: has_element?(view, "#task-#{row.uuid}")

  defp start!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.update_assignment_status(row, %{"status" => "in_progress"})
  end

  # Somebody else changed something on this project.
  defp changed(view, ctx) do
    {:ok, _} = Projects.update_assignment_form(ctx.n2, %{"priority" => "high"})
    render(view)
  end

  test "opens with the block whose turn it is, and only that one", ctx do
    ctx = plan!(ctx)
    view = page(ctx)

    assert open?(view, ctx.n1) and open?(view, ctx.n2)
    refute open?(view, ctx.d)
    refute open?(view, ctx.l)

    assert has_element?(
             view,
             "[phx-click=toggle_subproject][phx-value-uuid='#{ctx.now_link.uuid}'][aria-expanded=true]"
           )
  end

  test "embedded too", ctx do
    ctx = plan!(ctx)
    {:ok, _} = Members.add_member(ctx.root, ctx.admin.uuid, role: "owner")

    {:ok, view, _} =
      live_isolated(ctx.conn, ProjectShowLive,
        session: %{"id" => ctx.root.uuid, "current_user_uuid" => ctx.admin.uuid}
      )

    assert open?(view, ctx.n1)
    refute open?(view, ctx.l)
  end

  test "two blocks in work are both open; one in work hides the next that could start", ctx do
    ctx = plan!(ctx, chain: false)
    start!(ctx.n1)
    Projects.recompute_project_completion(ctx.now.uuid)
    view = page(ctx)
    assert open?(view, ctx.n1)
    refute open?(view, ctx.l)

    start!(ctx.l)
    Projects.recompute_project_completion(ctx.later.uuid)
    view = page(ctx)
    assert open?(view, ctx.n1) and open?(view, ctx.l)
  end

  test "folded or unfolded by hand stays so when somebody else changes something", ctx do
    ctx = plan!(ctx)
    view = page(ctx)

    fold(view, ctx.now_link)
    refute open?(view, ctx.n1)
    changed(view, ctx)
    refute open?(view, ctx.n1)

    fold(view, ctx.done_link)
    fold(view, ctx.later_link)
    changed(view, ctx)
    assert open?(view, ctx.d) and open?(view, ctx.l)
    refute open?(view, ctx.n1)
  end

  test "what changes on the opened block itself reaches the page", ctx do
    ctx = plan!(ctx)
    view = page(ctx)
    {:ok, _} = Projects.update_project(ctx.now, %{"name" => "Now renamed"})
    assert has_element?(view, "#task-#{ctx.now_link.uuid}", "Now renamed")
  end

  test "a link to a step of another block opens that block as well", ctx do
    ctx = plan!(ctx)
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}?task=#{ctx.l.uuid}")
    assert open?(view, ctx.l) and open?(view, ctx.n1)
    changed(view, ctx)
    assert open?(view, ctx.l)
  end

  test "outside a route, and before the start, the page opens folded", ctx do
    for opts <- [[strict: false], [started: false]] do
      ctx = plan!(ctx, opts)
      view = page(ctx)
      for row <- [ctx.d, ctx.n1, ctx.l], do: refute(open?(view, row))
    end
  end

  test "a done block is one line: name, done, the day", ctx do
    ctx = plan!(ctx)
    view = page(ctx)
    row = "#task-#{ctx.done_link.uuid}"
    day = L10n.format_short_date(Projects.get_assignment(ctx.done_link.uuid).completed_at)

    assert has_element?(view, "#{row} [data-row-title] [data-block-done]", "Done")
    assert has_element?(view, "#{row} [data-row-title] [data-block-done]", day)
    refute has_element?(view, "#{row} [data-row-status]")
    refute has_element?(view, "#{row} progress")
    assert has_element?(view, "#task-#{ctx.now_link.uuid} [data-row-status]")
    # Its menu still takes it back.
    assert has_element?(view, "#assignment-menu-#{ctx.done_link.uuid}-content")

    # Elsewhere a done block looks as it did.
    ctx = plan!(ctx, strict: false)
    view = page(ctx)
    assert has_element?(view, "#task-#{ctx.done_link.uuid} [data-row-status]")
    refute has_element?(view, "[data-block-done]")
  end
end
