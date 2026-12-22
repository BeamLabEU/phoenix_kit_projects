defmodule PhoenixKitProjects.Web.BlockNoticeTextTest do
  @moduledoc """
  The dialog's row for a block with nobody on the row itself says who is
  told: the people of its first waiting steps, not "nobody".

      route (flag):  task → block A (first → second)
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Members, Projects}
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitStaff.Schemas.Department

  @nobody "Nobody is told"

  defp route(%{conn: conn} = context) do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    [a, b, c] = for n <- ~w(a b c), do: person!(user!(n), %{name: "Person #{n}"})
    root = fixture_project(%{"start_mode" => "immediate"})
    flag!(root)
    task = task!(root, "task", [{"person", a.uuid}], %{"status" => "todo"})
    {block, link} = subproject!(root, "A")
    keys = Map.get(context, :first, fn _ -> [{"person", b.uuid}] end).(%{b: b})
    first = task!(block, "first", keys, %{"status" => "waiting"})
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

  test "the Done dialog names the people of the block's first step", context do
    ctx = route(context)
    lv = page(ctx)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})

    # The first step's people and no more: the second step still waits.
    assert dialog(lv) =~ "The people of the first step are told: Person b</span>"
    refute dialog(lv) =~ @nobody

    # What it says is what happens.
    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert [_] = notices(ctx.b)
  end

  test "so does \"can be started\" on the block", context do
    ctx = route(context)
    {:ok, _} = Projects.remove_dependency(ctx.link.uuid, ctx.task.uuid)
    lv = page(ctx)
    render_click(lv, "ask_ready", %{"uuid" => ctx.link.uuid})

    assert dialog(lv) =~ "The people of the first step are told: Person b"
    refute dialog(lv) =~ @nobody

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.link.uuid})
    assert [_] = notices(ctx.b)
  end

  test "so does the dialog of a finished block, for the block that follows", context do
    ctx = route(context)
    d = person!(user!("d"), %{name: "Person d"})
    {after_a, after_link} = subproject!(ctx.root, "B")
    task!(after_a, "next", [{"person", d.uuid}], %{"status" => "waiting"})
    {:ok, _} = Projects.add_dependency(after_link.uuid, ctx.link.uuid)

    Repo.update_all(from(r in Assignment, where: r.uuid == ^after_link.uuid),
      set: [status: "waiting"]
    )

    # Block A with its first step done: closing the second ends it.
    Projects.complete_assignment(Projects.get_assignment(ctx.task.uuid), nil)
    Projects.complete_assignment(Projects.get_assignment(ctx.first.uuid), nil)
    second = Enum.find(Projects.list_assignments(ctx.block.uuid), &(&1.uuid != ctx.first.uuid))

    lv = page(ctx)
    render_click(lv, "toggle_subproject", %{"uuid" => ctx.link.uuid})
    render_click(lv, "complete", %{"uuid" => second.uuid})
    render_submit(lv, "next_up_confirm", %{"uuid" => second.uuid})

    assert dialog(lv) =~ "The people of the first step are told: Person d</span>"
    assert notices(d) == []

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.link.uuid})
    assert [_] = notices(d)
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
    assert dialog(lv) =~ "Person b, Person d"

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert [_] = notices(d)
  end

  @tag first: &__MODULE__.department/1
  test "a first step on a department only names the department", context do
    ctx = route(context)
    lv = page(ctx)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})

    assert dialog(lv) =~ "The people of the first step are told: Assembly shop"
  end

  @tag first: &__MODULE__.nobody/1
  test "a first step with nobody on it: nobody is told", context do
    ctx = route(context)
    lv = page(ctx)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})

    assert dialog(lv) =~ @nobody
    refute dialog(lv) =~ "The people of the first step"
  end

  test "the viewer alone on the first step is told it is theirs", context do
    ctx = route(context)
    admin = person!(user!("boss"), %{name: "Boss"})

    {:ok, _} =
      Projects.update_assignment_form(Projects.get_assignment(ctx.first.uuid), %{
        "assignees" => [{"person", admin.uuid}]
      })

    conn = put_test_scope(context.conn, fake_scope(user_uuid: admin.user_uuid))
    lv = page(ctx, conn)
    render_click(lv, "complete", %{"uuid" => ctx.task.uuid})

    assert dialog(lv) =~ "Nobody else is told — the first step is yours."
  end

  test "a block the strict order still holds: released by hand, nothing is claimed", context do
    ctx = route(context)
    {:ok, _} = Features.set_flags(ctx.root, %{"strict_order" => true})
    lv = page(ctx)
    render_click(lv, "ask_ready", %{"uuid" => ctx.link.uuid})

    refute dialog(lv) =~ @nobody
    refute dialog(lv) =~ "The people of the first step"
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

  test "a row not theirs to decide still starts, and says who is told", context do
    ctx = route(context)
    d = person!(user!("d"), %{name: "Person d"})
    next = next_task(ctx, d)
    lv = complete(ctx, member_under_managers(ctx, context))
    html = dialog(lv)

    assert html =~ "Starts when you confirm — not yours to decide."
    assert html =~ "Told: Person d"
    assert html =~ "The people of the first step are told: Person b</span>"
    refute html =~ "Kept idle"
    refute html =~ "line-through"

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert Projects.get_assignment(next.uuid).status == "todo"
    assert [_] = notices(d)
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

    assert dialog(lv) =~ "Kept idle — nobody is notified."
    refute dialog(lv) =~ "Told: Person d"

    render_submit(lv, "next_up_confirm", %{"uuid" => ctx.task.uuid})
    assert Projects.get_assignment(next.uuid).status == "waiting"
    assert notices(d) == []
  end

  @tag first: &__MODULE__.with_leaver/1
  test "someone who would not be told is not named", context do
    ctx = route(context)
    lv = complete(ctx, ctx.conn)

    # The line ends at b. (The leaver's name shows elsewhere on the form, as
    # whoever the fixture says created the task.)
    assert dialog(lv) =~ "The people of the first step are told: Person b</span>"
  end

  def with_leaver(%{b: b}) do
    gone = person!(user!("gone"), %{name: "Person gone", status: "inactive"})
    [{"person", b.uuid}, {"person", gone.uuid}]
  end

  def department(%{b: b}) do
    dept = Repo.insert!(%Department{name: "Assembly shop"})

    Repo.update!(Ecto.Changeset.change(b, primary_department_uuid: dept.uuid))
    [{"department", dept.uuid}]
  end

  def nobody(_), do: []
end
