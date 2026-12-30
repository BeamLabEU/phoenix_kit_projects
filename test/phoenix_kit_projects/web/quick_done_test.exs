defmodule PhoenixKitProjects.Web.QuickDoneTest do
  @moduledoc """
  Done without the dialog (`quick_done`): the row says "Done · Undo", nothing
  is written until the time is up, and then the step is closed by one process
  of the application whether or not the page is still there — as the dialog
  confirmed with what it offers would have closed it.

      route (turn_passing, quick_done)
        first → second
        block A: a1 → a2        → block B: b1

  `write_now/1` stands for the time being up; one test lets the timer run.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKit.Users.{Auth, RolePermission, Roles}
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKitProjects.{Checks, Features, Members, Projects, PubSub, QuickDone}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.{AssignmentViewLive, ProjectShowLive}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    :ok = QuickDone.reset()
    on_exit(&QuickDone.reset/0)

    # The first account of a site is its Owner: what the write reads it as.
    admin = user!("admin")
    person!(admin, %{name: "Ada Admin"})
    olga = person!(user!("olga"), %{name: "Olga Other"})

    root = %{"start_mode" => "immediate"} |> fixture_project() |> passing!() |> quick!()

    %{
      admin: admin,
      olga: olga,
      root: root,
      anon: conn,
      conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid))
    }
  end

  defp step!(project, title, person \\ nil, status \\ "todo") do
    keys = if person, do: [{"person", person.uuid}], else: []
    task!(project, title, keys, %{"status" => status})
  end

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    Projects.get_assignment(row.uuid)
  end

  defp page(ctx, project \\ nil) do
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{(project || ctx.root).uuid}")
    view
  end

  defp done(view, row, params \\ %{}),
    do: render_click(view, "complete", Map.put(params, "uuid", row.uuid))

  defp write!(row), do: {:ok, _} = QuickDone.write_now(row.uuid)
  defp fresh(row), do: Projects.get_assignment(row.uuid)
  defp status(row), do: fresh(row).status
  defp held(view, row), do: "#row-held-#{dom(view, row)}"
  defp dialog(project), do: "#project-next-up-#{project.uuid}"

  defp entries(row) do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.resource_uuid == ^row.uuid,
        order_by: [asc: e.inserted_at, asc: e.uuid]
      )
    )
  end

  defp completions(row),
    do: row |> entries() |> Enum.filter(&(&1.action == "projects.assignment_completed"))

  describe "a Done is held" do
    test "the row says Done with Undo, and nothing is written", ctx do
      row = step!(ctx.root, "first")
      before = entries(row)
      view = page(ctx)
      done(view, row)

      refute has_element?(view, dialog(ctx.root))
      assert has_element?(view, held(view, row), "Done")
      assert has_element?(view, "#{held(view, row)}-undo", "Undo")
      # How long the Undo stays is said beside it.
      assert has_element?(view, "#{held(view, row)}-window", "6 seconds to undo")
      refute has_element?(view, "#row-start-#{dom(view, row)}")
      assert status(row) == "todo"
      assert entries(row) == before
    end

    test "Undo drops it: nothing written, nobody told", ctx do
      row = step!(ctx.root, "first")
      next = ctx.root |> step!("second", ctx.olga, "waiting") |> after!(row)
      before = {entries(row), entries(next)}
      view = page(ctx)
      done(view, row)
      view |> element("#{held(view, row)}-undo") |> render_click()

      refute has_element?(view, held(view, row))
      assert has_element?(view, "#row-start-#{dom(view, row)}")
      assert QuickDone.write_now(row.uuid) == :not_held
      assert status(row) == "todo"
      assert status(next) == "waiting"
      assert {entries(row), entries(next)} == before
    end

    test "Undo after it was written says so", ctx do
      row = step!(ctx.root, "first")
      view = page(ctx)
      done(view, row)
      write!(row)
      html = render_click(view, "undo_done", %{"uuid" => row.uuid})

      assert html =~ "It is done already"
      assert status(row) == "done"
    end

    test "Undo made up for a step of another project says nothing of it", ctx do
      foreign = step!(fixture_project(%{"start_mode" => "immediate"}), "elsewhere")
      {:ok, _} = Projects.complete_assignment(foreign, nil)
      ref = "#{Projects.get_project(foreign.project_uuid).key}-#{foreign.number}"
      assert Projects.get_assignment(ref).uuid == foreign.uuid
      view = page(ctx)

      for id <- [foreign.uuid, ref] do
        refute render_click(view, "undo_done", %{"uuid" => id}) =~ "It is done already"
        refute has_element?(view, "#flash-info")
      end

      assert status(foreign) == "done"
    end

    test "a reload shows it again to the person who pressed, and to nobody else", ctx do
      row = step!(ctx.root, "first")
      done(page(ctx), row)

      view = page(ctx)
      assert has_element?(view, held(view, row))

      other = put_test_scope(ctx.anon, fake_scope(user_uuid: ctx.olga.user_uuid))
      {:ok, view, _} = live(other, "/en/admin/projects/#{ctx.root.uuid}")
      refute has_element?(view, held(view, row))

      # And it is not theirs to take back.
      render_click(view, "undo_done", %{"uuid" => row.uuid})
      write!(row)
      assert status(row) == "done"
    end

    test "from the status menu, the board and the task window alike", ctx do
      [a, b, c, d] = for n <- ~w(a b c d), do: step!(ctx.root, n)
      view = page(ctx)

      render_click(view, "set_status", %{
        "uuid" => a.uuid,
        "status" => "done",
        "from" => "todo"
      })

      render_hook(view, "board_move", %{
        "fromStatus" => "todo",
        "moved_id" => b.uuid,
        "status" => "done"
      })

      assert_push_event(view, "pkp-board:revert", %{uuid: _})
      refute render(view) =~ "This task cannot move there."

      send(
        view.pid,
        {:projects, :intent, %{event: "complete", uuid: c.uuid, user_uuid: ctx.admin.uuid}}
      )

      done(view, d)

      for row <- [a, b, c, d] do
        assert has_element?(view, held(view, row))
        assert has_element?(view, "#board-held-#{dom(view, row)}-undo")
        assert status(row) == "todo"
      end
    end

    test "where the view draws no row, it is said above it", ctx do
      row = step!(ctx.root, "first")
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}/tasks/calendar")
      done(view, row)

      assert has_element?(view, "#held-elsewhere-#{dom(view, row)}", "first")
      view |> element("#strip-held-#{dom(view, row)}-undo") |> render_click()
      refute has_element?(view, "#held-elsewhere-#{dom(view, row)}")
    end

    test "and on the other tabs of the project, one strip on each", ctx do
      row = step!(ctx.root, "first")
      view = page(ctx)
      done(view, row)
      strip = "#held-elsewhere-#{dom(view, row)}"
      refute has_element?(view, strip)

      tabs =
        for tab <- ~w(history all_comments comments ext:tasks:hours),
            has_element?(view, "[phx-click=switch_tab][phx-value-tab='#{tab}']"),
            do: tab

      assert "history" in tabs and length(tabs) > 1

      for tab <- tabs ++ ["calendar"] do
        render_click(view, "switch_tab", %{"tab" => tab})
        assert {tab, has_element?(view, strip, "first")} == {tab, true}
        refute has_element?(view, ".hidden #{strip}")
      end

      view |> element("#strip-held-#{dom(view, row)}-undo") |> render_click()
      refute has_element?(view, strip)
    end
  end

  describe "when the time is up" do
    test "the step is closed and the page names who is next", ctx do
      row = step!(ctx.root, "first")
      next = ctx.root |> step!("second", ctx.olga, "waiting") |> after!(row)
      view = page(ctx)
      done(view, row)
      write!(row)

      assert %{status: "done", completed_by_uuid: by} = fresh(row)
      assert by == ctx.admin.uuid
      assert status(next) == "todo"
      html = render(view)
      assert html =~ "Done. Next: second (Olga Other)"
      refute has_element?(view, held(view, row))
    end

    test "it does not need the page", ctx do
      row = step!(ctx.root, "first")
      next = ctx.root |> step!("second", ctx.olga, "waiting") |> after!(row)
      Application.put_env(:phoenix_kit_projects, :quick_done_window_ms, 1_000)
      on_exit(fn -> Application.delete_env(:phoenix_kit_projects, :quick_done_window_ms) end)
      PubSub.subscribe(PubSub.topic_done(ctx.admin.uuid))

      view = page(ctx)
      done(view, row)
      # The page has heard its own Done and is not killed in the middle of a read.
      render(view)
      ref = Process.monitor(view.pid)
      # The test client is linked to the page and to this test.
      Process.flag(:trap_exit, true)
      Process.exit(view.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      assert status(row) == "todo"

      uuid = row.uuid
      assert_receive {:projects, :quick_done, %{uuid: ^uuid, event: :written}}, 5_000
      refute_receive {:projects, :quick_done, %{event: :written}}, 200

      assert status(row) == "done"
      assert status(next) == "todo"
      assert [_] = completions(row)
    end

    test "a block's last step names the first step of the next block", ctx do
      {block_a, link_a} = subproject!(ctx.root, "A")
      {block_b, link_b} = subproject!(ctx.root, "B")
      a1 = step!(block_a, "a1")
      b1 = step!(block_b, "b1", ctx.olga, "waiting")
      {:ok, _} = Projects.add_dependency(link_b.uuid, link_a.uuid)

      view = page(ctx, block_a)
      done(view, a1)
      write!(a1)

      assert render(view) =~ "Done. Next: b1 (Olga Other)"
      assert status(link_a) == "done"
      assert status(b1) == "todo"
    end

    test "a step of a block open on the page above it is held and closed there", ctx do
      {block, link} = subproject!(ctx.root, "A")
      a1 = step!(block, "a1")
      a2 = block |> step!("a2", ctx.olga, "waiting") |> after!(a1)
      view = page(ctx)
      render_click(view, "toggle_subproject", %{"uuid" => link.uuid})
      done(view, a1)
      assert has_element?(view, held(view, a1))
      write!(a1)

      assert status(a1) == "done"
      assert status(a2) == "todo"
      assert render(view) =~ "Done. Next: a2 (Olga Other)"
    end

    test "the project finished with it is said", ctx do
      row = step!(ctx.root, "only")
      view = page(ctx)
      done(view, row)
      write!(row)

      assert render(view) =~ "All tasks done"
      assert Projects.get_project(ctx.root.uuid).completed_at
    end
  end

  describe "it is judged again" do
    test "a right taken away meanwhile refuses", ctx do
      worker = user!("worker")
      person!(worker)
      {:ok, _} = Members.add_member(ctx.root, worker.uuid, role: "member")
      row = step!(ctx.root, "first")

      conn =
        put_test_scope(ctx.anon, fake_scope(user_uuid: worker.uuid, roles: [], permissions: []))

      {:ok, view, _} = live(conn, "/en/dashboard/projects?open=#{ctx.root.uuid}")
      host = find_live_child(view, "member-project-host-#{ctx.root.uuid}")
      [show] = live_children(host)
      done(show, row)
      assert has_element?(show, held(show, row))

      :ok = remove!(ctx.root, worker)
      write!(row)

      assert status(row) == "todo"
      assert completions(row) == []
    end

    test "the page says the refusal of a right the project now keeps to its managers", ctx do
      worker = user!("worker")
      person!(worker)
      {:ok, _} = Members.add_member(ctx.root, worker.uuid, role: "member")
      row = step!(ctx.root, "first")

      conn =
        put_test_scope(ctx.anon, fake_scope(user_uuid: worker.uuid, roles: [], permissions: []))

      {:ok, view, _} =
        live_isolated(conn, ProjectShowLive,
          session: %{"id" => ctx.root.uuid, "current_user_uuid" => worker.uuid}
        )

      done(view, row)

      {:ok, _} =
        PhoenixKitProjects.Authz.set_overrides(ctx.root, %{"update_status" => "managers"})

      write!(row)

      assert status(row) == "todo"
      assert render(view) =~ "permission"
      refute has_element?(view, held(view, row))
    end

    test "a condition unticked meanwhile refuses, and the page says which", ctx do
      row =
        task!(ctx.root, "first", [], %{"status" => "todo"},
          checks: [%{"phase" => "finish", "title" => "Photo taken"}]
        )

      [check] = Checks.list(row.uuid)
      opts = [assignment_uuid: row.uuid, actor_uuid: ctx.admin.uuid]
      {:ok, _} = Checks.tick(check.uuid, opts)

      view = page(ctx)
      done(view, row)
      assert has_element?(view, held(view, row))
      {:ok, _} = Checks.untick(check.uuid, opts)
      write!(row)

      assert status(row) == "todo"
      # Not just on the page: the list of conditions names it anyway.
      assert has_element?(view, "#flash-error", "Photo taken")
      refute has_element?(view, held(view, row))
    end

    test "a step put back meanwhile is left alone; one started is closed", ctx do
      back = step!(ctx.root, "back")
      on = step!(ctx.root, "on")
      view = page(ctx)
      done(view, back)
      done(view, on)
      {:ok, _} = Projects.update_assignment_status(back, %{status: "waiting"})
      {:ok, _} = Projects.update_assignment_status(on, %{status: "in_progress"})
      write!(back)
      assert render(view) =~ "changed meanwhile"
      write!(on)

      assert status(back) == "waiting"
      assert status(on) == "done"
    end

    test "a step somebody else closed keeps them", ctx do
      row = step!(ctx.root, "first")
      view = page(ctx)
      done(view, row)
      {:ok, _} = Projects.complete_assignment(row, ctx.olga.user_uuid)
      write!(row)

      assert fresh(row).completed_by_uuid == ctx.olga.user_uuid
      assert render(view) =~ "Already done by Olga Other"
    end

    test "what refuses today refuses at the press", ctx do
      row =
        task!(ctx.root, "first", [], %{"status" => "todo"},
          checks: [%{"phase" => "finish", "title" => "Photo taken"}]
        )

      view = page(ctx)
      done(view, row)
      assert has_element?(view, "#flash-error", "Photo taken")
      refute has_element?(view, held(view, row))
      assert QuickDone.write_now(row.uuid) == :not_held
    end
  end

  # No page's process runs the write, so its words are the held page's.
  test "the outcome and the refusal are in the language of the page that asked", ctx do
    row = step!(ctx.root, "first")
    ctx.root |> step!("second", ctx.olga, "waiting") |> after!(row)

    refused =
      task!(ctx.root, "checked", [], %{"status" => "todo"},
        checks: [%{"phase" => "finish", "title" => "Photo taken"}]
      )

    [check] = Checks.list(refused.uuid)
    opts = [assignment_uuid: refused.uuid, actor_uuid: ctx.admin.uuid]
    {:ok, _} = Checks.tick(check.uuid, opts)

    # As a host embeds it: the test router serves /en only.
    {:ok, view, _} =
      live_isolated(ctx.conn, ProjectShowLive,
        session: %{
          "id" => ctx.root.uuid,
          "current_user_uuid" => ctx.admin.uuid,
          "locale" => "ru"
        }
      )

    done(view, row)
    write!(row)
    # An embed has no layout to draw a flash: the page says it itself.
    said = "#project-said-#{ctx.root.uuid}"
    assert has_element?(view, said, "Выполнено. Дальше: second (Olga Other)")
    view |> element(said) |> render_click()
    refute has_element?(view, said)

    done(view, refused)
    {:ok, _} = Checks.untick(check.uuid, opts)
    assert {:ok, {:refused, text}} = QuickDone.write_now(refused.uuid)
    assert text =~ "Photo taken"
    assert text =~ ~r/[а-я]{4}/u
    refused_line = "#project-flash-#{ctx.root.uuid}"
    assert has_element?(view, refused_line, text)

    # The next answer replaces it.
    {:ok, _} = Checks.tick(check.uuid, opts)
    {:ok, _} = Projects.complete_assignment(fresh(refused), ctx.olga.user_uuid)
    done(view, refused)
    assert has_element?(view, said, "Olga Other")
    refute has_element?(view, refused_line)
  end

  test "two people press: one Done, the second hears whose it is", ctx do
    row = step!(ctx.root, "first")
    done(page(ctx), row)

    other = put_test_scope(ctx.anon, fake_scope(user_uuid: ctx.olga.user_uuid))
    {:ok, view, _} = live(other, "/en/admin/projects/#{ctx.root.uuid}")
    assert done(view, row) =~ "Ada Admin is marking this done."
    refute has_element?(view, held(view, row))

    write!(row)
    assert fresh(row).completed_by_uuid == ctx.admin.uuid
    assert [_] = completions(row)
    assert QuickDone.write_now(row.uuid) == :not_held
  end

  test "the subtasks question stays, and the Done is held after it", ctx do
    row = step!(ctx.root, "parent")
    subtask!(row, "child", [{"person", ctx.olga.uuid}])
    view = page(ctx)
    done(view, row)

    assert render(view) =~ "Tick the subtasks too?"
    refute has_element?(view, held(view, row))
    render_click(view, "confirm_action_ok", %{})
    assert has_element?(view, held(view, row))
    write!(row)
    assert status(row) == "done"
  end

  describe "the dialog is still asked" do
    test "with the flag off", ctx do
      quick!(ctx.root, false)
      row = step!(ctx.root, "first")
      view = page(ctx)
      done(view, row)
      assert has_element?(view, dialog(ctx.root))
      refute has_element?(view, "#done-with-comment-#{dom(view, row)}")
    end

    test "where the turn does not pass and something would be ready", ctx do
      passing!(ctx.root, false)
      row = step!(ctx.root, "first")
      ctx.root |> step!("second", nil, "waiting") |> after!(row)
      alone = step!(ctx.root, "alone")
      view = page(ctx)

      done(view, row)
      assert has_element?(view, dialog(ctx.root))
      render_click(view, "next_up_close", %{})

      done(view, alone)
      refute has_element?(view, dialog(ctx.root))
      assert has_element?(view, held(view, alone))
    end

    test "where a block's last step would leave that to somebody above", ctx do
      plain = fixture_project(%{"start_mode" => "immediate"})
      {block, link} = subproject!(plain, "A")
      quick!(block)
      plain |> step!("after the block", nil, "waiting") |> after!(link)
      last = step!(block, "last")

      view = page(ctx, block)
      done(view, last)
      assert has_element?(view, dialog(block))
    end

    test "with nothing running to hold it", ctx do
      row = step!(ctx.root, "first")
      view = page(ctx)
      pid = Process.whereis(QuickDone)
      Process.unregister(QuickDone)
      on_exit(fn -> Process.whereis(QuickDone) || Process.register(pid, QuickDone) end)

      done(view, row)
      assert has_element?(view, dialog(ctx.root))
      Process.register(pid, QuickDone)
    end

    test "through Done with a comment…", ctx do
      row = step!(ctx.root, "first")
      view = page(ctx)
      view |> element("#done-with-comment-#{dom(view, row)}") |> render_click()

      assert has_element?(view, dialog(ctx.root))
      refute has_element?(view, held(view, row))
    end

    test "Done with a comment… is off, but in reach of the arrow keys, while the step is held",
         ctx do
      {:ok, _} =
        Features.set_flags(Projects.get_project(ctx.root.uuid), %{"strict_order" => true})

      row = ctx.root |> step!("held") |> after!(step!(ctx.root, "first"))
      view = page(ctx)
      item = "#done-with-comment-#{dom(view, row)}"
      assert has_element?(view, "#{item}[aria-disabled=true]:not([disabled]):not([phx-click])")
      refute has_element?(view, "[role=menuitem][disabled]")
    end

    test "through Done with a comment… past the subtasks question", ctx do
      row = step!(ctx.root, "parent")
      subtask!(row, "child", [{"person", ctx.olga.uuid}])
      view = page(ctx)
      view |> element("#done-with-comment-#{dom(view, row)}") |> render_click()
      render_click(view, "confirm_action_ok", %{})

      assert has_element?(view, dialog(ctx.root))
    end
  end

  # Asked at the press, neither of two steps leaves anything to answer; the
  # second one written does.
  describe "a question that comes up while the Done is held" do
    setup do
      %{
        told: fn row ->
          row |> entries() |> Enum.filter(&(&1.action == "projects.assignment_ready"))
        end
      }
    end

    test "two steps held together: the row stays waiting and the page asks", ctx do
      passing!(ctx.root, false)
      [a, b] = for n <- ~w(a b), do: step!(ctx.root, n)
      c = ctx.root |> step!("c", ctx.olga, "waiting") |> after!(a) |> after!(b)
      view = page(ctx)
      done(view, a)
      done(view, b)
      assert has_element?(view, held(view, a))
      assert has_element?(view, held(view, b))

      write!(a)
      refute has_element?(view, dialog(ctx.root))
      write!(b)

      assert Enum.map([a, b, c], &status/1) == ["done", "done", "waiting"]
      assert ctx.told.(c) == []
      assert has_element?(view, dialog(ctx.root), "“b” is done. Start what comes next?")
      refute has_element?(view, dialog(ctx.root), "Its last task is done")
      refute has_element?(view, "#flash-info", "Next")

      render_submit(view, "next_up_confirm", %{"uuid" => b.uuid})
      assert status(c) == "todo"
      assert [_] = ctx.told.(c)
    end

    test "closed without an answer, it stays waiting", ctx do
      passing!(ctx.root, false)
      [a, b] = for n <- ~w(a b), do: step!(ctx.root, n)
      c = ctx.root |> step!("c", ctx.olga, "waiting") |> after!(a) |> after!(b)
      view = page(ctx)
      done(view, a)
      done(view, b)
      write!(a)
      write!(b)
      render_click(view, "next_up_close", %{})
      assert status(c) == "waiting"
      assert ctx.told.(c) == []
    end

    test "the turn stopped passing meanwhile", ctx do
      a = step!(ctx.root, "a")
      c = ctx.root |> step!("c", ctx.olga, "waiting") |> after!(a)
      view = page(ctx)
      done(view, a)
      passing!(Projects.get_project(ctx.root.uuid), false)
      write!(a)

      assert {status(a), status(c), ctx.told.(c)} == {"done", "waiting", []}
      assert has_element?(view, dialog(ctx.root), "c")
    end

    test "with the page gone it stays waiting", ctx do
      a = step!(ctx.root, "a")
      c = ctx.root |> step!("c", ctx.olga, "waiting") |> after!(a)
      view = page(ctx)
      done(view, a)
      GenServer.stop(view.pid)
      passing!(Projects.get_project(ctx.root.uuid), false)
      write!(a)

      assert {status(a), status(c), ctx.told.(c)} == {"done", "waiting", []}
    end

    test "a step of a block open on the page above", ctx do
      {block, link} = subproject!(ctx.root, "A")
      [a, b] = for n <- ~w(a b), do: step!(block, n)
      c = block |> step!("c", ctx.olga, "waiting") |> after!(a)
      view = page(ctx)
      render_click(view, "toggle_subproject", %{"uuid" => link.uuid})
      done(view, a)
      passing!(Projects.get_project(ctx.root.uuid), false)
      write!(a)

      assert Enum.map([a, b, c], &status/1) == ["done", "todo", "waiting"]
      assert has_element?(view, "#{dialog(ctx.root)} #next-up-task-#{c.uuid}")
      render_submit(view, "next_up_confirm", %{"uuid" => a.uuid})
      assert status(c) == "todo"
    end

    test "where the turn passes, two steps held together let it go once", ctx do
      [a, b] = for n <- ~w(a b), do: step!(ctx.root, n)
      c = ctx.root |> step!("c", ctx.olga, "waiting") |> after!(a) |> after!(b)
      view = page(ctx)
      done(view, a)
      done(view, b)
      write!(a)
      assert status(c) == "waiting"
      write!(b)
      assert status(c) == "todo"
      assert [_] = ctx.told.(c)
      refute has_element?(view, dialog(ctx.root))
    end
  end

  # Pressed on a step the page no longer draws: its block was folded, or the
  # page loaded anew (blocks start folded).
  describe "a step of a block that is not open" do
    setup ctx do
      {block, link} = subproject!(ctx.root, "A")
      {deep, _} = subproject!(block, "Deep")
      row = step!(block, "a1")
      step!(block, "a2")
      inner = step!(deep, "inside")

      %{
        block: block,
        link: link,
        row: row,
        inner: inner,
        strip: fn view, a -> "#held-elsewhere-#{dom(view, a)}" end
      }
    end

    test "folded: the strip has it with Undo, and the page says the outcome", ctx do
      view = page(ctx)
      render_click(view, "toggle_subproject", %{"uuid" => ctx.link.uuid})
      done(view, ctx.row)
      assert has_element?(view, held(view, ctx.row))
      refute has_element?(view, ctx.strip.(view, ctx.row))

      render_click(view, "toggle_subproject", %{"uuid" => ctx.link.uuid})
      refute has_element?(view, held(view, ctx.row))
      assert has_element?(view, ctx.strip.(view, ctx.row), "a1")

      write!(ctx.row)
      refute has_element?(view, ctx.strip.(view, ctx.row))
      assert has_element?(view, "#flash-info", "Done.")
    end

    test "after a reload, at any depth; Undo works from there", ctx do
      done(page(ctx, ctx.block), ctx.row)
      [link] = for l <- Projects.list_assignments(ctx.block.uuid), l.child_project_uuid, do: l
      done(page(ctx, Projects.get_project(link.child_project_uuid)), ctx.inner)

      view = page(ctx)
      for a <- [ctx.row, ctx.inner], do: assert(has_element?(view, ctx.strip.(view, a)))

      view |> element("#strip-held-#{dom(view, ctx.inner)}-undo") |> render_click()
      refute has_element?(view, ctx.strip.(view, ctx.inner))
      assert QuickDone.write_now(ctx.inner.uuid) == :not_held
      write!(ctx.row)
      assert has_element?(view, "#flash-info", "Done.")
    end

    test "after a reload a refusal is said too", ctx do
      done(page(ctx, ctx.block), ctx.row)
      view = page(ctx)
      {:ok, _} = PhoenixKitProjects.Extensions.disable(ctx.block, "tasks", actor_uuid: nil)
      assert {:ok, {:refused, _}} = QuickDone.write_now(ctx.row.uuid)
      assert has_element?(view, "#flash-error", "This feature is turned off for this project.")
    end

    test "the page of another project neither shows it nor speaks of it", ctx do
      done(page(ctx, ctx.block), ctx.row)
      view = page(ctx, fixture_project(%{"start_mode" => "immediate"}))
      refute has_element?(view, ctx.strip.(view, ctx.row))
      write!(ctx.row)
      refute has_element?(view, "#flash-info")
    end
  end

  describe "one line at a time, and a true one" do
    defp refuse_moves!(project) do
      {:ok, _} =
        PhoenixKitProjects.Authz.set_overrides(Projects.get_project(project.uuid), %{
          "update_status" => "managers"
        })
    end

    defp embedded(ctx, user_uuid) do
      {:ok, view, _} =
        live_isolated(
          put_test_scope(ctx.anon, fake_scope(user_uuid: user_uuid, roles: [], permissions: [])),
          ProjectShowLive,
          session: %{"id" => ctx.root.uuid, "current_user_uuid" => user_uuid}
        )

      view
    end

    test "a refusal takes the older line away", ctx do
      {:ok, _} = Members.add_member(ctx.root, ctx.olga.user_uuid, role: "member")
      [a, b] = for n <- ~w(a b), do: step!(ctx.root, n)
      view = embedded(ctx, ctx.olga.user_uuid)
      done(view, a)
      write!(a)
      assert has_element?(view, "#project-said-#{ctx.root.uuid}")

      done(view, b)
      refuse_moves!(ctx.root)
      assert {:ok, {:refused, _}} = QuickDone.write_now(b.uuid)
      assert has_element?(view, "#project-flash-#{ctx.root.uuid}")
      refute has_element?(view, "#project-said-#{ctx.root.uuid}")

      # Closed, it does not uncover the line before it.
      view |> element("#project-flash-#{ctx.root.uuid}") |> render_click()
      refute has_element?(view, "#project-said-#{ctx.root.uuid}")
    end

    test "so does one of a press", ctx do
      {:ok, _} = Members.add_member(ctx.root, ctx.olga.user_uuid, role: "member")
      [a, b] = for n <- ~w(a b), do: step!(ctx.root, n)
      view = embedded(ctx, ctx.olga.user_uuid)
      done(view, a)
      write!(a)
      refuse_moves!(ctx.root)
      send(view.pid, {:projects, :project_updated, %{uuid: ctx.root.uuid}})
      done(view, b)
      assert has_element?(view, "#project-flash-#{ctx.root.uuid}")
      refute has_element?(view, "#project-said-#{ctx.root.uuid}")
    end

    test "a card somebody else holds: who holds it, and nothing more", ctx do
      row = step!(ctx.root, "first")
      done(page(ctx), row)
      other = put_test_scope(ctx.anon, fake_scope(user_uuid: ctx.olga.user_uuid))
      {:ok, view, _} = live(other, "/en/admin/projects/#{ctx.root.uuid}")

      for _ <- 1..2 do
        render_hook(view, "board_move", %{
          "fromStatus" => "todo",
          "moved_id" => row.uuid,
          "status" => "done"
        })

        assert has_element?(view, "#flash-info", "Ada Admin is marking this done.")
        refute has_element?(view, "#flash-error")
      end
    end

    test "a parent and its subtask pressed together keep what comes next", ctx do
      parent = step!(ctx.root, "parent")
      sub = subtask!(parent, "sub")
      ctx.root |> step!("next", ctx.olga, "waiting") |> after!(parent)
      view = page(ctx)
      done(view, parent)
      done(view, sub)
      write!(parent)
      assert has_element?(view, "#flash-info", "Done. Next: next")
      assert {:ok, :already} = QuickDone.write_now(sub.uuid)
      assert has_element?(view, "#flash-info", "Done. Next: next")
    end

    test "Undo while it is being written does not say it is done", ctx do
      row = step!(ctx.root, "first")
      view = page(ctx)
      test = self()

      assert :held =
               QuickDone.hold(row.uuid, ctx.admin.uuid, {__MODULE__, :wait_and_refuse, [test]})

      spawn(fn -> send(test, {:over, QuickDone.write_now(row.uuid)}) end)
      assert_receive {:writing, writer}
      html = render_click(view, "undo_done", %{"uuid" => row.uuid})
      refute html =~ "It is done already"
      assert has_element?(view, "#flash-info", "This task is being marked done.")

      send(writer, :go_on)
      assert_receive {:over, {:ok, {:refused, _}}}
      assert has_element?(view, "#flash-error", "No.")
      refute has_element?(view, "#flash-info")
    end

    test "with the holder gone the row goes back by itself, and Undo says nothing untrue", ctx do
      row = step!(ctx.root, "first")
      view = page(ctx)
      done(view, row)
      assert has_element?(view, held(view, row))
      pid = Process.whereis(QuickDone)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}

      refute has_element?(view, held(view, row))
      assert has_element?(view, "#row-start-#{dom(view, row)}")
      html = render_click(view, "undo_done", %{"uuid" => row.uuid})
      refute html =~ "It is done already"
      assert status(row) == "todo"
    end
  end

  # A write that has begun, and is refused in the end.
  def wait_and_refuse(test) do
    send(test, {:writing, self()})

    receive do
      :go_on -> {:refused, "No."}
    end
  end

  test "a step taken out of the list meanwhile is not closed", ctx do
    row = step!(ctx.root, "first")
    done(page(ctx), row)
    query = from(a in PhoenixKitProjects.Schemas.Assignment, where: a.uuid == ^row.uuid)
    Repo.update_all(query, set: [review_status: "removed"])

    assert {:ok, :changed} = QuickDone.write_now(row.uuid)
    assert status(row) == "todo"
  end

  test "a failure after the step was closed is not said to be a failed write", ctx do
    row = step!(ctx.root, "first")
    view = page(ctx)
    write = {__MODULE__, :close_and_crash, [row, ctx.admin.uuid]}
    assert :held = QuickDone.hold(row.uuid, ctx.admin.uuid, write)

    ExUnit.CaptureLog.capture_log(fn -> {:ok, :failed} = QuickDone.write_now(row.uuid) end)
    assert has_element?(view, "#flash-info", "Done.")
    refute has_element?(view, "#flash-error")
  end

  def close_and_crash(row, user_uuid) do
    {:ok, _} = Projects.complete_assignment(row, user_uuid)
    raise "boom"
  end

  # An account with two roles a session switches between; `first` is the one a
  # session that never switched acts as.
  describe "the role the person was acting in" do
    setup ctx do
      {:ok, _} = PhoenixKit.Settings.update_boolean_setting("role_switcher_enabled", true)
      user = user!("two-roles")

      [first, second] =
        for name <- ["First", "Second"] do
          {:ok, role} = Roles.create_role(%{"name" => "#{name}-#{uniq()}"})
          {:ok, _} = Roles.assign_role(user, role.name)
          role
        end

      allow = fn role ->
        for key <- ["projects", "projects.admin_all"],
            do: Repo.insert!(%RolePermission{role_uuid: role.uuid, module_key: key})
      end

      acting = fn role ->
        scope = Scope.for_user(%{Auth.get_user(user.uuid) | active_role_uuid: role.uuid})
        assert Scope.active_role(scope).uuid == role.uuid
        # The test session is a cookie: a whole account does not fit.
        slim = %Auth.User{uuid: user.uuid, email: user.email, active_role_uuid: role.uuid}
        scope = %{scope | user: slim, role_records: []}

        {:ok, view, _} =
          live(put_test_scope(ctx.anon, scope), "/en/admin/projects/#{ctx.root.uuid}")

        view
      end

      %{user: user, first: first, second: second, allow: allow, acting: acting}
    end

    test "its rights are the ones the write asks", ctx do
      ctx.allow.(ctx.second)
      row = step!(ctx.root, "a")
      view = ctx.acting.(ctx.second)
      done(view, row)
      assert has_element?(view, held(view, row))

      write!(row)
      assert {status(row), fresh(row).completed_by_uuid} == {"done", ctx.user.uuid}
    end

    test "a right of another role of the account does not stand in", ctx do
      flag!(ctx.root)
      ctx.allow.(ctx.first)
      row = step!(ctx.root, "a", person!(ctx.user))
      view = ctx.acting.(ctx.second)
      done(view, row)
      assert has_element?(view, held(view, row))

      {:ok, _} =
        Projects.update_assignment_form(fresh(row), %{
          "assignees" => [{"person", ctx.olga.uuid}]
        })

      assert {:ok, {:refused, _}} = QuickDone.write_now(row.uuid)
      assert status(row) == "todo"
    end

    test "taken away meanwhile, the Done is refused", ctx do
      for role <- [ctx.first, ctx.second], do: ctx.allow.(role)
      row = step!(ctx.root, "a")
      view = ctx.acting.(ctx.second)
      done(view, row)
      {:ok, _} = Roles.remove_role(ctx.user, ctx.second.name)

      assert {:ok, {:refused, _}} = QuickDone.write_now(row.uuid)
      assert status(row) == "todo"
      assert has_element?(view, "#flash-error", "You don't have permission to do that here.")
    end

    test "the other role taken away changes nothing", ctx do
      ctx.allow.(ctx.second)
      row = step!(ctx.root, "a")
      done(ctx.acting.(ctx.second), row)
      {:ok, _} = Roles.remove_role(ctx.user, ctx.first.name)

      write!(row)
      assert status(row) == "done"
    end
  end

  test "what it writes and whom it tells is what the untouched dialog does", ctx do
    written = fn quick? ->
      root = %{"start_mode" => "immediate"} |> fixture_project() |> passing!() |> quick!(quick?)
      {block, link} = subproject!(root, "A")
      first = step!(block, "first")
      Projects.stamp_assignment(first, %{created_by_uuid: ctx.olga.user_uuid})
      next = block |> step!("second", ctx.olga, "waiting") |> after!(first)
      {inner, inner_link} = subproject!(block, "Inner")
      {:ok, _} = Projects.add_dependency(inner_link.uuid, first.uuid)
      deep = step!(inner, "deep", ctx.olga, "waiting")
      rows = [first, next, inner_link, deep, link]

      since = Enum.map(rows, &length(entries(&1)))
      view = page(ctx, block)
      done(view, first)

      if quick?,
        do: write!(first),
        else: render_submit(view, "next_up_confirm", %{"uuid" => first.uuid})

      for {row, n} <- Enum.zip(rows, since) do
        lines =
          for e <- row |> entries() |> Enum.drop(n) do
            told = if e.target_uuid, do: e.metadata["notification_text"]
            {e.action, e.actor_uuid, e.target_uuid, strip(told), Map.keys(e.metadata)}
          end

        a = fresh(row)
        {a.status, a.completed_by_uuid, a.progress_pct, Enum.sort(lines)}
      end
    end

    assert [{"done", by, 100, _} | _] = dialog = written.(false)
    assert by == ctx.admin.uuid
    assert written.(true) == dialog
  end

  # Everybody's lines and stamps, for a step of a block that ends with it.
  test "so it does for a worker on that step alone, who ends a block with it", ctx do
    written = fn quick? ->
      worker = user!("worker")
      person = person!(worker, %{name: "Wim Worker"})

      root =
        %{"start_mode" => "immediate"}
        |> fixture_project()
        |> passing!()
        |> quick!(quick?)
        |> flag!()

      {a, a_link} = subproject!(root, "A")
      {b, b_link} = subproject!(root, "B")
      {:ok, _} = Projects.add_dependency(b_link.uuid, a_link.uuid)
      last = step!(a, "last", person)
      Projects.stamp_assignment(last, %{created_by_uuid: ctx.admin.uuid})
      b1 = step!(b, "b1", ctx.olga, "waiting")
      rows = [last, a_link, b_link, b1]
      since = Enum.map(rows, &length(entries(&1)))

      scope = fake_scope(user_uuid: worker.uuid, roles: [], permissions: [])

      {:ok, view, _} =
        live_isolated(put_test_scope(ctx.anon, scope), ProjectShowLive,
          session: %{"id" => a.uuid, "current_user_uuid" => worker.uuid}
        )

      done(view, last)

      if quick?,
        do: write!(last),
        else: render_submit(view, "next_up_confirm", %{"uuid" => last.uuid})

      who = %{worker.uuid => :worker, ctx.admin.uuid => :admin, ctx.olga.user_uuid => :olga}

      for {row, n} <- Enum.zip(rows, since) do
        lines =
          for e <- row |> entries() |> Enum.drop(n),
              do: {e.action, who[e.actor_uuid], who[e.target_uuid], Map.keys(e.metadata)}

        {status(row), who[fresh(row).completed_by_uuid], Enum.sort(lines)}
      end
    end

    assert [{"done", :worker, _}, {"done", _, _}, _, {"todo", nil, [_ | _]}] =
             dialog = written.(false)

    assert written.(true) == dialog
  end

  # The fixtures number their projects.
  defp strip(nil), do: nil
  defp strip(text), do: String.replace(text, ~r/\d+/, "N")

  defp remove!(project, user) do
    {:ok, _} = Members.remove_member(project, user.uuid)
    :ok
  end

  test "the task window sends its Done to the page", ctx do
    row = step!(ctx.root, "first")

    session = %{
      "project_id" => ctx.root.uuid,
      "id" => row.uuid,
      "current_user_uuid" => ctx.admin.uuid,
      "mode" => "emit",
      "pubsub_topic" => "quick-#{uniq()}",
      "frame_ref" => 1,
      "step_intents" => "1"
    }

    {:ok, window, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
    PubSub.subscribe(session["pubsub_topic"])
    render_click(window, "step", %{"step" => "complete"})
    uuid = row.uuid
    assert_receive {:projects, :intent, %{event: "complete", uuid: ^uuid}}
  end
end
