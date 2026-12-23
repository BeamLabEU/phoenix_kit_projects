defmodule PhoenixKitProjects.Web.SplitFlagsPageTest do
  @moduledoc """
  The project page with one of `assignee_access` and `turn_passing` on: each
  does its own part and none of the other's.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.Projects

  defp status(row), do: Projects.get_assignment(row.uuid).status

  defp next!(project, after_row, title) do
    row = task!(project, title, [], %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(row.uuid, after_row.uuid)
    row
  end

  defp done(lv, row) do
    render_click(lv, "complete", %{"uuid" => row.uuid})

    if has_element?(lv, "[phx-submit='next_up_confirm']"),
      do: render_submit(lv, "next_up_confirm", %{"uuid" => row.uuid})
  end

  describe "access without turn passing" do
    defp worker_page(conn, ctx) do
      conn = put_test_scope(conn, worker_scope(ctx.user))
      {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.block.uuid}")
      lv
    end

    defp close_the_rest(ctx) do
      for row <- [ctx.others, ctx.nobody],
          do: {:ok, _} = Projects.update_assignment_status(row, %{status: "done"})
    end

    test "an assignee's Done releases nothing and claims nothing will start", %{conn: conn} do
      ctx = tree!(:person)
      after_mine = next!(ctx.block, ctx.mine, "After mine")
      lv = worker_page(conn, ctx)
      render_click(lv, "complete", %{"uuid" => ctx.mine.uuid})

      refute render(lv) =~ "Starts when you confirm"

      if has_element?(lv, "[phx-submit='next_up_confirm']"),
        do: render_submit(lv, "next_up_confirm", %{"uuid" => ctx.mine.uuid})

      assert status(ctx.mine) == "done"
      assert status(after_mine) == "waiting"
    end

    test "the Done that finishes their block asks them nothing they cannot confirm",
         %{conn: conn} do
      ctx = tree!(:person)
      after_block = next!(ctx.route, ctx.block_link, "After the block")
      close_the_rest(ctx)
      lv = worker_page(conn, ctx)
      done(lv, ctx.mine)

      assert status(ctx.block_link) == "done"

      refute has_element?(lv, "#next-up-task-#{after_block.uuid}")
      refute has_element?(lv, "[phx-submit='next_up_confirm']")
      assert status(after_block) == "waiting"
    end
  end

  describe "turn passing without access" do
    test "a Done releases what waited and enters the block behind", %{conn: conn} do
      PhoenixKitProjects.Extensions.Registry.refresh()
      user!("first")
      project = passing!(fixture_project(%{"start_mode" => "immediate"}))
      first = task!(project, "First")
      second = next!(project, first, "Second")
      {block, link} = subproject!(project, "Block")
      {:ok, _} = Projects.add_dependency(link.uuid, first.uuid)
      step = task!(block, "Step", [], %{"status" => "waiting"})

      conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
      {:ok, lv, _} = live(conn, "/en/admin/projects/#{project.uuid}")
      done(lv, first)

      assert status(second) == "todo"
      assert status(step) == "todo"
    end
  end
end
