defmodule PhoenixKitProjects.Web.BlockNoticeTextTest do
  @moduledoc """
  A block with nobody on its own row: the dialog does not claim nobody is
  told, and the people of its first waiting steps are.

      route (flag):  task → block A (first → second)
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Members, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Dependency}
  alias PhoenixKitProjects.Test.Repo

  @nobody "Nobody is told"

  defp route(%{conn: conn} = context) do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    [a, b, c] = for n <- ~w(a b c), do: person!(user!(n), %{name: "Person #{n}"})
    root = fixture_project(%{"start_mode" => "immediate"})
    flag!(root)
    passing!(root)
    task = task!(root, "task", [{"person", a.uuid}], %{"status" => "todo"})
    {block, link} = subproject!(root, "A")
    first = task!(block, "first", [{"person", b.uuid}], %{"status" => "waiting"})
    second = task!(block, "second", [{"person", c.uuid}], %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(second.uuid, first.uuid)
    {:ok, _} = Projects.add_dependency(link.uuid, task.uuid)
    # A block behind an open task waits, as a route sets it up.
    Repo.update_all(from(r in Assignment, where: r.uuid == ^link.uuid),
      set: [status: "waiting"]
    )

    %{
      a: a,
      b: b,
      root: root,
      block: block,
      link: link,
      task: task,
      first: first,
      conn: put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
    }
  end

  defp page(ctx, conn \\ nil) do
    {:ok, lv, _} = live(conn || ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    lv
  end

  defp dialog(lv), do: lv |> element("[id^=next-up-form-]") |> render()

  defp notices(person) do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == "projects.assignment_ready" and e.target_uuid == ^person.user_uuid
      )
    )
  end

  test "the Done dialog claims nothing; the first step's people are told", context do
    ctx = route(context)
    lv = page(ctx)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})

    refute dialog(lv) =~ @nobody

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert [_] = notices(ctx.b)
  end

  test "\"can be started\" on the block tells them too", context do
    ctx = route(context)
    # Free, and kept waiting: no turn passed to it.
    Repo.delete_all(from(d in Dependency, where: d.assignment_uuid == ^ctx.link.uuid))
    lv = page(ctx)
    render_click(lv, "ask_ready", %{"uuid" => ctx.link.uuid})

    refute dialog(lv) =~ @nobody

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.link.uuid})
    assert [_] = notices(ctx.b)
  end

  test "a waiting block inside the block opens too, and its people are told", context do
    ctx = route(context)
    d = person!(user!("d"), %{name: "Person d"})
    {inner, inner_link} = subproject!(ctx.block, "Inner")
    task!(inner, "deep", [{"person", d.uuid}], %{"status" => "waiting"})

    Repo.update_all(from(r in Assignment, where: r.uuid == ^inner_link.uuid),
      set: [status: "waiting"]
    )

    lv = page(ctx)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})
    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert [_] = notices(d)
  end

  test "a task row with nobody on it says nobody is told", context do
    ctx = route(context)
    next = task!(ctx.root, "next", [], %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(next.uuid, ctx.task.uuid)
    lv = page(ctx)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})

    assert dialog(lv) =~ @nobody
  end

  # Closes their own task, and may not decide about anyone else's: the turn
  # passes all the same.
  defp member_under_managers(ctx, context) do
    root = Projects.get_project(ctx.root.uuid)

    {:ok, _} =
      Projects.update_project(root, %{
        "settings" => Map.put(root.settings, "authz", %{"update_status" => "managers"})
      })

    {:ok, _} = Members.add_member(ctx.root, ctx.a.user_uuid, role: "member")

    put_test_scope(
      context.conn,
      fake_scope(user_uuid: ctx.a.user_uuid, permissions: [], roles: [])
    )
  end

  # A task after `ctx.task`, on `person`, behind it.
  defp next_task(ctx, person) do
    next = task!(ctx.root, "next", [{"person", person.uuid}], %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(next.uuid, ctx.task.uuid)
    next
  end

  defp complete(ctx, conn) do
    lv = page(ctx, conn)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})
    lv
  end

  defp row(next), do: "#next-up-task-#{next.uuid}"

  test "a row not theirs to decide still starts, and says so", context do
    ctx = route(context)
    d = person!(user!("d"), %{name: "Person d"})
    next = next_task(ctx, d)
    ready = task!(ctx.root, "already", [{"person", d.uuid}], %{"status" => "todo"})
    {:ok, _} = Projects.add_dependency(ready.uuid, ctx.task.uuid)
    lv = complete(ctx, member_under_managers(ctx, context))
    html = dialog(lv)

    assert has_element?(lv, row(next), "Starts when you confirm")
    # One that can be started already is not announced as going to.
    assert has_element?(lv, row(ready))
    refute has_element?(lv, row(ready), "Starts when you confirm")
    refute has_element?(lv, row(ready), "Kept idle")

    assert html =~ "Starts when you confirm — not yours to decide."
    refute html =~ "Kept idle"
    refute html =~ "line-through"

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert Projects.get_assignment(next.uuid).status == "todo"
    assert notices(d) != []
    assert [_] = notices(ctx.b)
  end

  test "one that was let go once stays put, and says so", context do
    ctx = route(context)
    d = person!(user!("d"), %{name: "Person d"})
    next = next_task(ctx, d)

    PhoenixKitProjects.Activity.log("projects.assignment_made_idle",
      resource_type: "assignment",
      resource_uuid: next.uuid,
      tell: false,
      metadata: %{}
    )

    lv = complete(ctx, member_under_managers(ctx, context))

    assert has_element?(lv, row(next), "Kept idle — nobody is notified.")
    refute has_element?(lv, row(next), "Starts when you confirm")

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert Projects.get_assignment(next.uuid).status == "waiting"
    assert notices(d) == []
  end

  describe "the Done's note" do
    defp note_of(person), do: Enum.map(notices(person), & &1.metadata["note"])

    test "reaches the next rows the viewer cannot release, released now or before", context do
      ctx = route(context)
      d = person!(user!("d"), %{name: "Person d"})
      e = person!(user!("e"), %{name: "Person e"})
      next_task(ctx, d)
      ready = task!(ctx.root, "already", [{"person", e.uuid}], %{"status" => "todo"})
      {:ok, _} = Projects.add_dependency(ready.uuid, ctx.task.uuid)
      lv = complete(ctx, member_under_managers(ctx, context))

      render_submit(lv, "next_up_confirm", %{
        "uuid" => ctx.task.uuid,
        "done_note" => "Key is at the door"
      })

      assert note_of(d) == ["Key is at the door"]
      assert note_of(e) == ["Key is at the door"]
    end

    test "a comment forged for a row the viewer may not comment on is not sent", context do
      ctx = route(context)
      d = person!(user!("d"), %{name: "Person d"})
      next = next_task(ctx, d)
      {:ok, _} = Features.set_flags(ctx.root, %{"discussions" => false})
      lv = complete(ctx, member_under_managers(ctx, context))

      render_submit(lv, "next_up_confirm", %{
        "uuid" => ctx.task.uuid,
        "notes" => %{next.uuid => "forged"}
      })

      assert Projects.get_assignment(next.uuid).status == "todo"
      assert note_of(d) == [nil]
    end
  end

  describe "\"Starts when you confirm\"" do
    test "is not said of a row something above still holds", context do
      ctx = route(context)
      lv_conn = member_under_managers(ctx, context)
      {:ok, _} = Members.add_member(ctx.block, ctx.a.user_uuid, role: "member")
      outer = task!(ctx.root, "outer", [], %{"status" => "todo"})
      {:ok, _} = Projects.add_dependency(ctx.link.uuid, outer.uuid)
      {:ok, _} = Projects.update_assignment_status(ctx.first, %{status: "todo"})

      {:ok, _} =
        Projects.update_assignment_form(Projects.get_assignment(ctx.first.uuid), %{
          "assignees" => [{"person", ctx.a.uuid}]
        })

      second = Enum.find(Projects.list_assignments(ctx.block.uuid), &(&1.uuid != ctx.first.uuid))

      {:ok, _} =
        Projects.update_project(Projects.get_project(ctx.block.uuid), %{
          "settings" => %{"authz" => %{"update_status" => "managers"}}
        })

      lv = page(ctx, lv_conn)
      render_click(lv, "toggle_subproject", %{"uuid" => ctx.link.uuid})
      render_click(lv, "complete", %{"uuid" => ctx.first.uuid})

      assert has_element?(lv, row(second))
      refute has_element?(lv, row(second), "Starts when you confirm")
    end
  end
end
