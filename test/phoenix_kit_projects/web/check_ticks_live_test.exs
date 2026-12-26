defmodule PhoenixKitProjects.Web.CheckTicksLiveTest do
  @moduledoc """
  The ticks on the project page: the counter of a collapsed row, the two
  lists it opens, a tick written for the task the row is (never for a
  condition of another), the rights it asks, and the page unchanged for a
  project with no conditions.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Authz, Checks, Members, Projects}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.ProjectShowLive
  alias PhoenixKitStaff.Schemas.Person

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "ticks-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!",
        "first_name" => "Tina",
        "last_name" => "Ticker"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    {:ok, conn: conn, project: project, user: user}
  end

  defp task!(project, title, checks \\ [], status \\ "todo", extra \\ %{}) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        Map.put(extra, "status", status),
        checks: checks
      )

    a
  end

  defp c(phase, title), do: %{"phase" => phase, "title" => title}

  defp show(ctx, project \\ nil),
    do: live(ctx.conn, "/en/admin/projects/#{(project || ctx.project).uuid}")

  # Open already where the row can be worked and has something to tick.
  defp open(view, a) do
    if has_element?(view, "#checks-#{dom(view, a)}"),
      do: render(view),
      else: toggle(view, a)
  end

  defp toggle(view, a), do: render_click(view, "toggle_checks", %{"uuid" => a.uuid})

  defp tick(view, a, check),
    do: render_click(view, "tick_check", %{"uuid" => a.uuid, "check_uuid" => check.uuid})

  test "the events are in all three tables, and never take the outline prefix" do
    for event <- ~w(tick_check untick_check) do
      assert Map.fetch!(ProjectShowLive.__gated_events__(), event) == :tasks
      assert Map.fetch!(ProjectShowLive.__event_actions__(), event) == :update_status
      assert event in ProjectShowLive.__record_param_events__()
      refute String.starts_with?(event, "outline_")
    end
  end

  test "with the tasks extension switched off a tick is refused and nothing is written", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = show(ctx)
    {:ok, _} = PhoenixKitProjects.Extensions.disable(ctx.project, "tasks")

    html = tick(view, a, keys)

    assert html =~ "turned off"
    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end

  test "with the tasks extension switched off a tick is not taken back either", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)
    {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)
    {:ok, view, _} = show(ctx)
    {:ok, _} = PhoenixKitProjects.Extensions.disable(ctx.project, "tasks")

    html = render_click(view, "untick_check", %{"uuid" => a.uuid, "check_uuid" => keys.uuid})

    assert html =~ "turned off"
    assert [%{checked_at: %DateTime{}}] = Checks.list(a.uuid)
  end

  test "a project with no conditions shows none of it", ctx do
    task!(ctx.project, "Plain")
    {:ok, view, _} = show(ctx)

    refute has_element?(view, "[id^=check-counter-]")
    refute has_element?(view, "[id^=checks-]")
  end

  test "the counter says how many are ticked; the lists open and close with it", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys"), c("finish", "Paid")], "waiting")
    [keys, _] = Checks.list(a.uuid)
    {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)
    {:ok, view, _} = show(ctx)

    assert has_element?(view, "#check-counter-#{dom(view, a)}", "1/2")
    refute has_element?(view, "#checks-#{dom(view, a)}")

    open(view, a)

    assert has_element?(
             view,
             "#checks-#{dom(view, a)}-start #checks-#{dom(view, a)}-row-#{keys.uuid}"
           )

    assert has_element?(view, "#checks-#{dom(view, a)}-finish")
    assert has_element?(view, "#checks-#{dom(view, a)}-tick-#{keys.uuid}[aria-checked=true]")
    assert has_element?(view, "#checks-#{dom(view, a)}-who-#{keys.uuid}", "Tina Ticker")

    toggle(view, a)
    refute has_element?(view, "#checks-#{dom(view, a)}")
  end

  test "a template's row shows its list with no tick to press; a forged tick writes nothing",
       ctx do
    template = fixture_template()

    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        template.uuid,
        %{"title" => "Step", "ad_hoc" => true},
        %{},
        checks: [c("start", "Keys")]
      )

    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = show(ctx, template)
    # Nothing ticks here: the count, not "0 of n" as progress.
    assert has_element?(view, "#check-counter-#{dom(view, a)}", "conditions: 1")
    refute has_element?(view, "#check-counter-#{dom(view, a)}", "0/1")
    open(view, a)

    assert has_element?(view, "#checks-#{dom(view, a)}-tick-#{keys.uuid}[disabled]")
    html = tick(view, a, keys)
    assert html =~ "not ticked"
    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end

  test "a tick is written for the row, with who ticked; the twin takes it back", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = show(ctx)
    open(view, a)

    tick(view, a, keys)
    assert [%{checked_at: %DateTime{}, checked_by_uuid: by}] = Checks.list(a.uuid)
    assert by == ctx.user.uuid
    assert has_element?(view, "#checks-#{dom(view, a)}-tick-#{keys.uuid}[aria-checked=true]")
    assert has_element?(view, "#check-counter-#{dom(view, a)}", "1/1")

    render_click(view, "untick_check", %{"uuid" => a.uuid, "check_uuid" => keys.uuid})
    assert [%{checked_at: nil, checked_by_uuid: nil}] = Checks.list(a.uuid)
    assert has_element?(view, "#checks-#{dom(view, a)}-tick-#{keys.uuid}[aria-checked=false]")
  end

  test "a tick written elsewhere reaches an open page", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)
    {:ok, view, _} = show(ctx)
    open(view, a)

    {:ok, _} = Checks.tick(keys.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#checks-#{dom(view, a)}-tick-#{keys.uuid}[aria-checked=true]")
  end

  test "a condition of another task is refused with no write", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    b = task!(ctx.project, "Other", [c("start", "Plan")])
    [theirs] = Checks.list(b.uuid)
    {:ok, view, _} = show(ctx)

    html = tick(view, a, theirs)

    assert html =~ "changed since this page was opened"
    assert [%{checked_at: nil}] = Checks.list(b.uuid)
  end

  test "a condition of a task of another project is refused with no write", ctx do
    elsewhere = fixture_project()
    foreign = task!(elsewhere, "Foreign", [c("start", "Secret")])
    [theirs] = Checks.list(foreign.uuid)
    mine = task!(ctx.project, "Mine", [c("start", "Keys")])
    {:ok, view, _} = show(ctx)

    # Neither as that row, nor as one of this project's.
    tick(view, foreign, theirs)
    tick(view, mine, theirs)

    assert [%{checked_at: nil}] = Checks.list(foreign.uuid)
  end

  test "a condition that is not a uuid is refused, the page stays", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    {:ok, view, _} = show(ctx)

    html = render_click(view, "tick_check", %{"uuid" => a.uuid, "check_uuid" => "nonsense"})

    assert html =~ "changed since this page was opened"
    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end

  test "a done task's conditions are shown, not pressed; a forged tick is refused", ctx do
    a = task!(ctx.project, "Measure", [c("finish", "Paid")])
    [paid] = Checks.list(a.uuid)
    {:ok, _} = Checks.tick(paid.uuid, assignment_uuid: a.uuid, actor_uuid: ctx.user.uuid)

    {:ok, _} =
      Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{"status" => "done"})

    {:ok, view, _} = show(ctx)
    open(view, a)

    assert has_element?(view, "#checks-#{dom(view, a)}-tick-#{paid.uuid}[disabled]")

    html = render_click(view, "untick_check", %{"uuid" => a.uuid, "check_uuid" => paid.uuid})
    assert html =~ "can no longer be changed"
    assert [%{checked_at: %DateTime{}}] = Checks.list(a.uuid)
  end

  test "someone with no right to move the task sees the ticks and cannot press them", ctx do
    a = task!(ctx.project, "Measure", [c("start", "Keys")])
    [keys] = Checks.list(a.uuid)

    {:ok, viewer} =
      Auth.register_user(%{
        "email" => "ticks-viewer-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    {:ok, _} = Members.add_member(ctx.project, viewer.uuid, role: "viewer")
    {:ok, _} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

    conn =
      put_test_scope(ctx.conn, fake_scope(user_uuid: viewer.uuid, permissions: ["projects"]))

    {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.project.uuid}")
    open(view, a)

    assert has_element?(view, "#checks-#{dom(view, a)}-tick-#{keys.uuid}[disabled]")

    html = tick(view, a, keys)
    assert html =~ "permission"
    assert [%{checked_at: nil}] = Checks.list(a.uuid)
  end

  describe "a task of an expanded sub-project" do
    setup ctx do
      {:ok, %{child_project: child, assignment: link}} =
        Projects.create_subproject(ctx.project.uuid, %{"name" => "Kid"})

      {:ok, _} = Projects.start_project(child)
      inner = task!(child, "Inner", [c("start", "Keys")])
      %{child: child, link: link, inner: inner, keys: hd(Checks.list(inner.uuid))}
    end

    test "is ticked from the parent's page by someone who may in the sub-project", ctx do
      {:ok, view, _} = show(ctx)
      render_click(view, "toggle_subproject", %{"uuid" => ctx.link.uuid})
      open(view, ctx.inner)

      assert has_element?(view, "#checks-#{dom(view, ctx.inner)}-tick-#{ctx.keys.uuid}")
      tick(view, ctx.inner, ctx.keys)

      assert [%{checked_at: %DateTime{}}] = Checks.list(ctx.inner.uuid)
    end

    test "is not ticked by someone with a right here and none in the sub-project", ctx do
      {:ok, member} =
        Auth.register_user(%{
          "email" => "ticks-parent-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(ctx.project, member.uuid, role: "manager")

      conn =
        put_test_scope(ctx.conn, fake_scope(user_uuid: member.uuid, permissions: ["projects"]))

      {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.project.uuid}")
      render_click(view, "toggle_subproject", %{"uuid" => ctx.link.uuid})

      html = tick(view, ctx.inner, ctx.keys)

      assert html =~ "permission"
      assert [%{checked_at: nil}] = Checks.list(ctx.inner.uuid)
    end

    test "is not offered to someone with a right in the sub-project and none on this page",
         ctx do
      {:ok, member} =
        Auth.register_user(%{
          "email" => "ticks-kid-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      {:ok, _} = Members.add_member(ctx.project, member.uuid, role: "viewer")
      {:ok, _} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})
      {:ok, _} = Members.add_member(ctx.child, member.uuid, role: "manager")

      conn =
        put_test_scope(ctx.conn, fake_scope(user_uuid: member.uuid, permissions: ["projects"]))

      {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.project.uuid}")
      render_click(view, "toggle_subproject", %{"uuid" => ctx.link.uuid})
      open(view, ctx.inner)

      # The button is not live where the click would be refused.
      assert has_element?(view, "#checks-#{dom(view, ctx.inner)}-tick-#{ctx.keys.uuid}[disabled]")

      html = tick(view, ctx.inner, ctx.keys)
      assert html =~ "permission"
      assert [%{checked_at: nil}] = Checks.list(ctx.inner.uuid)
    end
  end

  describe "who may tick when the project's floor is closed to the viewer" do
    setup ctx do
      {:ok, viewer} =
        Auth.register_user(%{
          "email" => "ticks-floor-#{System.unique_integer([:positive])}@example.com",
          "password" => "ValidPassword123!"
        })

      person = Repo.insert!(%Person{user_uuid: viewer.uuid, status: "active", name: "Vera"})
      {:ok, _} = Members.add_member(ctx.project, viewer.uuid, role: "viewer")
      {:ok, _} = Authz.set_overrides(ctx.project, %{"update_status" => "managers"})

      conn =
        put_test_scope(ctx.conn, fake_scope(user_uuid: viewer.uuid, permissions: ["projects"]))

      %{viewer_conn: conn, person: person, viewer_user_uuid: viewer.uuid}
    end

    test "only the rows the viewer is an assignee of can be ticked", ctx do
      mine =
        task!(ctx.project, "Mine", [c("start", "Keys")], "todo", %{
          "assigned_person_uuid" => ctx.person.uuid
        })

      theirs = task!(ctx.project, "Theirs", [c("start", "Plans")])

      {:ok, view, _} = live(ctx.viewer_conn, "/en/admin/projects/#{ctx.project.uuid}")
      open(view, mine)
      open(view, theirs)

      [my_check] = Checks.list(mine.uuid)
      [their_check] = Checks.list(theirs.uuid)

      refute has_element?(view, "#checks-#{dom(view, mine)}-tick-#{my_check.uuid}[disabled]")
      assert has_element?(view, "#checks-#{dom(view, theirs)}-tick-#{their_check.uuid}[disabled]")

      tick(view, mine, my_check)
      assert [%{checked_at: %DateTime{}}] = Checks.list(mine.uuid)
    end

    test "what conditions add to the page's queries does not grow with the rows", ctx do
      # Every query of the page load, counted; the same rows without
      # conditions are the baseline, so what the page does for a row on its
      # own is out of the difference. All the projects are built before the
      # first is measured. Once with rows nobody is assigned to, once with a
      # person on each: the viewer may not tick those (the floor is closed),
      # so the page asks whose they are — for all rows together, not one by one.
      build = fn rows, checks, assigned? ->
        project = fixture_project(%{"start_mode" => "immediate"})
        {:ok, _} = Projects.start_project(project)
        {:ok, _} = Members.add_member(project, ctx.viewer_user_uuid, role: "viewer")
        {:ok, _} = Authz.set_overrides(project, %{"update_status" => "managers"})

        for n <- 1..rows do
          extra =
            if assigned? do
              {:ok, user} =
                Auth.register_user(%{
                  "email" => "ticks-row-#{System.unique_integer([:positive])}@example.com",
                  "password" => "ValidPassword123!"
                })

              person =
                Repo.insert!(%Person{user_uuid: user.uuid, status: "active", name: "Person #{n}"})

              %{"assignees" => [{"person", person.uuid}]}
            else
              %{}
            end

          task!(
            project,
            "Row #{n}",
            if(checks, do: [c("start", "A"), c("finish", "B")], else: []),
            "todo",
            extra
          )
        end

        project
      end

      measure = fn project ->
        {_, n} =
          PhoenixKitProjects.QueryCounter.count(fn ->
            {:ok, _view, _} = live(ctx.viewer_conn, "/en/admin/projects/#{project.uuid}")
          end)

        n
      end

      for assigned? <- [false, true] do
        projects = %{
          many_with: build.(6, true, assigned?),
          many_without: build.(6, false, assigned?),
          one_with: build.(1, true, assigned?),
          one_without: build.(1, false, assigned?)
        }

        n = Map.new(projects, fn {k, p} -> {k, measure.(p)} end)

        assert n.many_with - n.many_without == n.one_with - n.one_without,
               "assigned rows: #{assigned?}, #{inspect(n)}"
      end
    end
  end

  test "a page with no task rows does not read the conditions table", ctx do
    empty = fixture_project()

    reads =
      PhoenixKitProjects.QueryCounter.statements(fn -> {:ok, _view, _} = show(ctx, empty) end)
      |> Enum.filter(&String.contains?(&1, "phoenix_kit_project_assignment_checks"))

    assert reads == []
  end

  test "the page reads every row's conditions in one query however many rows", ctx do
    reads = fn project ->
      project
      |> then(fn p ->
        PhoenixKitProjects.QueryCounter.statements(fn -> {:ok, _view, _} = show(ctx, p) end)
      end)
      |> Enum.count(&String.contains?(&1, "phoenix_kit_project_assignment_checks"))
    end

    few = fixture_project()
    task!(few, "One", [c("start", "A")])
    many = fixture_project()
    for n <- 1..5, do: task!(many, "Row #{n}", [c("finish", "X#{n}")])

    # The page loads twice (the static render, then the connected one).
    assert reads.(many) == reads.(few)
  end
end
