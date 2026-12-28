defmodule PhoenixKitProjects.Integration.TurnGoesOnTest do
  @moduledoc """
  Where the turn passes by itself it is not lost: not when what held a step up
  goes away without a Done, not when one of several releases fails, not before
  the project starts. The people inside a block hear what concerns it, once.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import PhoenixKitProjects.AssigneeFixtures

  alias Ecto.Adapters.SQL

  alias PhoenixKitProjects.{
    Features,
    Handoffs,
    History,
    Members,
    Outline,
    Projects,
    QueryCounter,
    TaskConversion
  }

  alias PhoenixKitProjects.Schemas.Assignment

  setup context do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    project = fixture_project(%{"start_mode" => "immediate"})

    passing_flag!(project, Map.get(context, :passing, true))
    if Map.get(context, :started, true), do: under_way!(project)
    {:ok, _} = Features.set_flags(fresh_project(project), %{"strict_order" => context[:strict]})
    %{project: fresh_project(project), person: person!(user!("worker"))}
  end

  defp fresh_project(project), do: Projects.get_project!(project.uuid)
  defp fresh(row), do: Projects.get_assignment(row.uuid)
  defp status(row), do: fresh(row).status

  defp waiting!(project, title, assignees \\ []),
    do: task!(project, title, assignees, %{"status" => "waiting"})

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    row
  end

  defp done!(row) do
    {:ok, _} = Projects.complete_assignment(fresh(row), nil)
    Projects.recompute_project_completion(row.project_uuid)
    row
  end

  defp reopen!(row) do
    {:ok, _} = Projects.reopen_assignment(fresh(row))
    Projects.recompute_project_completion(row.project_uuid)
  end

  defp start!(row) do
    {:ok, _} = Projects.update_assignment_status(fresh(row), %{status: "in_progress"})
    Projects.recompute_project_completion(row.project_uuid)
    row
  end

  defp on(person), do: [{"person", person.uuid}]

  defp told(person, action \\ "projects.assignment_ready") do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == ^action and e.target_uuid == ^person.user_uuid,
        order_by: [asc: e.inserted_at],
        select: %{row: e.resource_uuid, meta: e.metadata}
      )
    )
  end

  defp line(row, depth),
    do: %{"id" => row.uuid, "text" => Assignment.label(fresh(row)), "depth" => depth}

  test "a step under way is told to go on when what it waited on is not needed", ctx do
    a = task!(ctx.project, "a", [], %{"optional" => true})
    b = ctx.project |> task!("b", on(ctx.person)) |> after!(a) |> start!()

    {:ok, _} = Projects.update_assignment_status(fresh(a), %{status: "done", skipped: true})
    Projects.recompute_project_completion(ctx.project.uuid)

    assert [%{row: row, meta: meta}] = told(ctx.person)
    assert row == b.uuid
    assert meta["notification_text"] =~ "Go on with “b”"
    refute meta["notification_text"] =~ "“a”"
  end

  describe "a dependency removed" do
    test "passes the turn when it was the last open one", %{project: p, person: person} do
      [a, b] = for title <- ~w(a b), do: task!(p, title)
      c = p |> waiting!("c", on(person)) |> after!(a) |> after!(b)

      {:ok, _} = Projects.remove_dependency(c.uuid, a.uuid)
      assert status(c) == "waiting"

      {:ok, _} = Projects.remove_dependency(c.uuid, b.uuid)
      assert status(c) == "todo"
      assert [%{row: row}] = told(person)
      assert row == c.uuid
    end

    test "opens the block that waited", %{project: p} do
      a = task!(p, "a")
      {block, link} = subproject!(p, "Block")
      inner = waiting!(block, "inner")
      after!(link, a)

      {:ok, _} = Projects.remove_dependency(link.uuid, a.uuid)
      assert status(inner) == "todo"
    end

    test "opens a block with the switch on the block alone", %{project: p} do
      passing!(p, false)
      a = task!(p, "a")
      {block, link} = subproject!(p, "Block")
      passing!(block)
      inner = waiting!(block, "inner")
      after!(link, a)
      idle = p |> waiting!("idle") |> after!(a)

      {:ok, _} = Projects.remove_dependency(link.uuid, a.uuid)
      {:ok, _} = Projects.remove_dependency(idle.uuid, a.uuid)

      assert status(inner) == "todo"
      assert status(idle) == "waiting"
    end

    test "that held nothing up leaves a step kept waiting", %{project: p} do
      a = p |> task!("a") |> done!()
      c = p |> waiting!("c") |> after!(a)

      {:ok, _} = Projects.remove_dependency(c.uuid, a.uuid)
      assert status(c) == "waiting"
    end

    test "for another in the same batch passes nothing", %{project: p, person: person} do
      [a, b] = for title <- ~w(a b), do: task!(p, title)
      c = p |> waiting!("c", on(person)) |> after!(a)

      Handoffs.batch(fn ->
        {:ok, _} = Projects.remove_dependency(c.uuid, a.uuid)
        {:ok, _} = Projects.add_dependency(c.uuid, b.uuid)
      end)

      assert status(c) == "waiting"
      assert told(person) == []
    end

    test "leaves a step somebody put back", %{project: p} do
      a = task!(p, "a")
      c = p |> waiting!("c") |> after!(a)

      PhoenixKitProjects.Activity.log("projects.assignment_made_idle",
        resource_type: "assignment",
        resource_uuid: c.uuid,
        tell: false,
        metadata: %{}
      )

      {:ok, _} = Projects.remove_dependency(c.uuid, a.uuid)
      assert status(c) == "waiting"
    end

    @tag passing: false
    test "changes nothing where the turn does not pass by itself", ctx do
      a = task!(ctx.project, "a")
      c = ctx.project |> waiting!("c", on(ctx.person)) |> after!(a)

      {:ok, _} = Projects.remove_dependency(c.uuid, a.uuid)
      assert status(c) == "waiting"
      assert told(ctx.person) == []
    end
  end

  describe "a task moved" do
    setup %{project: p, person: person} do
      parent = p |> waiting!("parent") |> after!(task!(p, "a"))
      under = waiting!(p, "under", on(person))
      {:ok, _} = Outline.move(fresh(under), parent.uuid)
      %{parent: parent, under: under}
    end

    test "out from under a task that waits passes the turn", ctx do
      assert {:ok, %{status: _}} = Outline.move(fresh(ctx.under), nil)
      assert status(ctx.under) == "todo"
      assert status(ctx.parent) == "waiting"
      assert [_] = told(ctx.person)
    end

    test "out in the typed list does too", ctx do
      [a | _] = Projects.list_assignments(ctx.project.uuid)
      lines = [line(a, 0), line(ctx.parent, 0), line(ctx.under, 0)]

      {:ok, _} = Outline.sync(ctx.project.uuid, lines, Enum.map(lines, & &1["id"]))
      assert status(ctx.under) == "todo"
    end

    test "to another place in the list releases nothing", ctx do
      idle = waiting!(ctx.project, "idle")

      {:ok, _} = Outline.move(fresh(idle), nil, nil)
      {:ok, _} = Outline.move(fresh(ctx.under), ctx.parent.uuid, nil)

      assert status(idle) == "waiting"
      assert status(ctx.under) == "waiting"
    end
  end

  describe "a block taken out of the plan" do
    setup %{project: p, person: person} do
      {block, link} = subproject!(p, "Block")
      task!(block, "inside")
      after_it = p |> waiting!("after it", on(person)) |> after!(link)
      %{block: block, link: link, after_it: after_it}
    end

    test "made a project of its own passes the turn", ctx do
      {:ok, _} = Projects.detach_subproject(ctx.link)
      assert status(ctx.after_it) == "todo"
      assert [_] = told(ctx.person)
    end

    test "moved to the top, or under another project, does too", ctx do
      other = fixture_project(%{"start_mode" => "immediate"})
      {:ok, _} = Projects.move_project(ctx.block.uuid, other.uuid)
      assert status(ctx.after_it) == "todo"

      {second, link} = subproject!(ctx.project, "Second")
      task!(second, "inside")
      next = ctx.project |> waiting!("next") |> after!(link)
      {:ok, _} = Projects.move_project(second.uuid, :top)
      assert status(next) == "todo"
    end

    test "that could not go releases nothing", ctx do
      assert {:error, _} = Projects.move_project(ctx.block.uuid, ctx.project.uuid)
      assert status(ctx.after_it) == "waiting"
    end

    test "made a task still holds what waits on it", ctx do
      {:ok, _} = TaskConversion.to_task(ctx.link)
      assert status(ctx.after_it) == "waiting"
    end
  end

  describe "a task made a sub-project" do
    setup ctx do
      row = task!(ctx.project, "row")
      under = task!(ctx.project, "under")
      {:ok, _} = Outline.move(fresh(under), row.uuid)
      {:ok, row: row, under: under}
    end

    test "holds what waited on a task under it: that work is still open", ctx do
      c = ctx.project |> waiting!("c", on(ctx.person)) |> after!(ctx.under)

      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(c) == [ctx.row.uuid]
      assert status(c) == "waiting"
      assert told(ctx.person) == []

      done!(fresh(ctx.under))
      assert status(c) == "todo"
    end

    test "is not waited on for a task under it that is done", ctx do
      other = task!(ctx.project, "other")
      still = task!(ctx.project, "still open")
      {:ok, _} = Outline.move(fresh(still), ctx.row.uuid)
      c = ctx.project |> waiting!("c") |> after!(ctx.under) |> after!(other)
      done!(ctx.under)

      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(c) == [other.uuid]
    end

    @tag strict: true
    test "is not waited on for a task under it that is out of the list", ctx do
      c = ctx.project |> waiting!("c") |> after!(ctx.under)

      from(a in Assignment, where: a.uuid == ^ctx.under.uuid)
      |> Repo.update_all(set: [review_status: "removed"])

      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(c) == []
    end

    test "holds the steps under a parent somebody started early", ctx do
      parent = task!(ctx.project, "parent")
      inner = waiting!(ctx.project, "inner", on(ctx.person))
      {:ok, _} = Outline.move(fresh(inner), parent.uuid)
      after!(parent, ctx.under)
      start!(parent)

      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(parent) == [ctx.row.uuid]
      assert status(inner) == "waiting"
      assert told(ctx.person) == []
    end

    test "is waited on once by a step that waited on both", ctx do
      c = ctx.project |> waiting!("c") |> after!(ctx.under) |> after!(ctx.row)
      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(c) == [ctx.row.uuid]
    end

    test "does not wait on itself through that step, which goes on", ctx do
      c = ctx.project |> waiting!("c") |> after!(ctx.under)
      after!(ctx.row, c)

      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(c) == []
      assert status(c) == "todo"
    end

    @tag strict: true, passing: false
    test "keeps the strict order too", ctx do
      c = ctx.project |> task!("c") |> after!(ctx.under)
      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(c) == [ctx.row.uuid]
    end

    test "leaves the dependencies as before where nothing keeps the order", ctx do
      {:ok, _} = Features.set_flags(ctx.project, %{"turn_passing" => false})
      c = ctx.project |> waiting!("c") |> after!(ctx.under)
      {:ok, _} = TaskConversion.to_subproject(fresh(ctx.row))
      assert waits_on(c) == []
      assert status(c) == "waiting"
    end
  end

  defp waits_on(row),
    do: row.uuid |> Projects.list_dependencies() |> Enum.map(& &1.depends_on_uuid)

  describe "a project that has not started" do
    @describetag started: false

    test "keeps the next step waiting, and opens it when it starts", ctx do
      p = ctx.project
      a = task!(p, "a")
      b = p |> waiting!("b", on(ctx.person)) |> after!(a)
      {block, link} = subproject!(p, "Block")
      inner = waiting!(block, "inner")
      after!(link, a)

      done!(a)
      assert status(b) == "waiting"
      assert status(inner) == "waiting"
      assert told(ctx.person) == []
      refute Handoffs.due?(fresh(b))

      {:ok, _} = Projects.start_project(p)
      assert status(b) == "todo"
      assert status(inner) == "todo"
    end

    test "passes the turn where projects are not started at all", ctx do
      {:ok, p} = Features.set_flags(ctx.project, %{"lifecycle" => false})
      a = task!(p, "a")
      b = p |> waiting!("b") |> after!(a)

      done!(a)
      assert status(b) == "todo"
    end
  end

  describe "a block entered later" do
    test "is left when what stood before it was reopened meanwhile", %{project: p} do
      a = task!(p, "a")
      {block, link} = subproject!(p, "Block")
      inner = waiting!(block, "inner")
      after!(link, a)

      {_, [_] = held} = Handoffs.holding_blocks(fn -> done!(a) end)
      reopen!(a)
      Handoffs.enter(held)
      assert status(inner) == "waiting"

      done!(a)
      assert status(inner) == "todo"
    end
  end

  describe "one release that fails" do
    test "does not stop the others", %{project: p} do
      a = task!(p, "a")
      [b, c, d] = for title <- ~w(b c d), do: p |> waiting!(title) |> after!(a)

      SQL.query!(Repo, """
      CREATE FUNCTION pg_temp.refuse_release() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.uuid = '#{b.uuid}' AND NEW.status = 'todo' THEN
          RAISE EXCEPTION 'refused by the test';
        END IF;
        RETURN NEW;
      END $$
      """)

      SQL.query!(Repo, """
      CREATE TRIGGER pkp_test_refuse_release BEFORE UPDATE ON phoenix_kit_project_assignments
      FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_release()
      """)

      log = capture_log(fn -> done!(a) end)

      assert log =~ "releasing a step failed"
      assert Enum.map([a, b, c, d], &status/1) == ~w(done waiting todo todo)
    end
  end

  test "an archived block is not entered: its steps stay as they are", %{
    project: p,
    person: person
  } do
    a = task!(p, "a")
    {block, link} = subproject!(p, "Block")
    step = task!(block, "step", on(person), %{"status" => "waiting"})
    after!(link, a)
    {:ok, _} = Projects.archive_project(block)

    done!(a)

    assert status(step) == "waiting"
    assert told(person) == []
  end

  describe "the people inside a block" do
    # One (s), then Two: on it `w`, and Site inside it with `v`.
    defp blocks!(p, person) do
      {one, one_link} = subproject!(p, "One")
      {two, two_link} = subproject!(p, "Two")
      {site, _} = subproject!(two, "Site")
      s = task!(one, "s")
      w = task!(two, "w", on(person))
      v = task!(site, "v", on(person!(user!("fitter"))))
      after!(two_link, one_link)
      %{s: s, w: w, v: v}
    end

    defp fitter_on(row) do
      [{"person", uuid}] = PhoenixKitProjects.AssigneeSet.keys(fresh(row))
      Repo.get!(PhoenixKitStaff.Schemas.Person, uuid)
    end

    test "are not told the name of a task they may not open", %{project: p, person: person} do
      %{s: s, w: w, v: v} = blocks!(p, person)
      fitter = fitter_on(v)
      {:ok, _} = Members.add_member(p, person.user_uuid, role: "member")
      done!(s)
      start!(v)
      start!(w)

      reopen!(s)
      done!(s)

      # Both hear both times; only the member of the project above hears what
      # it is about.
      for {who, row, named?} <- [{person, w, true}, {fitter, v, false}],
          action <- ~w(projects.assignment_on_hold projects.assignment_ready) do
        %{row: uuid, meta: meta} = List.last(told(who, action))
        assert uuid == row.uuid
        assert Map.has_key?(meta, "after") == named?
        assert Map.has_key?(meta, "after_uuid") == named?
        assert meta["notification_text"] =~ "One" == named?
        refute Map.has_key?(meta, "above")
      end

      assert List.last(told(fitter, "projects.assignment_on_hold")).meta["notification_text"] =~
               ~r/^On hold: “v” — .+ reopened work before it · Site/

      assert List.last(told(fitter)).meta["notification_text"] =~ ~r/^Go on with “v” · Site/
    end

    test "are one line of the history, named to or not", %{project: p, person: person} do
      %{s: s, w: w} = blocks!(p, person)
      mate = person!(user!("mate"))
      keys = on(person) ++ on(mate)
      {:ok, _} = Projects.update_assignment_form(fresh(w), %{"assignees" => keys})
      {:ok, _} = Members.add_member(p, person.user_uuid, role: "member")
      done!(s)
      start!(w)
      reopen!(s)

      assert [_] = told(person, "projects.assignment_on_hold")
      assert [_] = told(mate, "projects.assignment_on_hold")

      lines =
        w.project_uuid
        |> Projects.get_project()
        |> History.list()
        |> Map.fetch!(:entries)
        |> Enum.filter(&(&1[:action] == "projects.assignment_on_hold"))

      assert [%{told: told}] = lines
      assert length(told) == 2
    end

    test "hear that it is on hold, and that it can go on", %{project: p, person: person} do
      %{s: s, w: w, v: v} = blocks!(p, person)
      fitter = fitter_on(v)

      for who <- [person, fitter],
          do: {:ok, _} = Members.add_member(p, who.user_uuid, role: "member")

      done!(s)
      start!(v)
      start!(w)

      reopen!(s)

      for {who, row} <- [{person, w}, {fitter, v}] do
        assert [%{row: uuid, meta: %{"after" => "One" <> _}}] =
                 told(who, "projects.assignment_on_hold")

        assert uuid == row.uuid
      end

      done!(s)

      for {who, row} <- [{person, w}, {fitter, v}] do
        assert %{row: uuid, meta: %{"resume" => true}} = List.last(told(who))
        assert uuid == row.uuid
      end
    end

    @tag passing: false
    test "hear nothing where neither switch is on", %{project: p, person: person} do
      %{s: s, w: w} = blocks!(p, person)
      done!(s)
      start!(w)
      before = told(person)

      reopen!(s)
      done!(s)

      assert told(person, "projects.assignment_on_hold") == []
      assert told(person) == before
    end

    # A block on the person, its first step and the first step of the block
    # inside it: all three open with `a`.
    defp three_at_once!(p, person, member_of) do
      a = task!(p, "a")

      {:ok, %{child_project: one, assignment: link}} =
        Projects.create_subproject(p.uuid, %{"name" => "One", "assignees" => on(person)})

      first = waiting!(one, "first", on(person))
      {site, _} = subproject!(one, "Site")
      visit = waiting!(site, "visit", on(person))
      after!(link, a)
      member_of = if member_of == :one, do: one, else: p
      {:ok, _} = Members.add_member(member_of, person.user_uuid, role: "member")
      done!(a)

      assert Enum.map([first, visit], &status/1) == ~w(todo todo)
      %{link: link, first: first}
    end

    test "hear once of the steps that open together", %{project: p, person: person} do
      %{link: link} = three_at_once!(p, person, :whole)

      assert [%{row: row, meta: %{"more" => 2, "after" => "a"}}] = told(person)
      assert row == link.uuid
    end

    test "hear of the steps they may open, whatever row comes first", ctx do
      # The block's own row lies in the project above, which is closed to them.
      %{first: first} = three_at_once!(ctx.project, ctx.person, :one)

      assert [%{row: row}] = told(ctx.person)
      assert row == first.uuid
    end
  end

  describe "many rows closed in one write" do
    for passing <- [true, false] do
      @tag passing: passing
      test "are asked about together (turn passing: #{passing})", %{project: p} do
        reads = fn n ->
          changes =
            for i <- 1..n do
              row = p |> task!("row #{i} of #{n}") |> done!()
              %{uuid: row.uuid, project_uuid: p.uuid, from: "todo", to: "done"}
            end

          {_, count} = QueryCounter.count(fn -> Handoffs.statuses_changed(changes, :direct) end)
          count
        end

        assert reads.(2) == reads.(12)
      end
    end
  end
end
