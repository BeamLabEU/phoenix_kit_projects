defmodule PhoenixKitProjects.Web.MyStepsTest do
  @moduledoc """
  "My steps" on My Projects: the viewer's open steps in the projects the
  page lists and the blocks inside them, in the order they are worked, each
  leading to its place; never from a project the page would not open.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Members, MySteps, Projects, QueryCounter}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.PopupHostLive

  defp plain(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, permissions: [], roles: []))

  defp page(ctx, conn, query \\ "") do
    {:ok, view, _} = live(plain(conn, ctx.user), "/en/dashboard/projects" <> query)
    view
  end

  # Beside the open project the page has its bell.
  defp opened(view), do: Enum.filter(live_children(view), &(&1.module == PopupHostLive))

  defp row(a), do: "#my-step-#{a.uuid}"
  defp shows?(view, a), do: has_element?(view, "#my-steps #{row(a)}")

  defp steps(user), do: MySteps.list(user.uuid, listed(user))
  defp listed(user), do: for({p, _role} <- Members.listed_projects(user.uuid), do: p)
  defp uuids(steps), do: Enum.map(steps, & &1.assignment.uuid)

  # A started project of the worker's, by membership alone.
  defp seated!(ctx, attrs \\ %{}) do
    project = fixture_project(Map.merge(%{"start_mode" => "immediate"}, attrs))
    {:ok, _} = Members.add_member(project, ctx.user.uuid, role: "member")
    project
  end

  defp started!(project) do
    {:ok, project} = Projects.start_project(project)
    project
  end

  defp running!(ctx), do: ctx |> seated!() |> started!()

  defp worker(_), do: worker!(:person)

  describe "whose steps, and from where" do
    for kind <- [:person, :team, :department] do
      test "by #{kind}: own ones and a subtask nobody else has", %{conn: conn} do
        ctx = tree!(unquote(kind))
        started!(ctx.top)
        view = page(ctx, conn)

        for a <- [ctx.mine, ctx.sub_inherits], do: assert(shows?(view, a))
        for a <- [ctx.others, ctx.nobody, ctx.root_task], do: refute(shows?(view, a))
      end
    end

    test "never from a project the page would not open", %{conn: conn} do
      ctx = tree!(:person, flag: :none)
      started!(ctx.top)

      for {project, _} <- Members.listed_projects(ctx.user.uuid),
          do: {:ok, _} = Members.remove_member(project, ctx.user.uuid)

      # Seated somewhere else, still assigned there.
      here = running!(ctx)
      seen = task!(here, "Seen", [ctx.key])
      view = page(ctx, conn)

      assert shows?(view, seen)
      refute shows?(view, ctx.mine)

      for part <- ["#my-steps", "#my-projects"],
          do: refute(view |> element(part) |> render() =~ ctx.block.name)

      # The page agrees: it would not open that project.
      assert opened(page(ctx, conn, "?open=#{ctx.block.uuid}")) == []
    end

    test "a step of a block has the way to it, no closed project named", %{conn: conn} do
      ctx = tree!(:person)
      started!(ctx.top)
      view = page(ctx, conn)

      assert has_element?(view, row(ctx.mine), "#{ctx.route.name} · #{ctx.block.name}")
      refute has_element?(view, row(ctx.mine), ctx.top.name)

      assert has_element?(
               view,
               "#{row(ctx.mine)} a[href$='/dashboard/projects?open=#{ctx.block.uuid}&task=#{ctx.mine.uuid}']"
             )

      view |> element("#{row(ctx.mine)} a") |> render_click()
      assert [host] = opened(view)
      assert [show] = live_children(host)
      assert has_element?(show, "#task-#{ctx.mine.uuid} .pkp-focus-ring")
    end
  end

  describe "which projects give none" do
    setup :worker

    test "not started, archived, completed, a template", ctx do
      waiting_start = seated!(ctx)
      task!(waiting_start, "Not yet", [ctx.key])
      assert steps(ctx.user).steps == []

      archived = running!(ctx)
      task!(archived, "Archived", [ctx.key])
      {:ok, _} = Projects.archive_project(archived)
      assert steps(ctx.user).steps == []

      over = running!(ctx)
      task!(over, "Over", [ctx.key])

      over.uuid
      |> Projects.get_project()
      |> Ecto.Changeset.change(completed_at: DateTime.utc_now(:second))
      |> Repo.update!()

      assert steps(ctx.user).steps == []

      template = fixture_template()
      task!(template, "In a template", [ctx.key])
      assert MySteps.list(ctx.user.uuid, [template]).steps == []
    end

    test "nor one whose tasks are switched off", ctx do
      project = running!(ctx)
      task!(project, "Hidden", [ctx.key])
      assert [_] = steps(ctx.user).steps
      {:ok, _} = PhoenixKitProjects.Extensions.disable(project, "tasks", actor_uuid: nil)
      assert %{steps: [], more: 0, waiting: [], waiting_count: 0} = steps(ctx.user)
    end

    test "nor a block of an archived one", ctx do
      top = running!(ctx)
      {block, _} = subproject!(top, "Block")
      a = task!(block, "Inside", [ctx.key])
      assert uuids(steps(ctx.user).steps) == [a.uuid]

      {:ok, _} = Projects.archive_project(top)
      assert steps(ctx.user).steps == []
    end

    test "a done step and one held out of the list are not listed", ctx do
      project = running!(ctx)
      done = task!(project, "Done", [ctx.key])
      out = task!(project, "Out", [ctx.key])
      left = task!(project, "Left", [ctx.key])
      {:ok, _} = Projects.complete_assignment(done, nil)

      out
      |> Ecto.Changeset.change(review_status: "removed")
      |> Repo.update!()

      assert uuids(steps(ctx.user).steps) == [left.uuid]
    end

    test "someone on no step has none", ctx do
      running!(ctx)
      assert %{steps: [], more: 0, waiting: [], waiting_count: 0} = steps(ctx.user)
      assert %{steps: []} = MySteps.list(user!("nobody").uuid, [])
    end
  end

  describe "the order and the status shown" do
    setup :worker

    test "in progress, then ready; by deadline, then the oldest", ctx do
      project = running!(ctx)
      day = &(DateTime.utc_now(:second) |> DateTime.add(&1, :day))
      old = task!(project, "old", [ctx.key])
      young = task!(project, "young", [ctx.key])
      late = task!(project, "late", [ctx.key], %{"deadline" => day.(5)})
      soon = task!(project, "soon", [ctx.key], %{"deadline" => day.(1)})
      on = task!(project, "on", [ctx.key], %{"status" => "in_progress"})

      assert uuids(steps(ctx.user).steps) ==
               Enum.map([on, soon, late, old, young], & &1.uuid)
    end

    test "a step that waits, or that the strict order holds, is in the folded line", ctx do
      project = running!(ctx)
      {:ok, _} = Features.set_flags(project, %{"strict_order" => true})
      {first, first_link} = subproject!(project, "First")
      task!(first, "somebody's")
      {second, second_link} = subproject!(project, "Second")
      {:ok, _} = Projects.add_dependency(second_link.uuid, first_link.uuid)
      waits = task!(project, "waits", [ctx.key], %{"status" => "waiting"})
      # Ready in its own block, held by the order of the blocks above it.
      held = task!(second, "held", [ctx.key])
      ready = task!(project, "ready", [ctx.key])
      view = page(ctx, ctx.conn)

      assert shows?(view, ready)
      for a <- [waits, held], do: refute(has_element?(view, row(a)))
      assert has_element?(view, "#my-steps-waiting-toggle[aria-expanded=false]", "Waiting: 2")

      view |> element("#my-steps-waiting-toggle") |> render_click()
      assert has_element?(view, "#my-steps-waiting-toggle[aria-expanded=true]")

      for a <- [waits, held],
          do: assert(has_element?(view, "#my-steps-waiting #{row(a)}", "Waiting"))
    end

    test "a deadline is shown, on the step that has one", ctx do
      project = running!(ctx)
      at = DateTime.add(DateTime.utc_now(:second), -1, :day)
      late = task!(project, "late", [ctx.key], %{"deadline" => at})
      free = task!(project, "free", [ctx.key])
      view = page(ctx, ctx.conn)

      assert has_element?(view, "#{row(late)} [data-deadline=overdue]")
      refute has_element?(view, "#{row(free)} [data-deadline]")
    end

    test "fifty, and how many more", ctx do
      project = running!(ctx)
      for n <- 1..52, do: task!(project, "s#{n}", [ctx.key])
      assert %{steps: shown, more: 2} = steps(ctx.user)
      assert length(shown) == 50
      assert has_element?(page(ctx, ctx.conn), "#my-steps-more", "and 2 more")
    end
  end

  describe "the reads" do
    setup :worker

    defp plan!(ctx, steps) do
      project = running!(ctx)
      {:ok, _} = Features.set_flags(project, %{"strict_order" => true})
      {block, _} = subproject!(project, "Block")
      first = task!(block, "first", [ctx.key])

      for n <- 1..(steps - 1)//1 do
        a = task!(block, "s#{n}", [ctx.key])
        {:ok, _} = Projects.add_dependency(a.uuid, first.uuid)
      end
    end

    defp reads(ctx) do
      projects = listed(ctx.user)
      QueryCounter.count(fn -> MySteps.list(ctx.user.uuid, projects) end)
    end

    test "are as many for 3 steps and for 30", ctx do
      plan!(ctx, 3)
      {_, three} = reads(ctx)
      plan!(ctx, 27)
      {%{waiting_count: 28}, thirty} = reads(ctx)
      assert thirty == three
    end

    test "and for one project and for ten", ctx do
      plan!(ctx, 3)
      {_, one} = reads(ctx)
      for _ <- 1..9, do: plan!(ctx, 3)
      {%{steps: steps}, ten} = reads(ctx)
      assert length(steps) == 10
      assert ten == one
    end
  end

  describe "the page" do
    setup :worker

    test "follows changes without a reload", ctx do
      project = running!(ctx)
      a = task!(project, "first", [ctx.key])
      view = page(ctx, ctx.conn)
      assert shows?(view, a)

      b = task!(project, "second", [ctx.key])
      settle(view)
      assert shows?(view, b)

      {:ok, _} = Projects.complete_assignment(a, nil)
      settle(view)
      refute has_element?(view, row(a))

      # A project the page did not list before.
      new = running!(ctx)
      c = task!(new, "elsewhere", [ctx.key])
      settle(view)
      assert shows?(view, c)
      assert has_element?(view, "#my-projects a[href$='?open=#{new.uuid}']")
    end

    test "goes on following after a project was opened in the middle of a burst", ctx do
      project = running!(ctx)
      view = page(ctx, ctx.conn)
      for n <- 1..2, do: task!(project, "s#{n}", [ctx.key])
      _ = :sys.get_state(view.pid)
      render_patch(view, "/en/dashboard/projects?open=#{project.uuid}")
      settle(view)

      render_patch(view, "/en/dashboard/projects")
      a = task!(project, "after", [ctx.key])
      _ = :sys.get_state(view.pid)
      assert shows?(view, a)
    end

    test "keeps the projects under their own heading", ctx do
      project = running!(ctx)
      view = page(ctx, ctx.conn)
      assert has_element?(view, "#my-steps", "Nothing assigned to you right now.")
      assert has_element?(view, "#my-projects h2", "Projects")
      assert has_element?(view, "#my-projects a[href$='?open=#{project.uuid}']")
    end

    test "has no steps over the empty state, nor over an open project", ctx do
      refute has_element?(page(ctx, ctx.conn), "#my-steps")

      project = running!(ctx)
      task!(project, "first", [ctx.key])
      refute has_element?(page(ctx, ctx.conn, "?open=#{project.uuid}"), "#my-steps")
    end
  end

  # What a burst left for the pause after the first reload.
  defp settle(view) do
    send(view.pid, :reload_settled)
    _ = :sys.get_state(view.pid)
  end
end
