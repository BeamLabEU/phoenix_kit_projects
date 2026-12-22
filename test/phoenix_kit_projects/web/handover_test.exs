defmodule PhoenixKitProjects.Web.HandoverTest do
  @moduledoc """
  Someone who is here for their own tasks only closes one: what that unlocks
  is released from the Done dialog and its people told — nothing else, and
  nobody is added, taken off or picked.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKit.Modules.Languages
  alias PhoenixKitProjects.{AssigneeSet, Members, Projects}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.ProjectShowLive
  alias PhoenixKitWeb.Components.PeoplePicker

  defp root_page(conn, ctx) do
    conn = put_test_scope(conn, worker_scope(ctx.user))
    {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.route.uuid}")
    render_click(lv, "toggle_subproject", %{"uuid" => ctx.block_link.uuid})
    lv
  end

  defp status(row), do: Projects.get_assignment(row.uuid).status
  defp keys(row), do: row.uuid |> Projects.get_assignment() |> AssigneeSet.keys() |> Enum.sort()
  defp form(ctx), do: "#next-up-form-#{ctx.route.uuid}"
  defp done(lv, row), do: render_click(lv, "complete", %{"uuid" => row.uuid})

  defp confirm(lv, row, params \\ %{}),
    do: render_submit(lv, "next_up_confirm", Map.put(params, "uuid", row.uuid))

  defp told(action, user_uuid) do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == ^action and e.target_uuid == ^user_uuid
      )
    )
  end

  defp ready(user_uuid), do: told("projects.assignment_ready", user_uuid)

  # A task waiting on `before`, on somebody else.
  defp next!(project, before, title, assignees) do
    row = task!(project, title, assignees, %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    Projects.get_assignment(row.uuid)
  end

  for kind <- [:person, :team, :department] do
    describe "assigned by #{kind}, a task from the root page" do
      setup do
        ctx = tree!(unquote(kind))
        next = next!(ctx.block, ctx.mine, "Next", [{"person", ctx.other.uuid}])
        other_waiting = task!(ctx.block, "Unrelated", [], %{"status" => "waiting"})
        Map.merge(ctx, %{next: next, unrelated: other_waiting})
      end

      test "Done releases what it unlocks and tells its people", %{conn: conn} = ctx do
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)

        assert has_element?(lv, form(ctx))
        assert render(lv) =~ "Next"
        refute has_element?(lv, form(ctx) <> " [data-next-up-tell] [phx-click*='remove']")

        confirm(lv, ctx.mine, %{"notes" => %{ctx.next.uuid => "The key is at the door"}})

        assert status(ctx.mine) == "done"
        assert status(ctx.next) == "todo"
        assert status(ctx.unrelated) == "waiting"

        assert [notice] = ready(ctx.other.user_uuid)
        assert notice.metadata["note"] == "The key is at the door"
        assert Members.role_of(ctx.block, ctx.user.uuid) == nil
        assert Members.role_of(ctx.block, ctx.other.user_uuid) == nil
      end

      test "may leave the row waiting", %{conn: conn} = ctx do
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)
        render_click(lv, "next_up_toggle_idle", %{"uuid" => ctx.next.uuid})
        confirm(lv, ctx.mine)

        assert status(ctx.mine) == "done"
        assert status(ctx.next) == "waiting"
        assert ready(ctx.other.user_uuid) == []
      end

      test "adds, takes off and picks nobody, and releases no row of the client's",
           %{conn: conn} = ctx do
        third = person!(user!("third"))
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)

        picker = ProjectShowLive.row_picker_id(ctx.next.uuid)

        for forged <- [[{"person", ctx.other.uuid}, {"person", third.uuid}], []] do
          send(lv.pid, {PeoplePicker, picker, {:changed, forged}})
          assert render(lv) =~ "You may not assign people here."
        end

        render_click(lv, "next_up_toggle_idle", %{"uuid" => ctx.unrelated.uuid})

        confirm(lv, ctx.mine, %{
          "notes" => %{ctx.unrelated.uuid => "go"},
          "rows" => [ctx.unrelated.uuid],
          "uuids" => [ctx.unrelated.uuid]
        })

        assert status(ctx.next) == "todo"
        assert status(ctx.unrelated) == "waiting"
        assert keys(ctx.next) == [{"person", ctx.other.uuid}]
        assert [_] = ready(ctx.other.user_uuid)
        assert ready(third.user_uuid) == []
      end

      test "what stopped unlocking the row since the dialog opened holds it",
           %{conn: conn} = ctx do
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)

        {:ok, _} = Projects.add_dependency(ctx.next.uuid, ctx.others.uuid)
        confirm(lv, ctx.mine)

        assert status(ctx.mine) == "done"
        assert status(ctx.next) == "waiting"
      end

      test "the row's own buttons stay shut", %{conn: conn} = ctx do
        lv = root_page(conn, ctx)

        for event <- ~w(ask_ready make_ready start_task complete) do
          render_click(lv, event, %{"uuid" => ctx.next.uuid})
        end

        confirm(lv, ctx.next)
        assert status(ctx.next) == "waiting"
      end
    end

    describe "assigned by #{kind}, the last task of a block" do
      setup do
        ctx = tree!(unquote(kind))

        for row <- [ctx.others, ctx.nobody] do
          {:ok, _} = Projects.update_assignment_status(row, %{status: "done"})
        end

        {following, link} = subproject!(ctx.route, "Following")

        {:ok, _} =
          Projects.update_project(following, %{"assignees" => [{"person", ctx.other.uuid}]})

        link = Projects.get_assignment(link.uuid)
        {:ok, _} = Projects.update_assignment_status(link, %{status: "waiting"})
        {:ok, _} = Projects.add_dependency(link.uuid, ctx.block_link.uuid)
        Map.put(ctx, :following, Projects.get_assignment(link.uuid))
      end

      test "the next block is released from the second dialog", %{conn: conn} = ctx do
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)
        confirm(lv, ctx.mine)

        assert status(ctx.block_link) == "done"
        assert status(ctx.following) == "waiting"
        assert has_element?(lv, form(ctx))

        send(
          lv.pid,
          {PeoplePicker, ProjectShowLive.row_picker_id(ctx.following.uuid), {:changed, []}}
        )

        assert render(lv) =~ "You may not assign people here."

        confirm(lv, ctx.block_link)

        assert status(ctx.following) == "todo"
        assert [_] = ready(ctx.other.user_uuid)
        refute render(lv) =~ "You don&#39;t have permission"
      end

      test "a confirm about the block with no dialog of the page's is refused",
           %{conn: conn} = ctx do
        {:ok, _} = Projects.update_assignment_status(ctx.block_link, %{status: "done"})
        lv = root_page(conn, ctx)

        confirm(lv, ctx.block_link)

        assert status(ctx.following) == "waiting"
      end
    end
  end
end
