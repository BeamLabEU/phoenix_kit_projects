defmodule PhoenixKitProjects.Web.CheckFormTest do
  @moduledoc """
  The «Conditions» section of the task's form: two lists held until Save, a
  tick written at once, the refusals of the list said by name, the list of a
  done task read-only; and a new task's list — a library pick's defaults, the
  final list sent with every way of adding one, none given back after being
  removed.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Checks, Features, Members, Projects}
  alias PhoenixKitProjects.Web.CheckDraft

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "check-form-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    {:ok, conn: conn, project: project, user: user}
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp task!(project, title, checks) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        %{"status" => "todo"},
        checks: checks
      )

    a
  end

  defp edit(ctx, a, project \\ nil),
    do:
      live(
        ctx.conn,
        "/en/admin/projects/#{(project || ctx.project).uuid}/assignments/#{a.uuid}/edit"
      )

  defp new_form(ctx), do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/new")

  defp add(view, dom, phase, title),
    do: view |> element("#check-add-form-#{dom}-#{phase}") |> render_submit(%{"title" => title})

  defp titles(a), do: Enum.map(Checks.list(a.uuid), &{&1.phase, &1.title})

  defp save(view, params \\ %{}),
    do: view |> form("#assignment-form", assignment: params) |> render_submit()

  describe "the draft helpers" do
    test "add goes to the end of its phase; a blank one is nothing; the limit is said" do
      {:ok, d} = CheckDraft.handle("check_add", %{"phase" => "start", "title" => " Keys "}, [])
      {:ok, d} = CheckDraft.handle("check_add", %{"phase" => "finish", "title" => "Paid"}, d)
      assert [%{title: "Keys"}, %{title: "Paid"}] = d
      assert {:ok, ^d} = CheckDraft.handle("check_add", %{"phase" => "start", "title" => "  "}, d)

      full =
        for n <- 1..Checks.limit(),
            do: hd(CheckDraft.from_defaults([%{"phase" => "start", "title" => "T#{n}"}]))

      assert {:error, msg} =
               CheckDraft.handle("check_add", %{"phase" => "start", "title" => "x"}, full)

      assert msg =~ "at most"
    end

    test "a title that is not text is ignored, not a crash" do
      {:ok, d} = CheckDraft.handle("check_add", %{"phase" => "start", "title" => "Keys"}, [])

      for bad <- [%{"a" => "b"}, ["x"], 5, nil] do
        assert {:ok, ^d} =
                 CheckDraft.handle("check_add", %{"phase" => "start", "title" => bad}, d)
      end

      for bad <- [%{"a" => "b"}, ["x"], 5, nil] do
        assert {:ok, ^d} =
                 CheckDraft.handle("check_titles", %{"titles" => %{hd(d).key => bad}}, d)
      end
    end

    test "a stored condition is tickable only in the list it is stored in" do
      stored = %{uuid: "u1", phase: "start", title: "A", checked_at: nil}

      [e] =
        CheckDraft.from_checks([
          Map.merge(stored, %{
            checked_by_uuid: nil,
            checked_by_key_uuid: nil,
            checked_by_system: false,
            mode: "manual",
            check_key: nil,
            params: %{},
            system_hint: nil
          })
        ])

      assert CheckDraft.tickable?(e)
      {:ok, [moved]} = CheckDraft.handle("check_move", %{"key" => e.key, "to" => "finish"}, [e])
      refute CheckDraft.tickable?(moved)
      {:ok, [back]} = CheckDraft.handle("check_move", %{"key" => e.key, "to" => "start"}, [moved])
      assert CheckDraft.tickable?(back)

      [new] = CheckDraft.from_defaults([%{"phase" => "start", "title" => "N"}])
      refute CheckDraft.tickable?(new)
    end

    test "up and down stay within the phase; the other list drops the tick" do
      d =
        CheckDraft.from_defaults([
          %{"phase" => "start", "title" => "A"},
          %{"phase" => "finish", "title" => "X"},
          %{"phase" => "start", "title" => "B"}
        ])

      [a, _x, b] = d
      {:ok, d2} = CheckDraft.handle("check_move", %{"key" => b.key, "to" => "up"}, d)
      assert ["B", "A"] == for(e <- d2, e.phase == "start", do: e.title)
      assert {:ok, ^d2} = CheckDraft.handle("check_move", %{"key" => b.key, "to" => "up"}, d2)

      {:ok, d3} = CheckDraft.handle("check_move", %{"key" => a.key, "to" => "finish"}, d)
      assert ["X", "A"] == for(e <- d3, e.phase == "finish", do: e.title)

      ticked = [%{hd(d) | uuid: "u1", checked_at: DateTime.utc_now(), checked_by_uuid: "p"}]

      {:ok, [moved]} =
        CheckDraft.handle("check_move", %{"key" => hd(d).key, "to" => "finish"}, ticked)

      assert moved.checked_at == nil and moved.uuid == "u1"
    end
  end

  describe "editing a task" do
    test "the section shows both lists, their add fields; a task with none shows empty ones",
         ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys"), c("finish", "Paid")])
      {:ok, view, _} = edit(ctx, a)

      assert has_element?(view, "#checks-section-#{a.uuid}")
      assert has_element?(view, "#check-lists-#{a.uuid}-start input[value=Keys]")
      assert has_element?(view, "#check-lists-#{a.uuid}-finish input[value=Paid]")
      assert has_element?(view, "[id^=check-add-#{a.uuid}-start-]")
      assert has_element?(view, "[id^=check-add-#{a.uuid}-finish-]")
    end

    test "a typed title goes to the server as it is typed: no debounce to lose it on a touch screen",
         ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = edit(ctx, a)

      assert has_element?(view, "[id^=check-title-#{a.uuid}-]")
      refute has_element?(view, "[id^=check-title-#{a.uuid}-][phx-debounce]")
    end

    test "an add is held until Save: nothing is written before; Save writes it", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = edit(ctx, a)

      add(view, a.uuid, "finish", "Paid")
      assert titles(a) == [{"start", "Keys"}]
      assert has_element?(view, "#check-lists-#{a.uuid}-finish input[value=Paid]")

      save(view)
      assert titles(a) == [{"start", "Keys"}, {"finish", "Paid"}]
    end

    test "a rename, a removal and a move are held and written by Save", ctx do
      a =
        task!(ctx.project, "Measure", [
          c("start", "Keys"),
          c("start", "Plan"),
          c("finish", "Paid")
        ])

      [keys, plan, paid] = Checks.list(a.uuid)
      {:ok, view, _} = edit(ctx, a)

      view
      |> element("#checks-titles-#{a.uuid}")
      |> render_change(%{"titles" => %{keys.uuid => "Keys back"}})

      render_click(view, "check_remove", %{"key" => plan.uuid})
      render_click(view, "check_move", %{"key" => paid.uuid, "to" => "start"})
      assert titles(a) == [{"start", "Keys"}, {"start", "Plan"}, {"finish", "Paid"}]

      save(view)
      assert titles(a) == [{"start", "Keys back"}, {"start", "Paid"}]
    end

    test "Save with nothing touched leaves the list and its ticks as they are", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)
      {:ok, view, _} = edit(ctx, a)

      save(view, %{priority: "high"})
      assert [%{uuid: uuid, checked_at: %DateTime{}}] = Checks.list(a.uuid)
      assert uuid == keys.uuid
    end

    test "a condition added elsewhere while the form was open survives its Save", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = edit(ctx, a)

      {:ok, _} =
        Projects.update_assignment_form(Projects.get_assignment(a.uuid), %{},
          checks: [
            %{"uuid" => hd(Checks.list(a.uuid)).uuid, "phase" => "start", "title" => "Keys"},
            c("finish", "Elsewhere")
          ]
        )

      save(view)
      assert {"finish", "Elsewhere"} in titles(a)
    end

    test "a tick is written at once, with who; the unsaved edits stay; the twin takes it back",
         ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, view, _} = edit(ctx, a)
      add(view, a.uuid, "finish", "Unsaved")

      render_click(view, "tick_check", %{"check_uuid" => keys.uuid})

      assert [%{checked_by_uuid: by}] = Checks.list(a.uuid)
      assert by == ctx.user.uuid
      assert has_element?(view, "#checks-section-#{a.uuid}-tick-#{keys.uuid}[aria-checked=true]")
      assert has_element?(view, "#check-lists-#{a.uuid}-finish input[value=Unsaved]")

      render_click(view, "untick_check", %{"check_uuid" => keys.uuid})
      assert [%{checked_at: nil}] = Checks.list(a.uuid)
      assert has_element?(view, "#checks-section-#{a.uuid}-tick-#{keys.uuid}[aria-checked=false]")
    end

    test "a condition moved to the other list in the form cannot be ticked until saved", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, view, _} = edit(ctx, a)
      tick = "#checks-section-#{a.uuid}-tick-#{keys.uuid}"

      assert has_element?(view, tick)
      refute has_element?(view, "#check-save-to-tick-#{a.uuid}-#{keys.uuid}")

      render_click(view, "check_move", %{"key" => keys.uuid, "to" => "finish"})

      refute has_element?(view, tick)
      assert has_element?(view, "#check-save-to-tick-#{a.uuid}-#{keys.uuid}")

      # A forged tick lands nowhere either.
      render_click(view, "tick_check", %{"check_uuid" => keys.uuid})
      assert [%{checked_at: nil}] = Checks.list(a.uuid)

      render_click(view, "check_move", %{"key" => keys.uuid, "to" => "start"})
      assert has_element?(view, tick)
      refute has_element?(view, "#check-save-to-tick-#{a.uuid}-#{keys.uuid}")
    end

    test "an add event whose title is not text changes nothing", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = edit(ctx, a)

      render_click(view, "check_add", %{"phase" => "start", "title" => %{"a" => "b"}})

      assert has_element?(view, "#check-row-#{a.uuid}-#{hd(Checks.list(a.uuid)).uuid}")
      assert has_element?(view, "#check-add-form-#{a.uuid}-start")
    end

    test "who ticked and when is shown to someone who cannot tick", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)

      {:ok, other} =
        Auth.register_user(%{
          "email" => "check-form-who-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(ctx.project, other.uuid, role: "member")

      {:ok, _} =
        PhoenixKitProjects.Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

      conn =
        put_test_scope(ctx.conn, fake_scope(user_uuid: other.uuid, permissions: ["projects"]))

      {:ok, view, _} =
        live(conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}/edit")

      refute has_element?(view, "#checks-section-#{a.uuid}-tick-#{keys.uuid}")
      assert has_element?(view, "#check-who-#{a.uuid}-#{keys.uuid}")
    end

    test "a tick on a condition the form never showed is refused, nothing written", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      other = task!(ctx.project, "Other", [c("start", "Plan")])
      [theirs] = Checks.list(other.uuid)
      {:ok, view, _} = edit(ctx, a)

      render_click(view, "tick_check", %{"check_uuid" => theirs.uuid})
      assert [%{checked_at: nil}] = Checks.list(other.uuid)
    end

    test "a tick is refused once the tasks extension is switched off", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, view, _} = edit(ctx, a)

      {:ok, _} = PhoenixKitProjects.Extensions.disable(ctx.project, "tasks")
      render_click(view, "tick_check", %{"check_uuid" => keys.uuid})

      assert [%{checked_at: nil}] = Checks.list(a.uuid)
    end

    test "someone who may not move the task cannot tick, though they see the list", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)

      {:ok, other} =
        Auth.register_user(%{
          "email" => "check-form-no-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(ctx.project, other.uuid, role: "member")

      {:ok, _} =
        PhoenixKitProjects.Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

      conn =
        put_test_scope(ctx.conn, fake_scope(user_uuid: other.uuid, permissions: ["projects"]))

      {:ok, view, _} =
        live(conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}/edit")

      assert has_element?(view, "#checks-section-#{a.uuid}")
      assert has_element?(view, "#check-row-#{a.uuid}-#{keys.uuid}")
      refute has_element?(view, "#checks-section-#{a.uuid}-tick-#{keys.uuid}")
      render_click(view, "tick_check", %{"check_uuid" => keys.uuid})
      assert [%{checked_at: nil}] = Checks.list(a.uuid)
    end

    test "the list of a done task is read, not edited; a forged event changes nothing", ctx do
      a = task!(ctx.project, "Measure", [c("finish", "Paid")])
      [paid] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(paid.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)

      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{"status" => "done"})

      {:ok, view, _} = edit(ctx, a)

      assert has_element?(view, "#checks-closed-#{a.uuid}")
      assert has_element?(view, "#checks-read-#{a.uuid}-row-#{paid.uuid}")
      refute has_element?(view, "[id^=check-add-form-]")

      render_click(view, "check_remove", %{"key" => paid.uuid})
      save(view)
      assert titles(a) == [{"finish", "Paid"}]
    end

    test "a list that is refused says why by name and writes nothing at all", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      {:ok, view, _} = edit(ctx, a)
      add(view, a.uuid, "finish", "Paid")

      # The task is done elsewhere meanwhile: the list is refused as a whole.
      [keys] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)

      {:ok, _} =
        Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{"status" => "done"})

      html = save(view, %{priority: "high"})

      assert html =~ "can no longer be changed"
      refute html =~ "Could not save. Try again."
      assert titles(a) == [{"start", "Keys"}]
      assert Projects.get_assignment(a.uuid).priority == "normal"
    end

    test "closing a task whose conditions are all ticked: the Save goes through with its list",
         ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys"), c("finish", "Paid")])

      for x <- Checks.list(a.uuid),
          do: {:ok, _} = Checks.tick(x.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)

      {:ok, view, _} = edit(ctx, a)
      view |> form("#assignment-form", assignment: %{status: "done"}) |> render_submit()

      assert Projects.get_assignment(a.uuid).status == "done"
      assert titles(a) == [{"start", "Keys"}, {"finish", "Paid"}]
    end

    test "Done while a condition is unticked: said by name, nothing is written", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys"), c("finish", "Paid")])
      {:ok, view, _} = edit(ctx, a)

      view |> form("#assignment-form", assignment: %{status: "done"}) |> render_submit()

      assert has_element?(view, "#assignment-status-error", "Tick the conditions first")
      assert has_element?(view, "#assignment-status-error", "Keys")
      assert Projects.get_assignment(a.uuid).status == "todo"
      assert titles(a) == [{"start", "Keys"}, {"finish", "Paid"}]
    end

    test "a changed list and Done in one save: refused whole, said as that", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)
      {:ok, view, _} = edit(ctx, a)
      add(view, a.uuid, "finish", "Paid")

      html = save(view, %{status: "done"})

      assert html =~ "Save the changed conditions first"
      refute html =~ "Could not save. Try again."
      assert Projects.get_assignment(a.uuid).status == "todo"
      assert titles(a) == [{"start", "Keys"}]
    end

    test "a blank text is refused with its reason, nothing is written", ctx do
      a = task!(ctx.project, "Measure", [c("start", "Keys")])
      [keys] = Checks.list(a.uuid)
      {:ok, view, _} = edit(ctx, a)

      view
      |> element("#checks-titles-#{a.uuid}")
      |> render_change(%{"titles" => %{keys.uuid => "  "}})

      html = save(view, %{priority: "high"})

      assert html =~ "every condition needs a phase and a text"
      assert titles(a) == [{"start", "Keys"}]
    end

    test "in a template the list is edited with no ticks", ctx do
      template = fixture_template()

      {:ok, %{assignment: a}} =
        Projects.create_task_with_assignment(
          template.uuid,
          %{"title" => "Step", "ad_hoc" => true},
          %{},
          checks: [c("start", "Keys")]
        )

      {:ok, view, _} = edit(ctx, a, template)

      assert has_element?(view, "#checks-section-#{a.uuid}")
      refute has_element?(view, "[id^=checks-section-][id*=-tick-]")
      add(view, a.uuid, "finish", "Paid")
      save(view)
      assert {"finish", "Paid"} in titles(a)
    end
  end

  describe "a new task" do
    test "a library pick's defaults are in the list; the list that is sent is what is saved",
         ctx do
      {:ok, lib} =
        Projects.create_task(%{
          "title" => "Lib #{System.unique_integer([:positive])}",
          "checks" => [c("start", "Keys"), c("finish", "Paid")]
        })

      {:ok, view, _} = new_form(ctx)
      _ = view |> element("button[phx-value-tab='existing']") |> render_click()
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})

      assert has_element?(view, "[id^=check-lists-new][id$=-start] input[value=Keys]")

      # One default removed, one added by hand.
      render_click(view, "check_remove", %{"key" => "d1"})
      add(view, dom(view), "start", "Plan")

      view
      |> form("#assignment-form", assignment: %{status: "todo"}, task_mode: "existing")
      |> render_submit()

      made = Enum.find(Projects.list_assignments(ctx.project.uuid), &(&1.task_uuid == lib.uuid))
      assert titles(made) == [{"start", "Keys"}, {"start", "Plan"}]
    end

    test "a library pick whose defaults were all removed gets none back", ctx do
      {:ok, lib} =
        Projects.create_task(%{
          "title" => "Lib #{System.unique_integer([:positive])}",
          "checks" => [c("start", "Keys")]
        })

      {:ok, view, _} = new_form(ctx)
      _ = view |> element("button[phx-value-tab='existing']") |> render_click()
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})
      render_click(view, "check_remove", %{"key" => "d0"})

      view
      |> form("#assignment-form", assignment: %{status: "todo"}, task_mode: "existing")
      |> render_submit()

      made = Enum.find(Projects.list_assignments(ctx.project.uuid), &(&1.task_uuid == lib.uuid))
      assert Checks.list(made.uuid) == []
    end

    test "a task made new carries the typed list, and a library entry made with it too", ctx do
      {:ok, view, _} = new_form(ctx)
      add(view, dom(view), "start", "Keys")
      add(view, dom(view), "finish", "Paid")

      view
      |> form("#assignment-form",
        assignment: %{status: "todo"},
        task_mode: "new",
        task: %{title: "Typed"}
      )
      |> render_submit()

      [made] = Projects.list_assignments(ctx.project.uuid)
      assert titles(made) == [{"start", "Keys"}, {"finish", "Paid"}]
    end

    test "made done with the list unticked: refused, said, no task made, the form stays", ctx do
      {:ok, view, _} = new_form(ctx)
      add(view, dom(view), "start", "Keys")

      html =
        view
        |> form("#assignment-form",
          assignment: %{status: "done"},
          task_mode: "new",
          task: %{title: "Refused"}
        )
        |> render_submit()

      assert html =~ "Tick the conditions first"
      assert Projects.list_assignments(ctx.project.uuid) == []
      assert has_element?(view, "#assignment-form")
    end

    test "the twin: made todo with the same list, it is made", ctx do
      {:ok, view, _} = new_form(ctx)
      add(view, dom(view), "start", "Keys")

      view
      |> form("#assignment-form",
        assignment: %{status: "todo"},
        task_mode: "new",
        task: %{title: "Fine"}
      )
      |> render_submit()

      assert [_] = Projects.list_assignments(ctx.project.uuid)
    end

    test "a single library pick made done with its defaults unticked is refused, nothing made",
         ctx do
      {:ok, lib} =
        Projects.create_task(%{
          "title" => "Lib #{System.unique_integer([:positive])}",
          "checks" => [c("start", "Keys")]
        })

      {:ok, view, _} = new_form(ctx)
      _ = view |> element("button[phx-value-tab='existing']") |> render_click()
      render_click(view, "library_toggle", %{"uuid" => lib.uuid})

      html =
        view
        |> form("#assignment-form", assignment: %{status: "done"}, task_mode: "existing")
        |> render_submit()

      assert html =~ "Tick the conditions first"
      assert Projects.list_assignments(ctx.project.uuid) == []
    end

    test "under the strict order the typed list is still saved", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"strict_order" => true})
      {:ok, view, _} = new_form(ctx)
      add(view, dom(view), "start", "Keys")

      view
      |> form("#assignment-form",
        assignment: %{status: "todo"},
        task_mode: "new",
        task: %{title: "Strict"}
      )
      |> render_submit()

      [made] = Projects.list_assignments(ctx.project.uuid)
      assert titles(made) == [{"start", "Keys"}]
    end

    test "several library tasks at once: no list to edit, each brings its own", ctx do
      {:ok, one} =
        Projects.create_task(%{
          "title" => "One #{System.unique_integer([:positive])}",
          "checks" => [c("start", "A")]
        })

      {:ok, two} =
        Projects.create_task(%{
          "title" => "Two #{System.unique_integer([:positive])}",
          "checks" => [c("finish", "B")]
        })

      {:ok, view, _} = new_form(ctx)
      _ = view |> element("button[phx-value-tab='existing']") |> render_click()
      render_click(view, "library_toggle", %{"uuid" => one.uuid})
      render_click(view, "library_toggle", %{"uuid" => two.uuid})

      refute has_element?(view, "[id^=checks-section-]")

      view
      |> form("#assignment-form", assignment: %{status: "todo"}, task_mode: "existing")
      |> render_submit()

      rows = Projects.list_assignments(ctx.project.uuid)
      assert Enum.sort(Enum.flat_map(rows, &titles/1)) == [{"finish", "B"}, {"start", "A"}]
    end

    test "after Add & next the list starts empty again", ctx do
      {:ok, view, _} = new_form(ctx)
      add(view, dom(view), "start", "Keys")

      view
      |> form("#assignment-form",
        assignment: %{status: "todo"},
        task_mode: "new",
        task: %{title: "First"}
      )
      |> render_submit(%{"then" => "next"})

      refute has_element?(view, "[id^=check-title-]")
    end
  end

  defp dom(view) do
    [_, dom] = Regex.run(~r/id="checks-section-([^"]+)"/, render(view))
    dom
  end
end
