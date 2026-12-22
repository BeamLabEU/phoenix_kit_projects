defmodule PhoenixKitProjects.Web.AssigneeAccessLiveTest do
  @moduledoc """
  `assignee_access` through the surfaces: someone who is only on a task (by
  themselves, a team or a department) opens the flagged project, moves and
  ticks their own task — from the root page with the block expanded, from
  the task's window and in an embed — and is refused everything else there
  and over the API.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKitProjects.{ApiKeys, Checks, Health, Ledger, Members, Projects}
  alias PhoenixKitProjects.Web.ProjectShowLive

  import PhoenixKitProjects.AssigneeFixtures

  @base "/api/projects/v1"

  defp page(conn, ctx, project) do
    {:ok, lv, html} =
      conn |> put_test_scope(worker_scope(ctx.user)) |> live("/en/admin/projects/#{project.uuid}")

    {lv, html}
  end

  defp root_page(conn, ctx) do
    {lv, _} = page(conn, ctx, ctx.route)
    render_click(lv, "toggle_subproject", %{"uuid" => ctx.block_link.uuid})
    lv
  end

  # The two refusals above that write nothing a list shows: the same params,
  # sent by someone with the rights, do write.
  test "control: the health and typed-line events are the real ones", %{conn: conn} do
    ctx = tree!(:person)
    admin = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
    {:ok, lv, _} = live(admin, "/en/admin/projects/#{ctx.route.uuid}")

    render_click(lv, "save_health", %{"status" => "concerned", "note" => "Late"})
    render_click(lv, "outline_add", %{"after" => ctx.root_task.uuid, "text" => "Added"})

    assert Health.get(Projects.get_project(ctx.route.uuid))["status"] == "concerned"
    assert length(Projects.list_assignments(ctx.route.uuid)) == 3
  end

  defp status(row), do: Projects.get_assignment(row.uuid).status

  # A condition of the row's close, made with the row's own list writer.
  defp check!(row) do
    {:ok, _} = Checks.replace(row, [%{"title" => "Guards are on", "phase" => "finish"}])
    [check] = Checks.list(row.uuid)
    check
  end

  defp ticked?(row), do: row.uuid |> Checks.list() |> Enum.all?(&(&1.checked_at != nil))

  defp finish(lv, row) do
    render_click(lv, "complete", %{"uuid" => row.uuid})
    render_submit(lv, "next_up_confirm", %{"uuid" => row.uuid})
  end

  for kind <- [:person, :team, :department] do
    describe "assigned by #{kind}" do
      setup do: tree!(unquote(kind))

      test "opens the root and the nested block; not the parent or a sibling",
           %{conn: conn} = ctx do
        {_lv, html} = page(conn, ctx, ctx.route)
        assert html =~ "Root task"

        {_lv, html} = page(conn, ctx, ctx.block)
        assert html =~ ctx.mine.task.title

        for hidden <- [ctx.top, ctx.sibling] do
          assert {:error, {:live_redirect, _}} =
                   conn
                   |> put_test_scope(worker_scope(ctx.user))
                   |> live("/en/admin/projects/#{hidden.uuid}")
        end
      end

      test "ticks and moves their own task from the root page", %{conn: conn} = ctx do
        check = check!(ctx.mine)
        lv = root_page(conn, ctx)

        render_click(lv, "start_task", %{"uuid" => ctx.mine.uuid})
        assert status(ctx.mine) == "in_progress"

        assert has_element?(lv, "#check-counter-#{ctx.mine.uuid}")
        render_click(lv, "toggle_checks", %{"uuid" => ctx.mine.uuid})

        lv
        |> element("#checks-#{ctx.mine.uuid} [phx-click=tick_check]")
        |> render_click()

        assert ticked?(ctx.mine)
        assert check.uuid

        render_click(lv, "complete", %{"uuid" => ctx.sub_inherits.uuid})
        render_submit(lv, "next_up_confirm", %{"uuid" => ctx.sub_inherits.uuid})
        finish(lv, ctx.mine)

        assert status(ctx.mine) == "done"
        assert status(ctx.sub_inherits) == "done"
      end

      test "is refused another's task, and every change to the plan", %{conn: conn} = ctx do
        check = check!(ctx.others)
        lv = root_page(conn, ctx)

        for row <- [ctx.others, ctx.nobody, ctx.root_task],
            event <- ~w(start_task complete ask_reopen make_ready set_status) do
          render_click(lv, event, %{"uuid" => row.uuid, "status" => "done"})
          assert status(row) == "todo", "#{event} moved #{row.uuid}"
        end

        render_click(lv, "tick_check", %{"uuid" => ctx.others.uuid, "check_uuid" => check.uuid})
        refute ticked?(ctx.others)

        for {event, params} <- [
              {"remove_assignment", %{"uuid" => ctx.mine.uuid}},
              {"reorder_assignments", %{"ordered_ids" => [ctx.root_task.uuid]}},
              {"save_deadline", %{"uuid" => ctx.mine.uuid, "date" => "2030-01-01"}},
              {"save_health", %{"status" => "concerned", "note" => "Sneaked in"}},
              {"confirm_start_project", %{"start_at" => "2030-01-01T10:00"}},
              {"archive_project", %{}},
              {"make_subproject", %{"uuid" => ctx.mine.uuid}},
              {"insert_block_open", %{}},
              {"outline_add", %{"after" => ctx.root_task.uuid, "text" => "Sneaked in"}}
            ] do
          render_click(lv, event, params)
        end

        assert Projects.get_assignment(ctx.mine.uuid).deadline == nil
        assert Health.get(Projects.get_project(ctx.route.uuid)) == nil
        assert Projects.get_project(ctx.route.uuid).archived_at == nil
        assert Projects.get_project(ctx.route.uuid).started_at == nil

        assert Enum.map(Projects.list_assignments(ctx.block.uuid), & &1.uuid) |> Enum.sort() ==
                 Enum.sort(
                   Enum.map([ctx.mine, ctx.others, ctx.nobody, ctx.sub_inherits], & &1.uuid)
                 )

        assert length(Projects.list_assignments(ctx.route.uuid)) == 2
        assert Members.role_of(ctx.route, ctx.user.uuid) == nil
      end

      test "logs time on their own task only", %{conn: conn} = ctx do
        lv = root_page(conn, ctx)

        for row <- [ctx.others, ctx.mine] do
          render_click(lv, "open_log_time", %{"uuid" => row.uuid})

          render_submit(lv, "save_work_entry", %{
            "duration" => %{"amount" => "30", "unit" => "minutes"},
            "note" => "work"
          })
        end

        assert Enum.map(Ledger.list_entries(ctx.block.uuid), & &1.assignment_uuid) ==
                 [ctx.mine.uuid]
      end

      test "may comment in their own task's window only", ctx do
        conn = put_test_scope(ctx.conn, worker_scope(ctx.user))

        for {row, may?} <- [{ctx.mine, true}, {ctx.others, false}] do
          {:ok, window, _} =
            live(conn, "/en/admin/projects/#{ctx.block.uuid}/assignments/#{row.uuid}")

          assert :sys.get_state(window.pid).socket.assigns.may_comment? == may?
        end
      end

      test "cannot close a task over somebody else's subtask", %{conn: conn} = ctx do
        theirs = subtask!(ctx.mine, "Theirs", [{"person", ctx.other.uuid}])
        {lv, _} = page(conn, ctx, ctx.block)

        render_click(lv, "complete", %{"uuid" => ctx.mine.uuid, "force" => "1"})
        render_submit(lv, "next_up_confirm", %{"uuid" => ctx.mine.uuid})

        assert status(ctx.mine) == "todo"
        assert status(theirs) == "todo"
      end

      test "the task window: step and tick of their own, nothing on another's", ctx do
        own = check!(ctx.mine)
        theirs = check!(ctx.others)
        conn = put_test_scope(ctx.conn, worker_scope(ctx.user))

        {:ok, window, _} =
          live(conn, "/en/admin/projects/#{ctx.block.uuid}/assignments/#{ctx.mine.uuid}")

        render_click(window, "tick_check", %{"check_uuid" => own.uuid})
        assert ticked?(ctx.mine)

        {:ok, window, _} =
          live(conn, "/en/admin/projects/#{ctx.block.uuid}/assignments/#{ctx.others.uuid}")

        render_click(window, "tick_check", %{"check_uuid" => theirs.uuid})
        render_click(window, "rename_save", %{"title" => "Renamed"})
        refute ticked?(ctx.others)
        assert Projects.get_assignment(ctx.others.uuid).task.title == ctx.others.task.title
      end

      test "the window's step, run by the root page", %{conn: conn} = ctx do
        lv = root_page(conn, ctx)

        for {row, expected} <- [{ctx.mine, "in_progress"}, {ctx.others, "todo"}] do
          send(
            lv.pid,
            {:projects, :intent, %{event: "start_task", uuid: row.uuid, user_uuid: ctx.user.uuid}}
          )

          render(lv)
          assert status(row) == expected
        end
      end

      test "an embed with the viewer's uuid agrees", %{conn: conn} = ctx do
        {:ok, lv, html} =
          live_isolated(conn, ProjectShowLive,
            session: %{"id" => ctx.block.uuid, "current_user_uuid" => ctx.user.uuid}
          )

        assert html =~ ctx.mine.task.title
        render_click(lv, "start_task", %{"uuid" => ctx.others.uuid})
        render_click(lv, "start_task", %{"uuid" => ctx.mine.uuid})

        assert status(ctx.others) == "todo"
        assert status(ctx.mine) == "in_progress"

        assert {:error, {:live_redirect, %{flash: %{"error" => "Project not found."}}}} =
                 live_isolated(conn, ProjectShowLive,
                   session: %{"id" => ctx.sibling.uuid, "current_user_uuid" => ctx.user.uuid}
                 )
      end

      test "a personal API key of theirs stays shut", %{conn: conn} = ctx do
        PhoenixKitProjects.Test.Access.grant_projects!(ctx.user)

        {:ok, _key, token} =
          ApiKeys.create(
            ctx.block,
            %{
              "name" => "Mine",
              "role" => "member",
              "user_uuid" => ctx.user.uuid,
              "scopes" => ["tasks:read", "status:write"]
            },
            actor_uuid: ctx.user.uuid
          )

        response =
          conn
          |> put_req_header("authorization", "Bearer #{token}")
          |> put_req_header("content-type", "application/json")
          |> post("#{@base}/tasks/#{ctx.mine.uuid}/start", "{}")

        assert response.status == 403
        assert status(ctx.mine) == "todo"
      end

      test "flag off: the page is shut", %{conn: conn} = ctx do
        flag!(ctx.route, false)

        assert {:error, {:live_redirect, _}} =
                 conn
                 |> put_test_scope(worker_scope(ctx.user))
                 |> live("/en/admin/projects/#{ctx.route.uuid}")
      end
    end
  end
end
