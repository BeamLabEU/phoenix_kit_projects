defmodule PhoenixKitProjects.Web.GateHintsLiveTest do
  @moduledoc """
  What the page says in advance about a step that is held back: the board's
  Start and Done buttons and the status menus' entries are off with the
  reason as text beside them, and a project with no condition to tick and no
  strict order looks as it always did. The server still judges the step.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Checks, Features, Gate, Members, Outline, Projects, QueryCounter}
  alias PhoenixKitProjects.Web.{AssignmentViewLive, GateHints}

  setup %{conn: conn} do
    {:ok, conn: put_test_scope(conn, fake_scope([])), project: project!()}
  end

  defp project!(flags \\ %{}) do
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, project} = if flags == %{}, do: {:ok, project}, else: Features.set_flags(project, flags)
    {:ok, _} = Projects.start_project(project)
    project
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp task!(project, title, checks \\ [], status \\ "todo") do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => status},
        checks: checks
      )

    a
  end

  defp show(ctx, project \\ nil),
    do: live(ctx.conn, "/en/admin/projects/#{(project || ctx.project).uuid}")

  defp tick_all!(a) do
    for check <- Checks.list(a.uuid),
        do: {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)
  end

  defp text(view, selector),
    do:
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()

  describe "the board's buttons" do
    test "Start is off with the conditions to tick said under it; ticked, it is on", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys"), c("start", "Plan")])
      {:ok, view, _} = show(ctx)

      assert has_element?(view, "#board-start-#{a.uuid}[aria-disabled=true]")
      assert text(view, "#board-start-hint-#{a.uuid}") == "tick 2 conditions"

      tick_all!(a)
      {:ok, view, _} = show(ctx)

      assert has_element?(view, "#board-start-#{a.uuid}")
      refute has_element?(view, "#board-start-#{a.uuid}[aria-disabled=true]")
      refute has_element?(view, "#board-start-hint-#{a.uuid}")
    end

    test "Done counts both lists from a task not started, and the 'before close' ones once started",
         ctx do
      todo = task!(ctx.project, "From todo", [c("start", "Keys"), c("finish", "Paid")])

      started = task!(ctx.project, "Started", [c("start", "Keys"), c("finish", "Paid")])
      [keys, _paid] = Checks.list(started.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: started.uuid)
      {:ok, _} = Projects.update_assignment_status(started, %{status: "in_progress"})

      {:ok, view, _} = show(ctx)

      # A task not started has Start on the board; its Done is in the menu.
      assert has_element?(view, "#board-status-#{todo.uuid}-done[aria-disabled=true]")
      assert text(view, "#board-status-hint-#{todo.uuid}-done") == "tick 2 conditions"
      assert has_element?(view, "#board-done-#{started.uuid}[aria-disabled=true]")
      assert text(view, "#board-done-hint-#{started.uuid}") == "tick 1 condition"
    end

    test "a task with no conditions has plain buttons and no caption anywhere", ctx do
      a = task!(ctx.project, "Plain")
      {:ok, view, _} = show(ctx)

      assert has_element?(view, "#board-start-#{a.uuid}")
      refute has_element?(view, "#board-start-#{a.uuid}[aria-disabled=true]")
      refute has_element?(view, "[id*=hint]")
    end
  end

  describe "a press on a step held back" do
    # Not `disabled`: such a button takes no focus, so its reason is never read out.
    test "the board's buttons are reached by the keys, and a press says why", ctx do
      todo = task!(ctx.project, "Measure", [c("start", "Keys")])
      started = task!(ctx.project, "Paint", [c("finish", "Paid")], "in_progress")
      {:ok, view, _} = show(ctx)

      for {button, row, status} <- [
            {"#board-start-#{todo.uuid}", todo, "todo"},
            {"#board-done-#{started.uuid}", started, "in_progress"}
          ] do
        assert has_element?(
                 view,
                 "#{button}[aria-disabled=true][aria-describedby]:not([disabled])"
               )

        assert view |> element(button) |> render_click() =~ "Tick the conditions first"
        assert Projects.get_assignment(row.uuid).status == status
      end

      refute has_element?(view, "[id^='project-next-up-']")
    end
  end

  describe "the status menus" do
    test "the entries for a held-back step are off and say why; the others are not", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = show(ctx)

      for prefix <- ~w(row-status board-status status-menu) do
        # Off, but not `disabled`: the arrow keys reach it and its reason.
        for status <- ~w(in_progress done todo) do
          item = "##{prefix}-#{a.uuid}-#{status}"
          assert has_element?(view, "#{item}[aria-disabled=true]:not([disabled])")
          refute has_element?(view, "#{item}[phx-click]")
        end

        assert text(view, "##{prefix}-hint-#{a.uuid}-in_progress") == "tick 1 condition"
        refute has_element?(view, "##{prefix}-#{a.uuid}-waiting[aria-disabled]")
        assert has_element?(view, "##{prefix}-#{a.uuid}-waiting[phx-click=set_status]")
      end
    end

    test "the server judges the step all the same", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = show(ctx)

      html = render_click(view, "set_status", %{"uuid" => a.uuid, "status" => "in_progress"})

      assert html =~ "Tick the conditions first"
      assert Projects.get_assignment(a.uuid).status == "todo"
    end
  end

  describe "the strict order" do
    test "a task that waits on an open one says what for, and is on when it is done", ctx do
      project = project!(%{"strict_order" => true})
      first = task!(project, "Pour the base")
      second = task!(project, "Lay the tiles")
      {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)

      {:ok, view, _} = show(ctx, project)

      assert has_element?(view, "#board-start-#{second.uuid}[aria-disabled=true]")
      assert text(view, "#board-start-hint-#{second.uuid}") == "waiting for: Pour the base"
      refute has_element?(view, "#board-start-#{first.uuid}[aria-disabled=true]")

      {:ok, _} = Projects.complete_assignment(Projects.get_assignment(first.uuid), nil)
      {:ok, view, _} = show(ctx, project)
      refute has_element?(view, "#board-start-#{second.uuid}[aria-disabled=true]")
    end

    test "both: the conditions and what is waited for, in one line", ctx do
      project = project!(%{"strict_order" => true})
      first = task!(project, "Pour the base")
      second = task!(project, "Lay the tiles", [c("start", "Keys")])
      {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)

      {:ok, view, _} = show(ctx, project)

      assert text(view, "#board-start-hint-#{second.uuid}") ==
               "tick 1 condition; waiting for: Pour the base"
    end
  end

  test "a parent held open with its subtasks done shows its counter, no line of its own", ctx do
    parent = task!(ctx.project, "Bathroom", [c("finish", "Inspected")])
    child = task!(ctx.project, "Tiles", [], "in_progress")
    {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)
    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(child.uuid), nil)
    assert Projects.get_assignment(parent.uuid).status != "done"

    {:ok, view, _} = show(ctx)

    assert has_element?(view, "#check-counter-#{parent.uuid}", "0/1")
  end

  describe "a project with nothing to hold back" do
    test "has no hint, and the page reads no rows, dependencies or conditions for it", ctx do
      task!(ctx.project, "One")
      task!(ctx.project, "Two")

      statements = QueryCounter.statements(fn -> {:ok, _view, _} = show(ctx) end)

      assert Enum.count(statements, &String.contains?(&1, "phoenix_kit_project_dependencies")) <=
               2

      {:ok, view, _} = show(ctx)
      refute has_element?(view, "[id*=hint]")
    end

    test "a page with no task rows judges nothing", ctx do
      reads =
        QueryCounter.statements(fn -> {:ok, _view, _} = show(ctx) end)
        |> Enum.filter(&String.contains?(&1, "phoenix_kit_project_assignment_checks"))

      assert reads == []
    end

    test "a template is not judged", ctx do
      template = fixture_template()
      task!(template, "Step", [c("start", "Keys")], "waiting")
      {:ok, view, _} = show(ctx, template)
      refute has_element?(view, "[id*=hint]")
    end
  end

  describe "the cost" do
    test "what the hints add to the page's queries does not grow with the rows", ctx do
      # The same rows, with the dependencies, parent groups and link rows, once with
      # conditions and the strict order (the hints are made) and once without
      # (an inactive context): the difference is the hints' own, and is the
      # same for few rows and for many.
      build = fn rows, active? ->
        project = project!(if(active?, do: %{"strict_order" => true}, else: %{}))
        first = task!(project, "Base")

        for n <- 1..rows do
          row =
            task!(
              project,
              "Row #{n}",
              if(active?, do: [c("start", "A"), c("finish", "B")], else: [])
            )

          {:ok, _} = Projects.add_dependency(row.uuid, first.uuid)
        end

        for n <- 1..rows do
          parent =
            task!(project, "Parent #{n}", if(active?, do: [c("finish", "Done?")], else: []))

          child = task!(project, "Child #{n}", if(active?, do: [c("finish", "Child?")], else: []))
          {:ok, _} = Outline.move(Projects.get_assignment(child.uuid), parent.uuid, :last)
          {:ok, _} = Projects.create_subproject(project.uuid, %{"name" => "Kid #{n}"})
        end

        project
      end

      measure = fn project ->
        {_, n} =
          QueryCounter.count(fn ->
            {:ok, _view, _} = live(ctx.conn, "/en/admin/projects/#{project.uuid}")
          end)

        n
      end

      projects = %{
        many_with: build.(6, true),
        many_without: build.(6, false),
        few_with: build.(1, true),
        few_without: build.(1, false)
      }

      n = Map.new(projects, fn {k, p} -> {k, measure.(p)} end)

      assert n.many_with - n.many_without == n.few_with - n.few_without, inspect(n)
    end

    # What a reload of a page with `n` open sub-projects reads, by table.
    defp reload_reads(ctx, flags, n) do
      project = project!(flags)

      links =
        for i <- 1..n do
          {:ok, %{assignment: link, child_project: child}} =
            Projects.create_subproject(project.uuid, %{"name" => "Block #{i}"})

          first = task!(child, "First #{i}", [c("start", "Keys")])
          second = task!(child, "Second #{i}")
          {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)

          # A block of the block, held too: its row says what it waits for.
          {:ok, %{assignment: inner}} =
            Projects.create_subproject(child.uuid, %{"name" => "Inner #{i}"})

          {:ok, _} = Projects.add_dependency(inner.uuid, second.uuid)
          link
        end

      {:ok, view, _} = show(ctx, project)

      for l <- links,
          not MapSet.member?(
            :sys.get_state(view.pid).socket.assigns.expanded_subprojects,
            l.uuid
          ),
          do: render_click(view, "toggle_subproject", %{"uuid" => l.uuid})

      statements =
        QueryCounter.statements(fn ->
          send(view.pid, {:projects, :assignment_updated, %{project_uuid: project.uuid}})
          render(view)
        end)

      # The page did reload its rows.
      assert Enum.any?(statements, &String.contains?(&1, "phoenix_kit_project_assignments"))

      for table <-
            ~w(project_assignment_checks project_dependencies project_modules projects),
          into: %{} do
        {table, Enum.count(statements, &String.contains?(&1, ~s("phoenix_kit_#{table}")))}
      end
    end

    test "open sub-projects do not each add reads of the conditions, the order or the switches",
         ctx do
      assert reload_reads(ctx, %{}, 1) == reload_reads(ctx, %{}, 4)
    end

    test "nor where the strict order acts", ctx do
      flags = %{"strict_order" => true}
      assert reload_reads(ctx, flags, 1) == reload_reads(ctx, flags, 4)
    end
  end

  describe "the hint is the server's answer" do
    # A caption stands exactly where the server refuses: a parent whose open
    # subtask is held by a condition is judged with it, a leaf alone, a link
    # row as the parent's switch says, and what waits on an open row waits.
    for auto? <- [true, false] do
      test "over a mix of rows, with sub-project switch #{if auto?, do: "on", else: "off"}",
           _ctx do
        project = project!(%{"strict_order" => true, "subproject_auto" => unquote(auto?)})

        base = task!(project, "Base")
        plain = task!(project, "Plain")
        keyed = task!(project, "Keyed", [c("start", "Keys")])
        waits = task!(project, "Waits")
        {:ok, _} = Projects.add_dependency(waits.uuid, base.uuid)

        # A parent with no conditions of its own, an open subtask that has one.
        held_parent = task!(project, "Held parent")
        held_child = task!(project, "Held child", [c("finish", "Paid")])
        {:ok, _} = Outline.move(Projects.get_assignment(held_child.uuid), held_parent.uuid, :last)

        # A parent whose open subtask waits on an open row.
        waiting_parent = task!(project, "Waiting parent")
        waiting_child = task!(project, "Waiting child")

        {:ok, _} =
          Outline.move(Projects.get_assignment(waiting_child.uuid), waiting_parent.uuid, :last)

        {:ok, _} = Projects.add_dependency(waiting_child.uuid, base.uuid)

        # A parent whose subtasks are free: nothing holds it.
        free_parent = task!(project, "Free parent")
        free_child = task!(project, "Free child")
        {:ok, _} = Outline.move(Projects.get_assignment(free_child.uuid), free_parent.uuid, :last)

        {:ok, %{assignment: link}} = Projects.create_subproject(project.uuid, %{"name" => "Kid"})
        {:ok, _} = Projects.add_dependency(link.uuid, base.uuid)

        # An ancestor that depends on its own descendant: closed together they
        # do not wait on each other (the server judges the group with the row
        # itself counted as closing), so a leaf below is not held by it.
        elder = task!(project, "Elder")
        heir = task!(project, "Heir")
        {:ok, _} = Outline.move(Projects.get_assignment(heir.uuid), elder.uuid, :last)
        {:ok, _} = Projects.add_dependency(elder.uuid, heir.uuid)

        # A link row that is a row's ancestor's dependency, and one that waits.
        {:ok, %{assignment: link2}} =
          Projects.create_subproject(project.uuid, %{"name" => "Kid 2"})

        {:ok, _} = Projects.add_dependency(waits.uuid, link2.uuid)

        rows = Projects.list_assignments(project.uuid)
        hints = GateHints.build(project, rows, :unrestricted)

        judged = for row <- rows, to <- ~w(in_progress done), do: {row, to}

        for {row, to} <- judged do
          server = Gate.transition_refusals(project.uuid, row, to) != []
          page = hints.rows |> Map.get(row.uuid, %{}) |> Map.has_key?(to)

          assert page == server,
                 "#{(row.task && row.task.title) || "link"} -> #{to}: " <>
                   "page #{inspect(page)}, server #{inspect(server)}"
        end

        # The mix really holds some back and lets some go.
        assert Enum.any?(judged, fn {row, to} ->
                 hints.rows |> Map.get(row.uuid, %{}) |> Map.has_key?(to)
               end)

        assert Map.has_key?(hints.rows, held_parent.uuid)
        refute Map.has_key?(hints.rows, free_parent.uuid)
        refute Map.has_key?(hints.rows, plain.uuid)
        assert Map.has_key?(hints.rows, keyed.uuid)
        assert Map.has_key?(hints.rows, waits.uuid)
        refute Map.has_key?(hints.rows, heir.uuid)
        # Waits on its descendant to start; closed together with it, it does not.
        assert Map.has_key?(hints.rows[elder.uuid], "in_progress")
        refute Map.has_key?(hints.rows[elder.uuid], "done")
      end
    end
  end

  describe "several projects judged at once" do
    test "a page and its open blocks read as each would alone", ctx do
      for flags <- [%{}, %{"strict_order" => true}] do
        project = project!(flags)
        base = task!(project, "Base")

        {:ok, %{assignment: link, child_project: child}} =
          Projects.create_subproject(project.uuid, %{"name" => "Kid"})

        {:ok, _} = Projects.add_dependency(link.uuid, base.uuid)
        keyed = task!(child, "Keyed", [c("start", "Keys"), c("finish", "Paid")])
        free = task!(child, "Free")
        after_free = task!(child, "After free")
        {:ok, _} = Projects.add_dependency(after_free.uuid, free.uuid)

        # A parent held by its subtask's condition, and one waiting to be released.
        parent = task!(child, "Parent")
        below = task!(child, "Below", [c("finish", "Photo")])
        {:ok, _} = Outline.move(Projects.get_assignment(below.uuid), parent.uuid, :last)
        task!(child, "Idle", [], "waiting")

        {:ok, view, _} = show(ctx, project)
        assigns = fn -> :sys.get_state(view.pid).socket.assigns end

        unless MapSet.member?(assigns.().expanded_subprojects, link.uuid),
          do: render_click(view, "toggle_subproject", %{"uuid" => link.uuid})

        # What the write would answer, asked project by project.
        alone =
          for p <- [project, child], into: %{} do
            {p.uuid, GateHints.build(p, Projects.list_assignments(p.uuid), :unrestricted).rows}
          end

        assert assigns.().gate_hints.rows == Map.merge(alone[project.uuid], alone[child.uuid])
        assert Map.has_key?(assigns.().gate_hints.rows, keyed.uuid)
        assert Map.has_key?(assigns.().gate_hints.rows, parent.uuid)
      end
    end
  end

  describe "judging one row" do
    test "only: gives the hints of that row alone", ctx do
      project = project!(%{"strict_order" => true})
      base = task!(project, "Base")
      one = task!(project, "One", [c("start", "Keys")])
      two = task!(project, "Two")
      {:ok, _} = Projects.add_dependency(two.uuid, base.uuid)

      rows = Projects.list_assignments(project.uuid)

      assert %{rows: all} = GateHints.build(project, rows, :unrestricted)
      assert Map.keys(all) |> Enum.sort() == Enum.sort([one.uuid, two.uuid])

      assert %{rows: only} = GateHints.build(project, rows, :unrestricted, only: one.uuid)
      assert Map.keys(only) == [one.uuid]
      assert only[one.uuid]["in_progress"] == all[one.uuid]["in_progress"]
      _ = ctx
    end
  end

  describe "a blocker in another project does not lock the button" do
    # The page hears only its own project: a row of an ancestor closed in the
    # meantime would not reach it, and a button off for it would stay off.
    setup ctx do
      parent = project!(%{"strict_order" => true})
      gate = task!(parent, "Ancestor row")

      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(parent.uuid, %{"name" => "Kid"})

      {:ok, _} = Projects.start_project(child)
      {:ok, _} = Features.set_flags(child, %{"strict_order" => true})
      {:ok, _} = Projects.add_dependency(link.uuid, gate.uuid)
      Map.merge(ctx, %{parent: parent, child: child, gate: gate})
    end

    test "the caption is there, the button is on", ctx do
      inner = task!(ctx.child, "Inner")
      {:ok, view, _} = show(ctx, ctx.child)

      assert text(view, "#board-start-hint-#{inner.uuid}") == "waiting for: Ancestor row"
      assert has_element?(view, "#board-start-#{inner.uuid}")
      refute has_element?(view, "#board-start-#{inner.uuid}[aria-disabled=true]")
      assert has_element?(view, "#board-status-#{inner.uuid}-in_progress")
      refute has_element?(view, "#board-status-#{inner.uuid}-in_progress[aria-disabled]")

      # The server still says no while the ancestor's row is open; the
      # caption stays where it was.
      render_click(view, "set_status", %{"uuid" => inner.uuid, "status" => "in_progress"})
      assert Projects.get_assignment(inner.uuid).status == "todo"
      assert text(view, "#board-start-hint-#{inner.uuid}") == "waiting for: Ancestor row"
    end

    defp window_user!(n) do
      {:ok, user} =
        Auth.register_user(%{
          "email" => "hints-refuse-#{n}-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      user
    end

    # The first account of a database is made Owner (core's
    # `ensure_first_user_is_owner`) and may open every project: one goes
    # first, so the viewer is a plain member.
    defp open_window!(ctx, inner, member_of) do
      _sacrificial_owner = window_user!("owner")
      user = window_user!("member")

      for project <- member_of,
          do: {:ok, _} = Members.add_member(project, user.uuid, role: "member")

      topic = "hints-refuse-#{System.unique_integer([:positive])}"
      PhoenixKitProjects.PubSub.subscribe(topic)

      session = %{
        "project_id" => ctx.child.uuid,
        "id" => inner.uuid,
        "current_user_uuid" => user.uuid,
        "mode" => "emit",
        "pubsub_topic" => topic,
        "frame_ref" => 1,
        "step_intents" => "1"
      }

      {:ok, view, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
      {view, session}
    end

    # The window's Start is run by the page under it, whose answer lands
    # under the window (a dialog is on top of everything). So the window
    # asks the rules first and says the refusal where the click was.
    test "the task window says the refusal in itself and asks the page nothing", ctx do
      inner = task!(ctx.child, "Inner")
      {view, session} = open_window!(ctx, inner, [ctx.child, ctx.parent])

      refute has_element?(view, "#view-step-refusal-#{inner.uuid}")
      refute has_element?(view, "#view-status-#{inner.uuid}-in_progress[aria-disabled=true]")

      render_click(view, "step", %{"step" => "start_task"})

      assert text(view, "#view-step-refusal-#{inner.uuid}") == "Close these first: Ancestor row"
      refute_receive {:projects, :intent, _}, 100
      assert Projects.get_assignment(inner.uuid).status == "todo"

      # Another event of the project reloads the window: the answer stays.
      send(view.pid, {:projects, :project_updated, %{uuid: ctx.child.uuid}})
      assert text(view, "#view-step-refusal-#{inner.uuid}") == "Close these first: Ancestor row"

      # Once nothing holds it, the click goes to the page as before.
      {:ok, _} = Projects.update_assignment_status(ctx.gate, %{"status" => "done"})
      {:ok, view, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
      render_click(view, "step", %{"step" => "start_task"})

      uuid = inner.uuid
      assert_receive {:projects, :intent, %{event: "start_task", uuid: ^uuid}}
      refute has_element?(view, "#view-step-refusal-#{inner.uuid}")
    end

    test "the refusal goes when the task moves, and when a condition is ticked in the window",
         ctx do
      inner = task!(ctx.child, "Inner", [c("finish", "Photo")])
      {view, _session} = open_window!(ctx, inner, [ctx.child, ctx.parent])

      render_click(view, "step", %{"step" => "start_task"})
      assert has_element?(view, "#view-step-refusal-#{inner.uuid}")

      # Moved elsewhere (it is put on hold), the window hears it: the answer
      # was about the status it had.
      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(inner.uuid), %{
          "status" => "waiting"
        })

      refute has_element?(view, "#view-step-refusal-#{inner.uuid}")

      render_click(view, "step", %{"step" => "start_task"})
      assert has_element?(view, "#view-step-refusal-#{inner.uuid}")

      [check] = Checks.list(inner.uuid)
      render_click(view, "tick_check", %{"check_uuid" => check.uuid})
      refute has_element?(view, "#view-step-refusal-#{inner.uuid}")
    end

    test "the task window does not name a step of a project the viewer cannot open", ctx do
      inner = task!(ctx.child, "Inner")
      {view, _session} = open_window!(ctx, inner, [ctx.child])

      render_click(view, "step", %{"step" => "start_task"})

      refusal = text(view, "#view-step-refusal-#{inner.uuid}")
      assert refusal == "Close the previous step outside this project first."
      refute refusal =~ "Ancestor row"
      refute_receive {:projects, :intent, _}, 100
    end

    test "an order of the row's own project as well as the ancestor's: it is off", ctx do
      before_it = task!(ctx.child, "Before it")
      inner = task!(ctx.child, "Inner")
      {:ok, _} = Projects.add_dependency(inner.uuid, before_it.uuid)
      {:ok, view, _} = show(ctx, ctx.child)

      assert has_element?(view, "#board-start-#{inner.uuid}[aria-disabled=true]")
      assert text(view, "#board-start-hint-#{inner.uuid}") =~ "Before it"
      assert text(view, "#board-start-hint-#{inner.uuid}") =~ "Ancestor row"
    end

    test "with a condition of the row's own as well, it is off", ctx do
      inner = task!(ctx.child, "Inner", [c("start", "Keys")])
      {:ok, view, _} = show(ctx, ctx.child)

      assert has_element?(view, "#board-start-#{inner.uuid}[aria-disabled=true]")
      assert text(view, "#board-start-hint-#{inner.uuid}") =~ "tick 1 condition"
    end
  end

  describe "an open page" do
    test "ticking the last condition turns the button on without a new mount", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = show(ctx)
      assert has_element?(view, "#board-start-#{a.uuid}[aria-disabled=true]")

      [keys] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid)

      # The tick tells the project's pages (`:assignment_updated`).
      _ = render(view)
      refute has_element?(view, "#board-start-#{a.uuid}[aria-disabled=true]")
      refute has_element?(view, "#board-start-hint-#{a.uuid}")
    end
  end

  describe "a blocker in a project the viewer cannot open" do
    setup %{conn: conn} do
      parent = project!(%{"strict_order" => true})
      gate = task!(parent, "Secret gate")

      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(parent.uuid, %{"name" => "Kid"})

      {:ok, _} = Projects.start_project(child)
      {:ok, _} = Features.set_flags(child, %{"strict_order" => true})
      inner = task!(child, "Inner")
      {:ok, _} = Projects.add_dependency(link.uuid, gate.uuid)

      {:ok, user} =
        Auth.register_user(%{
          "email" => "hints-kid-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(child, user.uuid, role: "member")

      %{
        child: child,
        inner: inner,
        gate: gate,
        kid_conn:
          put_test_scope(conn, fake_scope(user_uuid: user.uuid, permissions: ["projects"]))
      }
    end

    test "a member of the sub-project only is told there is a step outside, not its name", ctx do
      {:ok, view, _} = live(ctx.kid_conn, "/en/admin/projects/#{ctx.child.uuid}")

      hint = text(view, "#board-start-hint-#{ctx.inner.uuid}")
      assert hint == "waiting for a step outside this project"
      refute render(view) =~ "Secret gate"
    end

    test "someone who may open that project is told its name", ctx do
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.child.uuid}")

      assert text(view, "#board-start-hint-#{ctx.inner.uuid}") == "waiting for: Secret gate"
    end
  end

  describe "the task window" do
    test "its status menu says why a step is off, as the page does", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])

      {:ok, user} =
        Auth.register_user(%{
          "email" => "hints-win-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(ctx.project, user.uuid, role: "member")

      session = %{
        "project_id" => ctx.project.uuid,
        "id" => a.uuid,
        "current_user_uuid" => user.uuid,
        "mode" => "emit",
        "pubsub_topic" => "hints-#{System.unique_integer([:positive])}",
        "frame_ref" => 1,
        "step_intents" => "1"
      }

      {:ok, view, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)

      assert has_element?(view, "#view-status-#{a.uuid}-in_progress[aria-disabled=true]")
      assert text(view, "#view-status-hint-#{a.uuid}-in_progress") == "tick 1 condition"

      tick_all!(a)
      {:ok, view, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
      refute has_element?(view, "#view-status-#{a.uuid}-in_progress[aria-disabled=true]")
      refute has_element?(view, "#view-status-hint-#{a.uuid}-in_progress")
    end

    test "a waiting step the order holds cannot be released there; a condition alone holds no release",
         ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      first = task!(ctx.project, "First")
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, _} = Projects.add_dependency(a.uuid, first.uuid)

      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{status: "waiting"})

      {:ok, user} =
        Auth.register_user(%{
          "email" => "hints-hold-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(ctx.project, user.uuid, role: "member")

      open = fn ->
        {:ok, view, _} =
          live_isolated(ctx.conn, AssignmentViewLive,
            session: %{
              "project_id" => ctx.project.uuid,
              "id" => a.uuid,
              "current_user_uuid" => user.uuid,
              "mode" => "emit",
              "pubsub_topic" => "hints-#{System.unique_integer([:positive])}",
              "frame_ref" => 1,
              "step_intents" => "1"
            }
          )

        view
      end

      view = open.()
      assert has_element?(view, "#view-status-#{a.uuid}-todo[aria-disabled=true]")
      assert text(view, "#view-status-hint-#{a.uuid}-todo") == "waiting for: First"

      {:ok, _} = Projects.complete_assignment(Projects.get_assignment(first.uuid), nil)

      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{status: "waiting"})

      view = open.()
      assert has_element?(view, "#view-status-#{a.uuid}-in_progress[aria-disabled=true]")
      assert has_element?(view, "#view-status-#{a.uuid}-todo")
      refute has_element?(view, "#view-status-#{a.uuid}-todo[aria-disabled=true]")
      refute has_element?(view, "#view-status-hint-#{a.uuid}-todo")
    end
  end

  describe "a press on a held step of the task window" do
    test "is answered in the window, for each step", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      first = task!(ctx.project, "First")
      a = task!(ctx.project, "Measure", [c("finish", "Paid")])
      {:ok, _} = Projects.add_dependency(a.uuid, first.uuid)
      idle!(a)

      {:ok, user} =
        Auth.register_user(%{
          "email" => "hints-press-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(ctx.project, user.uuid, role: "member")
      topic = "hints-press-#{System.unique_integer([:positive])}"
      PhoenixKitProjects.PubSub.subscribe(topic)

      {:ok, view, _} =
        live_isolated(ctx.conn, AssignmentViewLive,
          session: %{
            "project_id" => ctx.project.uuid,
            "id" => a.uuid,
            "current_user_uuid" => user.uuid,
            "mode" => "emit",
            "pubsub_topic" => topic,
            "frame_ref" => 1,
            "step_intents" => "1"
          }
        )

      for status <- ~w(todo in_progress done) do
        item = "#view-status-#{a.uuid}-#{status}"
        assert has_element?(view, "#{item}[aria-disabled=true][aria-describedby]:not([disabled])")
        view |> element(item) |> render_click()
        assert text(view, "#view-step-refusal-#{a.uuid}") =~ "First"
      end

      refute_receive {:projects, :intent, _}, 100
      assert Projects.get_assignment(a.uuid).status == "waiting"
      # The one it has already: nothing to press.
      refute has_element?(view, "#view-status-#{a.uuid}-waiting[phx-click]")
    end

    defp idle!(a) do
      {:ok, a} =
        Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{status: "waiting"})

      a
    end
  end

  describe "the captions" do
    test "a task of a project the viewer cannot open is not named" do
      reasons = [
        %{kind: :order, uuid: "u1", label: "Secret step", project_uuid: "p1"},
        %{kind: :order, uuid: "u2", label: "Visible step", project_uuid: "p2"},
        %{kind: :check, uuid: "c1", title: "Keys", phase: "start", assignment_uuid: "a"}
      ]

      text = GateHints.caption(reasons, %{"p1" => false, "p2" => true})

      assert text ==
               "tick 1 condition; waiting for: Visible step; waiting for a step outside this project"

      refute text =~ "Secret"
    end

    test "many names are cut" do
      reasons =
        for n <- 1..5, do: %{kind: :order, uuid: "u#{n}", label: "Step #{n}", project_uuid: "p"}

      assert GateHints.caption(reasons, %{"p" => true}) ==
               "waiting for: Step 1, Step 2, Step 3 +2"
    end
  end
end
