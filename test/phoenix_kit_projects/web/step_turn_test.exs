defmodule PhoenixKitProjects.Web.StepTurnTest do
  @moduledoc """
  Under `assignee_access` the turn passes to ordinary steps too, whoever
  closes and wherever. Where a dialog offers the rows a Done unlocked, its
  answer decides; where none does, the steps that waited only for it are
  released and their people told.

      route (flag)
        block A:  s1 → s2
        tail      (after block A)
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{ApiKeys, Members, Projects}
  alias PhoenixKitProjects.Test.Repo

  defp step!(project, title, person, status),
    do: task!(project, title, [{"person", person.uuid}], %{"status" => status})

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    row
  end

  defp route(context) do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    [a, b, c] = for n <- ~w(a b c), do: person!(user!(n))
    root = fixture_project(%{"start_mode" => "immediate"})
    if Map.get(context, :flag, true), do: flag!(root)
    {block, link} = subproject!(root, "A")
    s1 = step!(block, "s1", a, "todo")
    s2 = block |> step!("s2", b, "waiting") |> after!(s1)
    tail = root |> step!("tail", c, "waiting") |> after!(link)
    admin_user = user!("admin")
    admin = fake_scope(user_uuid: admin_user.uuid)

    %{
      a: a,
      b: b,
      c: c,
      root: root,
      block: block,
      link: Projects.get_assignment(link.uuid),
      s1: s1,
      s2: s2,
      tail: tail,
      admin_uuid: admin_user.uuid,
      conn: put_test_scope(context.conn, admin)
    }
  end

  defp status(row), do: Projects.get_assignment(row.uuid).status

  defp notices(person) do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == "projects.assignment_ready" and e.target_uuid == ^person.user_uuid
      )
    )
  end

  # The route's page with the block open.
  defp root_page(ctx) do
    {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    render_click(lv, "toggle_subproject", %{"uuid" => ctx.link.uuid})
    lv
  end

  # A row of the dialog, by its comment field.
  defp offered?(lv, row),
    do: has_element?(lv, "[id^=next-up-form-] [name='notes[#{row.uuid}]']")

  defp confirm(lv, row, params \\ %{}),
    do: render_submit(lv, "next_up_confirm", Map.put(params, "uuid", row.uuid))

  # Each way of closing a step; a dialog it opens for that step is confirmed
  # as it stands.
  defp close(:expanded, ctx, row) do
    lv = root_page(ctx)
    render_click(lv, "complete", %{"uuid" => row.uuid})
    confirm(lv, row)
    lv
  end

  defp close(:status_menu, ctx, row) do
    lv = root_page(ctx)

    render_click(lv, "set_status", %{"uuid" => row.uuid, "status" => "done", "from" => "todo"})
    confirm(lv, row)
    lv
  end

  defp close(:typed_list, ctx, row) do
    lv = root_page(ctx)
    render_click(lv, "outline_tick", %{"id" => row.uuid, "done" => true})
    confirm(lv, row)
    lv
  end

  # The task window asks the page under it to run the step.
  defp close(:task_window, ctx, row) do
    lv = root_page(ctx)

    send(
      lv.pid,
      {:projects, :intent,
       %{
         event: "complete",
         uuid: row.uuid,
         user_uuid: ctx.admin_uuid
       }}
    )

    render(lv)
    confirm(lv, row)
    lv
  end

  defp close(:api, _, row) do
    boss = PhoenixKitProjects.Test.Access.grant_projects!(user!("boss"))
    project = Projects.get_project(row.project_uuid)

    {:ok, _key, token} =
      ApiKeys.create(
        project,
        %{"name" => "Runner", "role" => "member", "scopes" => ["tasks:read", "status:write"]},
        actor_uuid: boss.uuid
      )

    Phoenix.ConnTest.build_conn()
    |> Plug.Conn.put_req_header("authorization", "Bearer #{token}")
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> post("/api/projects/v1/tasks/#{row.uuid}/complete", "{}")
    |> json_response(200)
  end

  # A write with no page at all: a script, the edit form, a tick rule.
  defp close(:write, _, row), do: finish!(row)

  defp finish!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.complete_assignment(row, nil)
    Projects.recompute_project_completion(row.project_uuid)
  end

  defp reopen!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.reopen_assignment(row)
    Projects.recompute_project_completion(row.project_uuid)
  end

  @paths [:expanded, :status_menu, :typed_list, :task_window, :api, :write]

  for path <- @paths do
    test "#{path}: the next step of the block is released and told once", context do
      ctx = route(context)

      close(unquote(path), ctx, ctx.s1)

      assert status(ctx.s1) == "done"
      assert status(ctx.s2) == "todo"
      assert [_] = notices(ctx.b)
    end
  end

  for path <- [:api, :write] do
    test "#{path}: a step that follows a block is released when the block closes", context do
      ctx = route(context)

      close(unquote(path), ctx, ctx.s1)
      close(unquote(path), ctx, ctx.s2)

      assert status(ctx.link) == "done"
      assert status(ctx.tail) == "todo"
      assert [_] = notices(ctx.c)
    end
  end

  for path <- [:expanded, :status_menu, :typed_list, :task_window] do
    test "#{path}: the step that follows a block waits for the block's dialog", context do
      ctx = route(context)
      finish!(ctx.s1)

      lv = close(unquote(path), ctx, ctx.s2)

      assert status(ctx.link) == "done"
      assert offered?(lv, ctx.tail)
      assert status(ctx.tail) == "waiting"
      assert notices(ctx.c) == []

      confirm(lv, ctx.link)
      assert status(ctx.tail) == "todo"
      assert [_] = notices(ctx.c)
    end
  end

  describe "the dialog's answer" do
    setup context, do: route(context)

    test "the expanded block's Done dialog names the next step", ctx do
      lv = root_page(ctx)
      render_click(lv, "complete", %{"uuid" => ctx.s1.uuid})

      assert offered?(lv, ctx.s2)
    end

    test "\"keep idle\" holds it", ctx do
      lv = root_page(ctx)
      render_click(lv, "complete", %{"uuid" => ctx.s1.uuid})
      render_click(lv, "next_up_toggle_idle", %{"uuid" => ctx.s2.uuid})
      confirm(lv, ctx.s1)

      assert status(ctx.s1) == "done"
      assert status(ctx.s2) == "waiting"
      assert notices(ctx.b) == []
    end

    test "Cancel writes nothing", ctx do
      lv = root_page(ctx)
      render_click(lv, "complete", %{"uuid" => ctx.s1.uuid})
      render_click(lv, "next_up_close", %{})

      assert status(ctx.s1) == "todo"
      assert status(ctx.s2) == "waiting"
      assert notices(ctx.b) == []
    end

    test "Cancel on the block's dialog holds what follows the block", ctx do
      finish!(ctx.s1)
      lv = close(:expanded, ctx, ctx.s2)
      render_click(lv, "next_up_close", %{})

      assert status(ctx.tail) == "waiting"
      assert notices(ctx.c) == []
    end

    test "a step the dialog never listed is released with the Done's comment", ctx do
      lv = root_page(ctx)
      render_click(lv, "complete", %{"uuid" => ctx.s1.uuid})
      late = ctx.block |> step!("late", ctx.c, "waiting") |> after!(ctx.s1)

      confirm(lv, ctx.s1, %{"done_note" => "Key is under the mat"})

      assert status(late) == "todo"
      assert [notice] = notices(ctx.c)
      assert notice.metadata["note"] == "Key is under the mat"
    end
  end

  # Someone with a role in the block only: no dialog about the parent's rows
  # ever opens for them, so what follows the block is released at once.
  test "the Done's comment reaches the step that follows the block in another project", ctx0 do
    ctx = route(ctx0)
    member = user!("member")
    {:ok, _} = Members.add_member(ctx.block, member.uuid, role: "member")

    conn =
      put_test_scope(ctx0.conn, fake_scope(user_uuid: member.uuid, permissions: [], roles: []))

    {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.block.uuid}")
    render_click(lv, "complete", %{"uuid" => ctx.s1.uuid})
    # Closed by someone else while the dialog stands: this Done now ends the block.
    finish!(ctx.s2)
    confirm(lv, ctx.s1, %{"done_note" => "Key is under the mat"})

    assert status(ctx.tail) == "todo"
    assert [notice] = notices(ctx.c)
    assert notice.metadata["note"] == "Key is under the mat"
  end

  test "and the first step of a block that follows the block", ctx0 do
    ctx = route(ctx0)
    {after_a, after_link} = subproject!(ctx.root, "B")
    b1 = step!(after_a, "b1", ctx.a, "waiting")
    {:ok, _} = Projects.add_dependency(after_link.uuid, ctx.link.uuid)
    member = user!("member")
    {:ok, _} = Members.add_member(ctx.block, member.uuid, role: "member")

    conn =
      put_test_scope(ctx0.conn, fake_scope(user_uuid: member.uuid, permissions: [], roles: []))

    {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.block.uuid}")
    render_click(lv, "complete", %{"uuid" => ctx.s1.uuid})
    finish!(ctx.s2)
    confirm(lv, ctx.s1, %{"done_note" => "Key is under the mat"})

    assert status(b1) == "todo"
    assert Enum.any?(notices(ctx.a), &(&1.metadata["note"] == "Key is under the mat"))
  end

  describe "a block a person holds" do
    setup context, do: route(context)

    test "a step closed inside it releases and tells nobody", ctx do
      {:ok, _} = Projects.update_assignment_status(ctx.link, %{status: "waiting"})

      close(:write, ctx, ctx.s1)

      assert status(ctx.s2) == "waiting"
      assert notices(ctx.b) == []
    end

    test "nor inside a block within it", ctx do
      {inner, inner_link} = subproject!(ctx.block, "B")
      i1 = step!(inner, "i1", ctx.a, "todo")
      i2 = inner |> step!("i2", ctx.b, "waiting") |> after!(i1)
      {:ok, _} = Projects.update_assignment_status(ctx.link, %{status: "waiting"})
      assert status(inner_link) == "todo"

      close(:write, ctx, i1)

      assert status(i2) == "waiting"
    end

    test "a block within it that comes due is not opened", ctx do
      {inner, inner_link} = subproject!(ctx.block, "B")
      i1 = step!(inner, "i1", ctx.c, "waiting")
      after!(inner_link, ctx.s1)
      {:ok, _} = Projects.update_assignment_status(ctx.link, %{status: "waiting"})

      close(:write, ctx, ctx.s1)

      assert status(i1) == "waiting"
      assert notices(ctx.c) == []
    end
  end

  describe "what stays" do
    setup context, do: route(context)

    # The module has no bulk status move; one write closing several rows is
    # the tick of a task with subtasks.
    test "one write closing several rows tells a person once", ctx do
      sub = subtask!(ctx.s1, "sub", [{"person", ctx.a.uuid}])
      s3 = ctx.block |> step!("s3", ctx.b, "waiting") |> after!(sub)

      finish!(ctx.s1)

      assert status(sub) == "done"
      assert status(ctx.s2) == "todo"
      assert status(s3) == "todo"
      assert [notice] = notices(ctx.b)
      assert notice.metadata["more"] == 1
    end

    @tag flag: false
    test "without the flag too, a ready step hears \"your turn\" again after rework", ctx do
      {:ok, _} =
        ctx.s2.uuid
        |> Projects.get_assignment()
        |> Projects.update_assignment_status(%{status: "todo"})

      finish!(ctx.s1)
      before = length(notices(ctx.b))
      reopen!(ctx.s1)
      finish!(ctx.s1)

      assert length(notices(ctx.b)) == before + 1
    end

    test "two predecessors: the second releases it", ctx do
      s0 = step!(ctx.block, "s0", ctx.a, "todo")
      after!(ctx.s2, s0)

      finish!(ctx.s1)
      assert status(ctx.s2) == "waiting"

      finish!(s0)
      assert status(ctx.s2) == "todo"
      assert [_] = notices(ctx.b)
    end

    # The step stays released. Its people hear "your turn" again, as for any
    # ready step whose predecessor was reworked, flag or not.
    test "reopening and closing again releases nothing twice", ctx do
      close(:api, ctx, ctx.s1)
      reopen!(ctx.s1)
      finish!(ctx.s1)

      assert status(ctx.s2) == "todo"

      assert [_] =
               Repo.all(
                 from(e in PhoenixKit.Activity.Entry,
                   where:
                     e.action == "projects.assignment_made_ready" and
                       e.resource_uuid == ^ctx.s2.uuid
                 )
               )
    end

    test "a step a person put back to waiting stays", ctx do
      finish!(ctx.s1)
      lv = root_page(ctx)
      render_click(lv, "make_idle", %{"uuid" => ctx.s2.uuid})

      reopen!(ctx.s1)
      finish!(ctx.s1)

      assert status(ctx.s2) == "waiting"
      assert [_] = notices(ctx.b)
    end

    @tag flag: false
    test "without the flag nothing is released", ctx do
      finish!(ctx.s1)
      assert status(ctx.s2) == "waiting"
      assert notices(ctx.b) == []
    end

    @tag flag: false
    test "without the flag the expanded block's dialog is as before", ctx do
      lv = root_page(ctx)
      render_click(lv, "complete", %{"uuid" => ctx.s1.uuid})

      refute offered?(lv, ctx.s2)
    end
  end
end
