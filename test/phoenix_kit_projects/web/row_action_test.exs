defmodule PhoenixKitProjects.Web.RowActionTest do
  @moduledoc "The Start / Done button on a task's row."

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKitProjects.{Features, Projects}

  import PhoenixKitProjects.AssigneeFixtures

  defp show(conn, project), do: live(conn, "/en/admin/projects/#{project.uuid}")

  defp status(row), do: Projects.get_assignment(row.uuid).status

  setup %{conn: conn} do
    project = fixture_project(%{"start_mode" => "immediate"})
    %{conn: put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid)), project: project}
  end

  test "Start moves a task to in progress, then the row offers Done", ctx do
    row = task!(ctx.project, "Measure")
    {:ok, view, _} = show(ctx.conn, ctx.project)

    assert has_element?(view, "#row-start-#{row.uuid}")
    refute has_element?(view, "#row-done-#{row.uuid}")

    view |> element("#row-start-#{row.uuid}") |> render_click()
    assert status(row) == "in_progress"

    view |> element("#row-done-#{row.uuid}") |> render_click()

    if has_element?(view, "#next-up-form-#{ctx.project.uuid}"),
      do: view |> form("#next-up-form-#{ctx.project.uuid}") |> render_submit()

    assert status(row) == "done"
    refute has_element?(view, "#row-done-#{row.uuid}")
    refute has_element?(view, "#row-start-#{row.uuid}")
  end

  test "held back, the button is off and says why", ctx do
    row =
      task!(ctx.project, "Measure", [], %{}, checks: [%{"phase" => "start", "title" => "Keys"}])

    {:ok, view, _} = show(ctx.conn, ctx.project)

    assert has_element?(view, "#row-start-#{row.uuid}[disabled][aria-describedby]")
    assert has_element?(view, "#row-step-hint-#{row.uuid}", "tick 1 condition")
  end

  test "without the in-progress step there is Done only", ctx do
    {:ok, project} = Features.set_flags(ctx.project, %{"in_progress" => false})
    row = task!(project, "Measure")
    {:ok, view, _} = show(ctx.conn, project)

    assert has_element?(view, "#row-done-#{row.uuid}")
    refute has_element?(view, "#row-start-#{row.uuid}")
  end

  test "a template has no buttons", %{conn: conn} do
    template = fixture_template()
    row = task!(template, "Measure")
    {:ok, view, _} = live(conn, "/en/admin/projects/templates/#{template.uuid}")

    refute has_element?(view, "#row-start-#{row.uuid}")
    refute has_element?(view, "#row-done-#{row.uuid}")
  end

  test "drawn only on the rows the viewer may move, expanded blocks included", %{conn: conn} do
    ctx = tree!(:person, flag: :route)
    conn = put_test_scope(conn, worker_scope(ctx.user))
    {:ok, view, _} = show(conn, ctx.route)
    render_click(view, "toggle_subproject", %{"uuid" => ctx.block_link.uuid})

    assert has_element?(view, "#row-start-#{ctx.mine.uuid}")
    refute has_element?(view, "#row-start-#{ctx.others.uuid}")
    refute has_element?(view, "#row-start-#{ctx.root_task.uuid}")

    view |> element("#row-start-#{ctx.mine.uuid}") |> render_click()
    assert status(ctx.mine) == "in_progress"
  end
end
