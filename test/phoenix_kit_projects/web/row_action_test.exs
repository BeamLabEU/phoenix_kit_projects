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

    assert has_element?(view, "#row-start-#{dom(view, row)}")
    refute has_element?(view, "#row-done-#{dom(view, row)}")

    view |> element("#row-start-#{dom(view, row)}") |> render_click()
    assert status(row) == "in_progress"

    view |> element("#row-done-#{dom(view, row)}") |> render_click()

    if has_element?(view, "#next-up-form-#{ctx.project.uuid}"),
      do: view |> form("#next-up-form-#{ctx.project.uuid}") |> render_submit()

    assert status(row) == "done"
    refute has_element?(view, "#row-done-#{dom(view, row)}")
    refute has_element?(view, "#row-start-#{dom(view, row)}")
  end

  test "held back, the button is off and says why", ctx do
    row =
      task!(ctx.project, "Measure", [], %{}, checks: [%{"phase" => "start", "title" => "Keys"}])

    {:ok, view, _} = show(ctx.conn, ctx.project)

    assert has_element?(view, "#row-start-#{dom(view, row)}[disabled][aria-describedby]")
    assert has_element?(view, "#row-step-hint-#{dom(view, row)}", "tick 1 condition")
  end

  test "without the in-progress step there is Done only", ctx do
    {:ok, project} = Features.set_flags(ctx.project, %{"in_progress" => false})
    row = task!(project, "Measure")
    {:ok, view, _} = show(ctx.conn, project)

    assert has_element?(view, "#row-done-#{dom(view, row)}")
    refute has_element?(view, "#row-start-#{dom(view, row)}")
  end

  test "a template has no buttons", %{conn: conn} do
    template = fixture_template()
    row = task!(template, "Measure")
    {:ok, view, _} = live(conn, "/en/admin/projects/templates/#{template.uuid}")

    refute has_element?(view, "#row-start-#{dom(view, row)}")
    refute has_element?(view, "#row-done-#{dom(view, row)}")
  end

  test "drawn only on the rows the viewer may move, expanded blocks included", %{conn: conn} do
    ctx = tree!(:person, flag: :route)
    conn = put_test_scope(conn, worker_scope(ctx.user))
    {:ok, view, _} = show(conn, ctx.route)
    render_click(view, "toggle_subproject", %{"uuid" => ctx.block_link.uuid})

    assert has_element?(view, "#row-start-#{dom(view, ctx.mine)}")
    refute has_element?(view, "#row-start-#{dom(view, ctx.others)}")
    refute has_element?(view, "#row-start-#{dom(view, ctx.root_task)}")

    view |> element("#row-start-#{dom(view, ctx.mine)}") |> render_click()
    assert status(ctx.mine) == "in_progress"
  end
end
