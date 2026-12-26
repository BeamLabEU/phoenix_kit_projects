defmodule PhoenixKitProjects.Web.FocusNestedTaskTest do
  @moduledoc """
  A link to a task inside a block, opened on a page above it: the page's row
  that leads there is unfolded and the task's row is ringed.

      top → route → block (mine, others)
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  setup %{conn: conn} do
    ctx = tree!(:person)
    Map.put(ctx, :conn, put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid)))
  end

  defp open(ctx, project, task) do
    {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{project.uuid}?task=#{task.uuid}")
    lv
  end

  defp focused(lv), do: :sys.get_state(lv.pid).socket.assigns[:focus_task]

  test "a task one block down: its row is there, ringed and takes focus", ctx do
    lv = open(ctx, ctx.route, ctx.mine)
    row = "#task-#{dom(lv, ctx.mine)}"

    assert has_element?(lv, "#{row}[tabindex='-1'][phx-mounted]")
    assert has_element?(lv, "#{row} .pkp-focus-ring")
    refute has_element?(lv, "#task-#{dom(lv, ctx.others)} .pkp-focus-ring")
    # The task window is not opened by it.
    assert focused(lv) == nil
  end

  test "deeper down, the line of the block that leads there is ringed", ctx do
    lv = open(ctx, ctx.top, ctx.mine)

    assert has_element?(lv, "[data-nested-block='#{ctx.block_link.uuid}'].pkp-focus-ring")
    assert focused(lv) == nil
  end

  test "a task that is not under this page is ignored", ctx do
    lv = open(ctx, ctx.sibling, ctx.mine)

    refute has_element?(lv, ".pkp-focus-ring")
    assert focused(lv) == nil
  end

  test "the page's own row is as it was", ctx do
    lv = open(ctx, ctx.block, ctx.mine)

    assert has_element?(lv, "#task-#{dom(lv, ctx.mine)} .pkp-focus-ring")
    assert focused(lv) == ctx.mine.uuid
  end
end
