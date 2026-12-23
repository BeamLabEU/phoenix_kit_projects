defmodule PhoenixKitProjects.Web.BlockReleaseTest do
  @moduledoc """
  Releasing a block's row passes the turn inside it (`assignee_access`): the
  steps nothing stands before can be started, in the blocks inside it too,
  and their people are told.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.Test.Repo

  defp status(row), do: Projects.get_assignment(row.uuid).status

  defp notices(person) do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == "projects.assignment_ready" and e.target_uuid == ^person.user_uuid
      )
    )
  end

  defp step!(project, title, person),
    do: task!(project, title, [{"person", person.uuid}], %{"status" => "waiting"})

  defp wait!(link) do
    {:ok, _} = Projects.update_assignment_status(link, %{status: "waiting"})
    Projects.get_assignment(link.uuid)
  end

  # route: block 1 (the worker's last open step) → block 2 (first → second,
  # and an inner block with one step).
  defp route!(flag) do
    ctx = tree!(:person, flag: flag)
    if flag == :route, do: passing!(ctx.route)

    for row <- [ctx.others, ctx.nobody] do
      {:ok, _} = Projects.update_assignment_status(row, %{status: "done"})
    end

    {two, link} = subproject!(ctx.route, "Block two")
    [first, second, deep] = for n <- 1..3, do: person!(user!("step#{n}"))

    a = step!(two, "First", first)
    b = step!(two, "Second", second)
    {:ok, _} = Projects.add_dependency(b.uuid, a.uuid)
    {inner, inner_link} = subproject!(two, "Inner")
    c = step!(inner, "Deep", deep)

    inner_link = wait!(Projects.get_assignment(inner_link.uuid))
    link = wait!(Projects.get_assignment(link.uuid))
    {:ok, _} = Projects.add_dependency(link.uuid, ctx.block_link.uuid)
    Repo.delete_all(PhoenixKit.Activity.Entry)

    Map.merge(ctx, %{
      link: link,
      inner_link: inner_link,
      a: a,
      b: b,
      c: c,
      people: [first, second, deep]
    })
  end

  defp walk(conn, ctx, scope) do
    {:ok, lv, _} = conn |> put_test_scope(scope) |> live("/en/admin/projects/#{ctx.route.uuid}")
    render_click(lv, "toggle_subproject", %{"uuid" => ctx.block_link.uuid})
    render_click(lv, "complete", %{"uuid" => ctx.mine.uuid})
    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.mine.uuid, "done_note" => "Stone is in"})

    # The block's own dialog, for whoever may answer it.
    render_submit(lv, "next_up_confirm", %{
      "uuid" => ctx.block_link.uuid,
      "notes" => %{ctx.link.uuid => "Stone is in"}
    })
  end

  test "the last step of a block opens the next one, inner blocks too", %{conn: conn} do
    ctx = route!(:route)
    walk(conn, ctx, worker_scope(ctx.user))
    [first, second, deep] = ctx.people

    assert status(ctx.link) == "todo"
    assert status(ctx.a) == "todo"
    assert status(ctx.inner_link) == "todo"
    assert status(ctx.c) == "todo"
    assert status(ctx.b) == "waiting"

    for person <- [first, deep] do
      assert [notice] = notices(person)
      assert notice.metadata["note"] == "Stone is in"
    end

    assert notices(second) == []

    # Exactly those two were told it is their turn.
    assert Repo.aggregate(
             from(e in PhoenixKit.Activity.Entry, where: e.action == "projects.assignment_ready"),
             :count
           ) == 2
  end

  test "without the flag the steps inside stay waiting", %{conn: conn} do
    ctx = route!(:none)
    walk(conn, ctx, fake_scope(user_uuid: user!("admin").uuid))

    assert status(ctx.link) == "todo"
    for row <- [ctx.a, ctx.b, ctx.c], do: assert(status(row) == "waiting")
    for person <- ctx.people, do: assert(notices(person) == [])
  end

  test "with the strict order, a block released before its turn opens nothing" do
    ctx = route!(:route)

    {:ok, _} =
      PhoenixKitProjects.Features.set_flags(Projects.get_project(ctx.route.uuid), %{
        "strict_order" => true
      })

    {:ok, _} = Projects.update_assignment_status(ctx.link, %{status: "todo"})

    assert status(ctx.link) == "todo"
    for row <- [ctx.a, ctx.c], do: assert(status(row) == "waiting")
    for person <- ctx.people, do: assert(notices(person) == [])
  end

  test "a block released by hand opens the same way" do
    ctx = route!(:route)

    {:ok, _} = Projects.update_assignment_status(ctx.link, %{status: "todo"})

    assert status(ctx.a) == "todo"
    assert status(ctx.c) == "todo"
    assert status(ctx.b) == "waiting"
    assert [_] = notices(hd(ctx.people))
  end
end
