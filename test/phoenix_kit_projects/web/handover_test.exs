defmodule PhoenixKitProjects.Web.HandoverTest do
  @moduledoc """
  Someone who is here for their own tasks only closes one: the ordinary Done
  dialog, nothing to decide about the next person's row, which is released by
  itself and its people told.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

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

  # Someone else made the task: the Done picker starts with them on it.
  defp made_by!(row, person),
    do: Repo.update!(Ecto.Changeset.change(row, created_by_uuid: person.user_uuid))

  # A task waiting on `before`, on somebody else.
  defp next!(project, before, title, assignees) do
    row = task!(project, title, assignees, %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    Projects.get_assignment(row.uuid)
  end

  # A role in the project keeps the role's own rules (D9): no hand-over, and
  # a floor that refuses the next person's task offers them no say in it.
  # The turn still passes, as after any Done no dialog decides about.
  for role <- ["member", "viewer"] do
    test "a #{role} under \"managers update status\" decides nothing about the next task", %{
      conn: conn
    } do
      ctx = tree!(:person)
      passing!(ctx.route)
      next = next!(ctx.block, ctx.mine, "Next", [{"person", ctx.other.uuid}])
      {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: unquote(role))

      {:ok, _} =
        Projects.update_project(ctx.block, %{
          "settings" => Map.put(ctx.block.settings, "authz", %{"update_status" => "managers"})
        })

      lv = root_page(conn, ctx)
      done(lv, ctx.mine)
      refute has_element?(lv, "#" <> ProjectShowLive.row_picker_id(next.uuid))
      confirm(lv, ctx.mine)

      assert status(ctx.mine) == "done"
      assert status(next) == "todo"
      assert [_] = ready(ctx.other.user_uuid)
    end
  end

  test "a role given while the dialog is open changes nothing for the next task", %{conn: conn} do
    ctx = tree!(:person)
    passing!(ctx.route)
    next = next!(ctx.block, ctx.mine, "Next", [{"person", ctx.other.uuid}])
    lv = root_page(conn, ctx)
    done(lv, ctx.mine)

    {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "viewer")

    {:ok, _} =
      Projects.update_project(ctx.block, %{
        "settings" => Map.put(ctx.block.settings, "authz", %{"update_status" => "managers"})
      })

    confirm(lv, ctx.mine)

    assert status(next) == "todo"
    assert [_] = ready(ctx.other.user_uuid)
  end

  # The control for "no picker for the next task" below: someone who may
  # decide about it.
  test "control: a member's dialog offers the next task's picker", %{conn: conn} do
    ctx = tree!(:person)
    passing!(ctx.route)
    next!(ctx.block, ctx.mine, "Next", [{"person", ctx.other.uuid}])
    made_by!(ctx.mine, ctx.other)
    {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "member")

    conn = put_test_scope(conn, worker_scope(ctx.user))
    {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.block.uuid}")
    done(lv, ctx.mine)

    assert has_element?(lv, "#next-up-form-#{ctx.block.uuid} [phx-click='next_up_toggle_idle']")
  end

  for kind <- [:person, :team, :department] do
    describe "assigned by #{kind}, a task from the root page" do
      setup do
        ctx = tree!(unquote(kind))
        passing!(ctx.route)
        next = next!(ctx.block, ctx.mine, "Next", [{"person", ctx.other.uuid}])
        other_waiting = task!(ctx.block, "Unrelated", [], %{"status" => "waiting"})
        Map.merge(ctx, %{next: next, unrelated: other_waiting})
      end

      test "Done releases what it unlocks and tells its people", %{conn: conn} = ctx do
        made_by!(ctx.mine, ctx.other)
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)

        assert has_element?(lv, form(ctx))
        assert render(lv) =~ "Starts when you confirm"
        # Nothing to decide about the next person's task.
        refute has_element?(lv, "#" <> ProjectShowLive.row_picker_id(ctx.next.uuid))
        refute has_element?(lv, form(ctx) <> " [phx-click='next_up_toggle_idle']")

        confirm(lv, ctx.mine, %{"done_note" => "The key is at the door"})

        assert status(ctx.mine) == "done"
        assert status(ctx.next) == "todo"
        assert status(ctx.unrelated) == "waiting"

        assert [notice] = ready(ctx.other.user_uuid)
        assert notice.metadata["note"] == "The key is at the door"
        assert Members.role_of(ctx.block, ctx.user.uuid) == nil
        assert Members.role_of(ctx.block, ctx.other.user_uuid) == nil
      end

      test "may not keep it waiting, pick or add anybody, or reach another row",
           %{conn: conn} = ctx do
        third = person!(user!("third"))
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)

        picker = ProjectShowLive.row_picker_id(ctx.next.uuid)
        # Neither added to nor emptied: emptied, its release would tell nobody.
        for forged <- [[{"person", ctx.other.uuid}, {"person", third.uuid}], []],
            do: send(lv.pid, {PeoplePicker, picker, {:changed, forged}})

        for row <- [ctx.next, ctx.unrelated],
            do: render_click(lv, "next_up_toggle_idle", %{"uuid" => row.uuid})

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

      test "a Done that would close someone else's subtask is refused at Confirm",
           %{conn: conn} = ctx do
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)

        theirs = subtask!(ctx.mine, "Theirs", [{"person", ctx.other.uuid}])
        confirm(lv, ctx.mine)

        assert render(lv) =~ "You don&#39;t have permission to do that here."
        assert status(ctx.mine) != "done"
        assert status(theirs) != "done"
        assert status(ctx.next) == "waiting"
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
        passing!(ctx.route)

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

      test "the next block opens by itself, with no second dialog", %{conn: conn} = ctx do
        lv = root_page(conn, ctx)
        done(lv, ctx.mine)
        confirm(lv, ctx.mine)

        assert status(ctx.block_link) == "done"
        assert status(ctx.following) == "todo"
        assert [_] = ready(ctx.other.user_uuid)
        refute has_element?(lv, form(ctx))
      end
    end
  end

  test "a right lost while the dialog is open: the row goes on as the turn passes", %{conn: conn} do
    ctx = tree!(:person)
    passing!(ctx.route)
    next = next!(ctx.block, ctx.mine, "Next", [{"person", ctx.other.uuid}])
    {:ok, _} = Members.add_member(ctx.block, ctx.user.uuid, role: "member")
    lv = root_page(conn, ctx)
    done(lv, ctx.mine)

    {:ok, _} =
      Projects.update_project(ctx.block, %{
        "settings" => Map.put(ctx.block.settings, "authz", %{"update_status" => "managers"})
      })

    confirm(lv, ctx.mine)

    assert status(ctx.mine) == "done"
    assert status(next) == "todo"
    assert [_] = ready(ctx.other.user_uuid)
  end
end
