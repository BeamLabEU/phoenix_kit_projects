defmodule PhoenixKitProjects.Web.ChecksOpenByDefaultTest do
  @moduledoc """
  The list of conditions on a row stands open when the row can be worked now
  and has one the viewer may tick; a row that waits keeps it folded. A tick,
  the last one too, does not fold it, and what the viewer folded stays so.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Authz, Checks, Features, Members, Projects}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    admin = user!("admin")
    root = fixture_project(%{"start_mode" => "immediate"})

    %{
      admin: admin,
      root: root,
      anon: conn,
      conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid))
    }
  end

  defp step!(project, title, status \\ "todo", names \\ ["Keys"]),
    do:
      task!(project, title, [], %{"status" => status},
        checks: Enum.map(names, &%{"phase" => "finish", "title" => &1})
      )

  defp page(ctx, conn \\ nil) do
    {:ok, view, _} = live(conn || ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    view
  end

  defp list(view, row), do: "#checks-#{dom(view, row)}"
  defp fold(view, row), do: render_click(view, "toggle_checks", %{"uuid" => row.uuid})

  defp tick(view, row, check),
    do: render_click(view, "tick_check", %{"uuid" => row.uuid, "check_uuid" => check.uuid})

  test "open where the row can be worked, folded where it waits, is done or has none", ctx do
    ready = step!(ctx.root, "ready")
    started = step!(ctx.root, "started", "in_progress")
    waiting = step!(ctx.root, "waiting", "waiting")
    plain = task!(ctx.root, "plain")
    ticked = step!(ctx.root, "ticked")
    [check] = Checks.list(ticked.uuid)

    {:ok, _} =
      Checks.tick(check.uuid, assignment_uuid: ticked.uuid, actor_uuid: ctx.admin.uuid)

    view = page(ctx)

    for row <- [ready, started], do: assert(has_element?(view, list(view, row)))
    for row <- [waiting, plain, ticked], do: refute(has_element?(view, list(view, row)))
  end

  test "folded where the strict order holds the step, open once its turn comes", ctx do
    {:ok, _} = Features.set_flags(ctx.root, %{"strict_order" => true})
    first = task!(ctx.root, "first")
    held = step!(ctx.root, "held")
    {:ok, _} = Projects.add_dependency(held.uuid, first.uuid)
    view = page(ctx)
    refute has_element?(view, list(view, held))

    {:ok, _} = Projects.complete_assignment(first, nil)
    _ = :sys.get_state(view.pid)
    assert has_element?(view, list(view, held))
  end

  test "neither a tick nor the last one folds it", ctx do
    row = step!(ctx.root, "ready", "todo", ["Keys", "Paid"])
    [keys, paid] = Checks.list(row.uuid)
    view = page(ctx)

    tick(view, row, keys)
    assert has_element?(view, list(view, row))
    tick(view, row, paid)
    assert has_element?(view, list(view, row))
    assert has_element?(view, "#check-counter-#{dom(view, row)}", "2/2")
  end

  test "folded by hand it stays folded through a reload of the rows", ctx do
    row = step!(ctx.root, "ready")
    view = page(ctx)
    fold(view, row)
    refute has_element?(view, list(view, row))

    task!(ctx.root, "another")
    _ = :sys.get_state(view.pid)
    refute has_element?(view, list(view, row))

    fold(view, row)
    assert has_element?(view, list(view, row))
  end

  test "opened by hand it stays open on a row that waits", ctx do
    row = step!(ctx.root, "waiting", "waiting")
    view = page(ctx)
    fold(view, row)
    task!(ctx.root, "another")
    _ = :sys.get_state(view.pid)
    assert has_element?(view, list(view, row))
  end

  test "a row put back to waiting folds what had opened by itself", ctx do
    row = step!(ctx.root, "ready")
    view = page(ctx)
    assert has_element?(view, list(view, row))

    {:ok, _} = Projects.update_assignment_status(row, %{status: "waiting"})
    _ = :sys.get_state(view.pid)
    refute has_element?(view, list(view, row))
  end

  test "folded for someone who may not tick here", ctx do
    row = step!(ctx.root, "ready")
    viewer = user!("viewer")
    {:ok, _} = Members.add_member(ctx.root, viewer.uuid, role: "viewer")
    {:ok, _} = Authz.set_overrides(ctx.root, %{"update_status" => "managers"})
    scope = fake_scope(user_uuid: viewer.uuid, permissions: ["projects"], roles: [])
    view = page(ctx, put_test_scope(ctx.anon, scope))

    assert has_element?(view, "#check-counter-#{dom(view, row)}")
    refute has_element?(view, list(view, row))
  end

  test "open on a step of a block unfolded on the page", ctx do
    {block, link} = subproject!(ctx.root, "A")
    row = step!(block, "inside")
    view = page(ctx)
    render_click(view, "toggle_subproject", %{"uuid" => link.uuid})
    assert has_element?(view, list(view, row))
  end

  test "a template's rows keep it folded", ctx do
    template = fixture_template()
    row = step!(template, "step")
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{template.uuid}")
    assert has_element?(view, "#check-counter-#{dom(view, row)}")
    refute has_element?(view, list(view, row))
  end
end
