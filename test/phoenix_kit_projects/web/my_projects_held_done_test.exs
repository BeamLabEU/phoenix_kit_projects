defmodule PhoenixKitProjects.Web.MyProjectsHeldDoneTest do
  @moduledoc """
  A Done pressed on a project and My Projects opened within its seconds: the
  step reads as held there, can be taken back there, and what became of it is
  said there. A page that is open on the step's project speaks for itself.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import ExUnit.CaptureLog
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Authz, Members, Projects, QuickDone}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    :ok = QuickDone.reset()
    on_exit(&QuickDone.reset/0)

    user!("admin")
    worker = user!("worker")
    person = person!(worker, %{name: "Wim Worker"})
    root = seated!(worker)

    %{
      worker: worker,
      person: person,
      root: root,
      a: mine!(root, "Cut boards", person),
      conn: put_test_scope(conn, fake_scope(user_uuid: worker.uuid, permissions: [], roles: []))
    }
  end

  defp seated!(worker) do
    root = %{"start_mode" => "immediate"} |> fixture_project() |> passing!() |> quick!()
    {:ok, _} = Members.add_member(root, worker.uuid, role: "member")
    {:ok, root} = Projects.start_project(root)
    root
  end

  defp mine!(project, title, person),
    do: task!(project, title, [{"person", person.uuid}], %{"status" => "todo"})

  defp list(ctx, query \\ "") do
    {:ok, view, _} = live(ctx.conn, "/en/dashboard/projects" <> query)
    view
  end

  # The project's page inside the popup host of an open project.
  defp inside(view, project) do
    host = find_live_child(view, "member-project-host-#{project.uuid}")
    host |> live_children() |> List.first()
  end

  # As the project page holds it.
  defp press!(ctx, row) do
    {:ok, view, _} =
      live_isolated(ctx.conn, PhoenixKitProjects.Web.ProjectShowLive,
        session: %{"id" => row.project_uuid, "current_user_uuid" => ctx.worker.uuid}
      )

    render_click(view, "complete", %{"uuid" => row.uuid})
    assert MapSet.member?(QuickDone.held_for(ctx.worker.uuid), row.uuid)
    GenServer.stop(view.pid)
  end

  defp refuse!(project) do
    {:ok, _} =
      Authz.set_overrides(Projects.get_project(project.uuid), %{"update_status" => "managers"})

    :ok
  end

  defp row(a), do: "#my-step-#{a.uuid}"
  defp held(a), do: "#my-step-held-#{a.uuid}"
  defp refused(a), do: "#my-step-refused-#{a.uuid}"
  defp status(a), do: Projects.get_assignment(a.uuid).status

  # A write that has begun, and is refused in the end.
  def wait_and_refuse(test) do
    send(test, {:writing, self()})

    receive do
      :go_on -> {:refused, "No."}
    end
  end

  test "the step reads as held, and Undo is not inside the row's link", ctx do
    view = list(ctx)
    assert has_element?(view, row(ctx.a), "Can be started")
    press!(ctx, ctx.a)

    for view <- [view, list(ctx)] do
      assert has_element?(view, held(ctx.a), "Done")
      refute has_element?(view, "#my-steps", "Can be started")
      refute has_element?(view, "a #my-step-held-#{ctx.a.uuid}-undo")
    end

    view |> element("#{held(ctx.a)}-undo") |> render_click()
    refute has_element?(view, held(ctx.a))
    assert has_element?(view, row(ctx.a), "Can be started")
    assert QuickDone.write_now(ctx.a.uuid) == :not_held
  end

  test "written: the step leaves the list, and what comes next is said", ctx do
    next = mine!(ctx.root, "Paint boards", ctx.person)
    {:ok, _} = Projects.update_assignment_status(next, %{status: "waiting"})
    {:ok, _} = Projects.add_dependency(next.uuid, ctx.a.uuid)
    press!(ctx, ctx.a)
    view = list(ctx)
    {:ok, _} = QuickDone.write_now(ctx.a.uuid)

    assert has_element?(view, "#my-steps-said", "Cut boards")
    assert has_element?(view, "#my-steps-said", "Done. Next: Paint boards")
    refute has_element?(view, "#my-steps-said", "waits for a person")
    refute has_element?(view, row(ctx.a))
    assert has_element?(view, row(next), "Can be started")
    view |> element("#my-steps-said-close") |> render_click()
    refute has_element?(view, "#my-steps-said")
  end

  test "the step's name stands apart from what is said of it", ctx do
    press!(ctx, ctx.a)
    view = list(ctx)
    {:ok, _} = QuickDone.write_now(ctx.a.uuid)

    assert has_element?(view, "#my-steps-said strong", "Cut boards")
    text = view |> element("#my-steps-said") |> render() |> LazyHTML.from_fragment()
    assert text |> LazyHTML.text() |> String.replace(~r/\s+/, " ") =~ "Cut boards — "
  end

  test "the last step of a block, pressed where the block's own page is open", ctx do
    {block, _} = subproject!(ctx.root, "Contract")
    row = mine!(block, "Sign", ctx.person)
    view = list(ctx, "?open=#{block.uuid}")

    inside = inside(view, block)

    render_click(inside, "complete", %{"uuid" => row.uuid})
    {:ok, {:done, _}} = QuickDone.write_now(row.uuid)

    html = render(inside)
    name = Projects.get_project(block.uuid).name
    assert html =~ "All tasks of “#{name}” are done."
    refute html =~ "project completed"
    refute Projects.get_project(ctx.root.uuid).completed_at
  end

  test "the last step of the whole project says the project is completed", ctx do
    view = list(ctx, "?open=#{ctx.root.uuid}")

    inside = inside(view, ctx.root)

    render_click(inside, "complete", %{"uuid" => ctx.a.uuid})
    {:ok, {:done, _}} = QuickDone.write_now(ctx.a.uuid)
    assert render(inside) =~ "All tasks done — project completed!"
  end

  test "a refusal stays until it is closed, whatever else happens", ctx do
    second = seated!(ctx.worker)
    b = mine!(second, "Glue edges", ctx.person)
    press!(ctx, ctx.a)
    press!(ctx, b)
    view = list(ctx)
    refuse!(ctx.root)
    {:ok, _} = Projects.update_assignment_form(ctx.a, %{"assignees" => []})
    assert {:ok, {:refused, _}} = QuickDone.write_now(ctx.a.uuid)

    assert has_element?(view, refused(ctx.a), "Cut boards")
    assert has_element?(view, refused(ctx.a), "You don't have permission to do that here.")

    # Another step's outcome, and a reload of the list.
    {:ok, {:done, _}} = QuickDone.write_now(b.uuid)
    send(view.pid, :reload_settled)
    mine!(second, "Sand edges", ctx.person)
    assert has_element?(view, "#my-steps-said", "Glue edges")
    assert has_element?(view, refused(ctx.a))

    view |> element("#{refused(ctx.a)}-close") |> render_click()
    refute has_element?(view, refused(ctx.a))
    assert status(ctx.a) == "todo"
  end

  test "a refusal goes when the step is pressed again", ctx do
    press!(ctx, ctx.a)
    view = list(ctx)
    refuse!(ctx.root)
    {:ok, _} = Projects.update_assignment_form(ctx.a, %{"assignees" => []})
    assert {:ok, {:refused, _}} = QuickDone.write_now(ctx.a.uuid)
    assert has_element?(view, refused(ctx.a))

    {:ok, _} =
      Projects.update_assignment_form(Projects.get_assignment(ctx.a.uuid), %{
        "assignees" => [{"person", ctx.person.uuid}]
      })

    press!(ctx, ctx.a)
    refute has_element?(view, refused(ctx.a))
  end

  test "with its project open the page inside speaks, with another one this page does", ctx do
    other = seated!(ctx.worker)
    press!(ctx, ctx.a)
    own = list(ctx, "?open=#{ctx.root.uuid}")
    foreign = list(ctx, "?open=#{other.uuid}")
    {:ok, {:done, _}} = QuickDone.write_now(ctx.a.uuid)

    refute has_element?(own, "#my-steps-said")
    assert has_element?(foreign, "#my-steps-said", "Cut boards")
  end

  test "Undo that came too late: the refusal that follows stands alone", ctx do
    test = self()

    write = {__MODULE__, :wait_and_refuse, [test]}
    assert :held = QuickDone.hold(ctx.a.uuid, ctx.worker.uuid, write)
    view = list(ctx)
    spawn(fn -> send(test, {:over, QuickDone.write_now(ctx.a.uuid)}) end)
    assert_receive {:writing, writer}
    view |> element("#{held(ctx.a)}-undo") |> render_click()
    assert has_element?(view, "#my-steps-said", "This task is being marked done.")

    send(writer, :go_on)
    assert_receive {:over, _}
    assert has_element?(view, refused(ctx.a), "No.")
    refute has_element?(view, "#my-steps-said")
  end

  test "an Undo made up for a step that is not held says nothing of it", ctx do
    foreign = fixture_project(%{"start_mode" => "immediate"})
    secret = task!(foreign, "Secret step", [], %{"status" => "todo"})
    {:ok, _} = Projects.complete_assignment(secret, nil)
    ref = "#{Projects.get_project(foreign.uuid).key}-#{secret.number}"
    assert Projects.get_assignment(ref).uuid == secret.uuid

    stranger = fake_scope(user_uuid: user!("stranger").uuid, permissions: [], roles: [])
    stranger = %{ctx | conn: put_test_scope(ctx.conn, stranger)}

    for who <- [stranger, ctx], view = list(who), id <- [secret.uuid, ref, "nonsense"] do
      html = render_click(view, "undo_done", %{"uuid" => id})
      refute html =~ "Secret step"
      refute html =~ "It is done already"
      refute has_element?(view, "#my-steps-said")
    end

    assert status(secret) == "done"
  end

  test "an own Undo that came after the write leaves what was said of it", ctx do
    press!(ctx, ctx.a)
    view = list(ctx)
    {:ok, _} = QuickDone.write_now(ctx.a.uuid)
    render_click(view, "undo_done", %{"uuid" => ctx.a.uuid})
    assert has_element?(view, "#my-steps-said", "Cut boards")
    assert has_element?(view, "#my-steps-said", "Done.")
    assert status(ctx.a) == "done"
  end

  test "steps left to a person's answer: said, with where to give it", ctx do
    next = mine!(ctx.root, "Paint boards", ctx.person)
    {:ok, _} = Projects.update_assignment_status(next, %{status: "waiting"})
    {:ok, _} = Projects.add_dependency(next.uuid, ctx.a.uuid)
    press!(ctx, ctx.a)
    view = list(ctx)
    passing!(Projects.get_project(ctx.root.uuid), false)
    {:ok, {:done, %{finished: [_]}}} = QuickDone.write_now(ctx.a.uuid)

    assert status(next) == "waiting"

    assert has_element?(
             view,
             "#my-steps-said",
             "Done. What comes next waits for a person: open the project."
           )
  end

  test "the holder gone, the step goes back", ctx do
    press!(ctx, ctx.a)
    view = list(ctx)
    assert has_element?(view, held(ctx.a))
    pid = Process.whereis(QuickDone)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    refute has_element?(view, held(ctx.a))
    assert has_element?(view, row(ctx.a), "Can be started")
  end

  test "a refusal is logged with the task and no name", ctx do
    press!(ctx, ctx.a)
    refuse!(ctx.root)
    {:ok, _} = Projects.update_assignment_form(ctx.a, %{"assignees" => []})
    log = capture_log(fn -> QuickDone.write_now(ctx.a.uuid) end)

    assert log =~ ctx.a.uuid
    assert log =~ "refused"

    for personal <- ["Cut boards", "Wim", ctx.worker.email, ctx.worker.uuid],
        do: refute(log =~ personal)
  end
end
