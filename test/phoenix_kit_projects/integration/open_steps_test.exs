defmodule PhoenixKitProjects.Integration.OpenStepsTest do
  @moduledoc """
  `OpenSteps.by_root/1`: what can be worked now in many projects at once, in
  the order of the plan, with the status the project page draws.

      root (strict order)
        first
        A:  a1 → a2        → B:  b1, Inner: c1
        last
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Extensions, Features, OpenSteps, Projects, QueryCounter}
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitProjects.Web.GateHints

  setup do
    Extensions.Registry.refresh()
    :ok
  end

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    row
  end

  defp started!(project) do
    {:ok, project} = Projects.start_project(project)
    project
  end

  defp plan!(opts \\ []) do
    root = fixture_project(%{"start_mode" => "immediate"})

    {:ok, root} =
      Features.set_flags(root, %{"strict_order" => Keyword.get(opts, :strict, true)})

    first = task!(root, "first")
    {a, a_link} = subproject!(root, "A")
    a1 = task!(a, "a1")
    a2 = a |> task!("a2") |> after!(a1)
    {b, b_link} = subproject!(root, "B")
    after!(b_link, a_link)
    b1 = task!(b, "b1")
    {inner, inner_link} = subproject!(b, "Inner")
    c1 = task!(inner, "c1")
    last = task!(root, "last")
    if Keyword.get(opts, :start, true), do: started!(root)

    %{
      root: root,
      a: a,
      b: b,
      inner: inner,
      a_link: a_link,
      b_link: b_link,
      inner_link: inner_link,
      first: first,
      a1: a1,
      a2: a2,
      b1: b1,
      c1: c1,
      last: last
    }
  end

  defp titles(root) do
    for {_status, a} <- Map.get(OpenSteps.by_root([root.uuid]), root.uuid, []),
        do: Assignment.label(a, nil)
  end

  # As the page does: the block it finishes is closed with it.
  defp close!(row) do
    {:ok, _} = Projects.complete_assignment(fresh(row), nil)
    Projects.recompute_project_completion(row.project_uuid)
  end

  defp reopen!(row) do
    {:ok, _} = Projects.reopen_assignment(fresh(row))
    Projects.recompute_project_completion(row.project_uuid)
  end

  defp fresh(row), do: Projects.get_assignment(row.uuid)

  # What the page draws for the rows of `project`, those it reads as open.
  defp drawn(project) do
    project = Projects.get_project(project.uuid)
    rows = Projects.list_assignments(project.uuid)
    hints = GateHints.build(project, rows, :unrestricted).rows

    for a <- rows,
        is_nil(a.child_project_uuid),
        shown = GateHints.shown_status(Map.get(hints, a.uuid, %{}), a.status),
        shown in ["todo", "in_progress"],
        into: %{},
        do: {a.uuid, shown}
  end

  defp assert_as_drawn(ctx) do
    answer =
      for {status, a} <- Map.get(OpenSteps.by_root([ctx.root.uuid]), ctx.root.uuid, []),
          into: %{},
          do: {a.uuid, status}

    drawn = Enum.reduce([ctx.root, ctx.a, ctx.b, ctx.inner], %{}, &Map.merge(&2, drawn(&1)))
    assert answer == drawn
  end

  test "what the order lets start, in the order of the plan, across the blocks" do
    ctx = plan!()
    assert titles(ctx.root) == ~w(first a1 last)
    assert_as_drawn(ctx)

    close!(ctx.a1)
    assert titles(ctx.root) == ~w(first a2 last)
    assert_as_drawn(ctx)

    close!(ctx.a2)
    assert titles(ctx.root) == ~w(first b1 c1 last)
    assert_as_drawn(ctx)
  end

  test "after a predecessor is reopened its followers wait again, whatever is stored" do
    ctx = plan!()
    close!(ctx.a1)
    close!(ctx.a2)
    reopen!(ctx.a1)

    # Stored as ready, drawn as waiting.
    assert fresh(ctx.b1).status == "todo"
    assert titles(ctx.root) == ~w(first a1 last)
    assert_as_drawn(ctx)
  end

  test "no steps of a project whose tasks are switched off" do
    ctx = plan!()
    {:ok, _} = Extensions.disable(ctx.a, "tasks", actor_uuid: nil)
    assert titles(ctx.root) == ~w(first last)

    {:ok, _} = Extensions.disable(ctx.root, "tasks", actor_uuid: nil)
    assert OpenSteps.by_root([ctx.root.uuid]) == %{}
    # The other blocks still have their own.
    close!(ctx.a1)
    close!(ctx.a2)
    assert titles(ctx.b) == ~w(b1 c1)
  end

  test "a step in progress stays, whatever it waits on, with its status" do
    ctx = plan!()
    close!(ctx.a1)
    close!(ctx.a2)
    {:ok, _} = Projects.update_assignment_status(fresh(ctx.b1), %{status: "in_progress"})
    reopen!(ctx.a1)
    steps = OpenSteps.by_root([ctx.root.uuid])[ctx.root.uuid]

    assert {"in_progress", %Assignment{} = b1} =
             Enum.find(steps, fn {_, a} -> a.uuid == ctx.b1.uuid end)

    assert b1.project_uuid == ctx.b.uuid
    assert b1.task.title == "b1"
    assert_as_drawn(ctx)
  end

  test "with no strict order the stored status is the answer, a waiting step is not in it" do
    ctx = plan!(strict: false)
    {:ok, _} = Projects.update_assignment_status(ctx.a2, %{status: "waiting"})
    assert titles(ctx.root) == ~w(first a1 b1 c1 last)
    assert_as_drawn(ctx)
  end

  test "a task with open subtasks is them; with none left it is the work itself" do
    root = started!(fixture_project(%{"start_mode" => "immediate"}))
    parent = task!(root, "parent")
    sub = subtask!(parent, "sub")
    task!(root, "next")
    assert titles(root) == ~w(sub next)

    # As written by hand: the parent stays open.
    sub |> Ecto.Changeset.change(status: "done") |> Repo.update!()
    assert titles(root) == ~w(parent next)
  end

  test "a held row, a review row and a block held out of the list are not in it" do
    ctx = plan!(strict: false)

    for {row, status} <- [{ctx.first, "removed"}, {ctx.last, "pending"}, {ctx.b_link, "removed"}],
        do: row |> Ecto.Changeset.change(review_status: status) |> Repo.update!()

    assert titles(ctx.root) == ~w(a1 a2)
  end

  describe "nothing" do
    test "from a project not started, completed, archived, a template or unknown" do
      waiting = plan!(start: false)
      assert OpenSteps.by_root([waiting.root.uuid]) == %{}

      over = plan!()
      now = DateTime.utc_now(:second)

      over.root.uuid
      |> Projects.get_project()
      |> Ecto.Changeset.change(completed_at: now)
      |> Repo.update!()

      archived = plan!()
      {:ok, _} = Projects.archive_project(Projects.get_project(archived.root.uuid))

      template = fixture_template()
      task!(template, "in a template")

      uuids = [over.root.uuid, archived.root.uuid, template.uuid, Ecto.UUID.generate()]
      assert OpenSteps.by_root(uuids) == %{}
      assert OpenSteps.by_root([]) == %{}
    end

    test "from an archived block, the rest stays" do
      ctx = plan!(strict: false)
      {:ok, _} = Projects.archive_project(Projects.get_project(ctx.b.uuid))
      assert titles(ctx.root) == ~w(first a1 a2 last)
    end

    test "and no raise from a read that fails" do
      ExUnit.CaptureLog.capture_log(fn ->
        assert OpenSteps.by_root(["not a uuid"]) == %{}
      end)
    end
  end

  test "each root has its own steps, one asked for inside another too" do
    one = plan!()
    two = plan!()
    all = OpenSteps.by_root([one.root.uuid, two.root.uuid, one.a.uuid])

    assert all |> Map.keys() |> Enum.sort() ==
             Enum.sort([one.root.uuid, two.root.uuid, one.a.uuid])

    assert [{"todo", %{uuid: a1}}] = all[one.a.uuid]
    assert a1 == one.a1.uuid
    assert length(all[one.root.uuid]) == 3
    assert length(all[two.root.uuid]) == 3
  end

  test "costs the same reads for 3 projects and for 30" do
    uuids = for _ <- 1..30, do: plan!().root.uuid

    {_, three} = QueryCounter.count(fn -> uuids |> Enum.take(3) |> OpenSteps.by_root() end)
    {all, thirty} = QueryCounter.count(fn -> OpenSteps.by_root(uuids) end)

    assert map_size(all) == 30
    assert thirty == three
  end

  test "the page draws the reopened case the same way", %{conn: conn} do
    conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
    ctx = plan!()
    close!(ctx.a1)
    close!(ctx.a2)
    reopen!(ctx.a1)

    {:ok, view, _} = live(conn, "/en/admin/projects/#{ctx.b.uuid}")

    # The badge, not the menu under it: that lists every status.
    assert has_element?(view, "[id^='row-status-pop-#{ctx.b1.uuid}'] .badge", "Waiting")
  end
end
