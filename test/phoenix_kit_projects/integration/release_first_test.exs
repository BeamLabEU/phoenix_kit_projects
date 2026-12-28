defmodule PhoenixKitProjects.Integration.ReleaseFirstTest do
  @moduledoc """
  Starting a project releases its first steps where `turn_passing` acts:
  the rows nothing stands before, and those of the blocks whose turn it is.
  Silently, once.
  """

  use PhoenixKitProjects.DataCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKit.Activity.Entry
  alias PhoenixKitProjects.{Handoffs, Projects, QueryCounter}

  setup do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    person = person!(user!("worker"))
    %{person: person}
  end

  # A staged route: blocks one after another.
  #   loose
  #   One:   a, b (after a), Site: s
  #   Two:   c            (after One)
  defp route(ctx, attrs \\ %{}) do
    root = fixture_project(Map.merge(%{"start_mode" => "immediate"}, attrs))
    loose = step!(root, "loose", ctx)
    {one, one_link} = block!(root, "One")
    a = step!(one, "a", ctx)
    b = step!(one, "b", ctx)
    after!(b, a)
    {site, site_link} = block!(one, "Site")
    s = step!(site, "s", ctx)
    {two, two_link} = block!(root, "Two")
    c = step!(two, "c", ctx)
    after!(two_link, one_link)
    # A block copied from a template: born "can be started", not waiting.
    {copied, copied_link} = subproject!(root, "Copied")
    d = step!(copied, "d", ctx)

    %{
      root: root,
      one: one,
      rows: %{
        loose: loose,
        one: one_link,
        a: a,
        b: b,
        site: site_link,
        s: s,
        two: two_link,
        c: c,
        copied: copied_link,
        d: d
      }
    }
  end

  defp step!(project, title, ctx),
    do: task!(project, title, [{"person", ctx.person.uuid}], %{"status" => "waiting"})

  defp block!(parent, name) do
    {block, link} = subproject!(parent, name)
    {:ok, _} = Projects.update_assignment_status(link, %{status: "waiting"})
    {block, Projects.get_assignment(link.uuid)}
  end

  defp after!(row, dep) do
    {:ok, _} = Projects.add_dependency(row.uuid, dep.uuid)
    row
  end

  defp statuses(route),
    do:
      Map.new(route.rows, fn {name, row} -> {name, Projects.get_assignment(row.uuid).status} end)

  @opened %{
    loose: "todo",
    one: "todo",
    a: "todo",
    b: "waiting",
    site: "todo",
    s: "todo",
    two: "waiting",
    c: "waiting",
    copied: "todo",
    d: "todo"
  }

  defp notices, do: Repo.all(from(e in Entry, where: not is_nil(e.target_uuid), select: e.action))

  defp releases,
    do:
      Repo.aggregate(
        from(e in Entry, where: e.action == "projects.assignment_made_ready"),
        :count
      )

  test "the first steps and the blocks whose turn it is open; nobody is told", ctx do
    route = route(ctx)
    passing_flag!(route.root)
    before = notices()

    {:ok, _} = Projects.start_project(route.root)

    assert statuses(route) == @opened
    assert notices() == before
  end

  test "a second start, and a second call, release nothing more", ctx do
    route = route(ctx)
    passing_flag!(route.root)
    {:ok, started} = Projects.start_project(route.root)
    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(route.rows.a.uuid), nil)
    once = releases()

    {:ok, _} = Projects.start_project(started)
    Handoffs.release_first(started)

    assert releases() == once
  end

  test "a step somebody put back is left", ctx do
    route = route(ctx)
    passing_flag!(route.root)

    PhoenixKitProjects.Activity.log("projects.assignment_made_idle",
      resource_type: "assignment",
      resource_uuid: route.rows.loose.uuid,
      tell: false,
      metadata: %{}
    )

    {:ok, _} = Projects.start_project(route.root)

    assert statuses(route).loose == "waiting"
    assert statuses(route).a == "todo"
  end

  test "silent inside with_overrides and a page's holding too", ctx do
    route = route(ctx)
    passing_flag!(route.root)
    before = notices()
    overrides = %{route.rows.a.uuid => %{only: [ctx.person.user_uuid], note: "Go"}}

    {_, held} =
      Handoffs.holding_blocks(fn ->
        Handoffs.with_overrides(overrides, fn -> Projects.start_project(route.root) end)
      end)

    assert held == []
    assert statuses(route) == @opened
    assert notices() == before
  end

  test "nothing opens without turn passing", ctx do
    route = route(ctx)
    was = statuses(route)

    {:ok, _} = Projects.start_project(route.root)

    assert statuses(route) == was
  end

  test "without turn passing a start costs the same however many blocks there are" do
    reads = fn blocks ->
      root = fixture_project(%{"start_mode" => "immediate"})
      # Rows that "can be started", as copied from a template: their turn is now.
      for n <- 1..blocks, do: subproject!(root, "Block #{n}")
      {:ok, started} = Projects.start_project(root)
      {:ok, n} = QueryCounter.count(fn -> Handoffs.release_first(started) end)
      n
    end

    assert reads.(6) == reads.(1)
  end

  test "a first block with the switch on only for itself is entered, and nothing around it",
       ctx do
    route = route(ctx)
    was = statuses(route)
    before = notices()
    # `one` waits to be released by a person: without the switch around it
    # its row does not go by itself.
    for link <- [route.rows.copied, route.rows.one],
        do: link.child_project_uuid |> Projects.get_project!() |> passing_flag!()

    {:ok, _} = Projects.start_project(route.root)

    assert statuses(route) == %{was | d: "todo"}
    assert notices() == before
  end

  test "such a block with an open step before it is left for its turn", ctx do
    route = route(ctx)
    passing_flag!(Projects.get_project!(route.rows.copied.child_project_uuid))
    after!(route.rows.copied, route.rows.loose)

    {:ok, _} = Projects.start_project(route.root)
    assert statuses(route).d == "waiting"

    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(route.rows.loose.uuid), nil)
    assert statuses(route).d == "todo"
  end

  test "a block whose turn it is not is left alone", ctx do
    route = route(ctx)
    passing_flag!(route.root)
    {:ok, _} = Projects.start_project(route.root)
    two = Projects.get_project(Projects.get_assignment(route.rows.two.uuid).child_project_uuid)

    Handoffs.release_first(two)

    assert statuses(route).c == "waiting"
  end
end
