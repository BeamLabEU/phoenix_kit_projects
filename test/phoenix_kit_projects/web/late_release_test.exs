defmodule PhoenixKitProjects.Web.LateReleaseTest do
  @moduledoc """
  The "what comes next?" dialog stood open while one of the steps it offers was
  held again by the strict order: the Done is written, and that step stays
  waiting, as one kept idle does.

      x ─┐
      y ─┴→ z          x → free
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Projects}
  alias PhoenixKitProjects.Web.ProjectShowLive

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    admin = user!("admin")
    root = fixture_project(%{"start_mode" => "immediate"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => true})
    {:ok, root} = Projects.start_project(root)
    {:ok, root: root, conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid))}
  end

  defp step!(project, title, status), do: task!(project, title, [], %{"status" => status})

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    row
  end

  defp set!(row, status),
    do: {:ok, _} = row |> fresh() |> Projects.update_assignment_status(%{status: status})

  defp fresh(row), do: Projects.get_assignment(row.uuid)
  defp status(row), do: fresh(row).status

  defp page(ctx, project) do
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{project.uuid}")
    view
  end

  # Somebody picked in the dialog for `row`.
  defp pick!(view, row, person) do
    send(
      view.pid,
      {PhoenixKitWeb.Components.PeoplePicker, ProjectShowLive.row_picker_id(row.uuid),
       {:changed, [{"person", person.uuid}]}}
    )

    render(view)
  end

  defp people(row), do: row |> fresh() |> PhoenixKitProjects.AssigneeSet.keys()

  test "a step another one holds again stays waiting; the Done and the rest are written", ctx do
    [x, y] = for title <- ~w(x y), do: step!(ctx.root, title, "todo")
    z = ctx.root |> step!("z", "waiting") |> after!(x) |> after!(y)
    free = ctx.root |> step!("free", "waiting") |> after!(x)
    set!(y, "done")
    set!(z, "waiting")
    olga = person!(user!("olga"))

    view = page(ctx, ctx.root)
    render_click(view, "complete", %{"uuid" => x.uuid})
    assert has_element?(view, "#project-next-up-#{ctx.root.uuid}", "z")
    pick!(view, z, olga)
    pick!(view, free, olga)
    set!(y, "in_progress")
    render_submit(view, "next_up_confirm", %{"uuid" => x.uuid})

    assert status(x) == "done"
    assert status(free) == "todo"
    assert people(free) == [{"person", olga.uuid}]
    assert status(z) == "waiting"
    assert people(z) == []
    refute_activity_logged("projects.assignment_made_ready", resource_uuid: z.uuid)
    assert render(view) =~ "1 task can be started now."
  end

  test "what the Done itself closes holds nothing: a parent with its last subtask", ctx do
    parent = step!(ctx.root, "parent", "todo")
    x = subtask!(parent, "x")
    z = ctx.root |> step!("z", "waiting") |> after!(parent)

    view = page(ctx, ctx.root)
    render_click(view, "complete", %{"uuid" => x.uuid})
    render_submit(view, "next_up_confirm", %{"uuid" => x.uuid})
    assert status(parent) == "done"
    assert status(z) == "todo"
  end

  test "after a block that finished by itself too", ctx do
    {block, link} = subproject!(ctx.root, "Block")
    x = step!(block, "x", "todo")
    y = step!(ctx.root, "y", "todo")
    z = ctx.root |> step!("z", "waiting") |> after!(link) |> after!(y)
    set!(y, "done")
    set!(z, "waiting")

    view = page(ctx, block)
    render_click(view, "complete", %{"uuid" => x.uuid})
    render_submit(view, "next_up_confirm", %{"uuid" => x.uuid})
    assert has_element?(view, "#project-next-up-#{block.uuid}", "z")
    set!(y, "in_progress")
    render_submit(view, "next_up_confirm", %{"uuid" => link.uuid})
    assert status(link) == "done"
    assert status(z) == "waiting"
  end

  test "without the strict order it is released, as before", ctx do
    {:ok, _} = Features.set_flags(ctx.root, %{"strict_order" => false})
    [x, y] = for title <- ~w(x y), do: step!(ctx.root, title, "todo")
    z = ctx.root |> step!("z", "waiting") |> after!(x) |> after!(y)
    set!(y, "done")
    set!(z, "waiting")

    view = page(ctx, ctx.root)
    render_click(view, "complete", %{"uuid" => x.uuid})
    set!(y, "in_progress")
    render_submit(view, "next_up_confirm", %{"uuid" => x.uuid})
    assert status(z) == "todo"
  end
end
