defmodule PhoenixKitProjects.Web.RowActionTest do
  @moduledoc """
  The Start / Done button on a task's row: drawn only where the strict order
  or Done without questions acts on the row's project, there or above.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKitProjects.{Features, Projects}

  import PhoenixKitProjects.AssigneeFixtures

  defp show(conn, project), do: live(conn, "/en/admin/projects/#{project.uuid}")

  defp status(row), do: Projects.get_assignment(row.uuid).status

  defp flags!(project, flags) do
    {:ok, project} = Features.set_flags(project, flags)
    project
  end

  defp button?(view, row),
    do:
      has_element?(view, "#row-start-#{dom(view, row)}") or
        has_element?(view, "#row-done-#{dom(view, row)}")

  setup %{conn: conn} do
    project =
      %{"start_mode" => "immediate"} |> fixture_project() |> flags!(%{"strict_order" => true})

    %{conn: put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid)), project: project}
  end

  describe "where it is drawn" do
    test "with every switch off a row has no button; its status opens the choices", ctx do
      project = fixture_project(%{"start_mode" => "immediate"})
      # Else a block's row follows its tasks and never has a button.
      project = flags!(project, %{"subproject_auto" => false})
      todo = task!(project, "Plain")
      started = task!(project, "Started", [], %{"status" => "in_progress"})
      {block, link} = subproject!(project, "Block")
      inside = task!(block, "Inside")
      {:ok, view, _} = show(ctx.conn, project)
      render_click(view, "toggle_subproject", %{"uuid" => link.uuid})

      for row <- [todo, started, link, inside], do: refute(button?(view, row))
      assert has_element?(view, "#row-status-pop-#{dom(view, todo)}")
    end

    test "conditions alone bring no button, only what is left to tick", ctx do
      project = fixture_project(%{"start_mode" => "immediate"})

      row =
        task!(project, "Measure", [], %{}, checks: [%{"phase" => "start", "title" => "Keys"}])

      {:ok, view, _} = show(ctx.conn, project)

      refute button?(view, row)
      assert has_element?(view, "#row-step-hint-#{dom(view, row)}", "tick 1 condition")
    end

    for flag <- ~w(strict_order quick_done) do
      test "#{flag} draws it, on a project where no task waits on another too", ctx do
        project =
          %{"start_mode" => "immediate"}
          |> fixture_project()
          |> flags!(%{unquote(flag) => true})

        row = task!(project, "Alone")
        {:ok, view, _} = show(ctx.conn, project)

        assert button?(view, row)
      end

      test "#{flag} of the project above draws it on an open block's rows, and on the block's page",
           ctx do
        project =
          %{"start_mode" => "immediate"}
          |> fixture_project()
          |> flags!(%{unquote(flag) => true})

        {block, link} = subproject!(project, "Block")
        row = task!(block, "Inside")

        {:ok, view, _} = show(ctx.conn, project)
        render_click(view, "toggle_subproject", %{"uuid" => link.uuid})
        assert button?(view, row)

        {:ok, view, _} = show(ctx.conn, block)
        assert button?(view, row)
      end

      test "#{flag} of a block draws it on the block's rows only", ctx do
        project = fixture_project(%{"start_mode" => "immediate"})
        outside = task!(project, "Outside")
        {block, link} = subproject!(project, "Block")
        flags!(block, %{unquote(flag) => true})
        inside = task!(block, "Inside")

        {:ok, view, _} = show(ctx.conn, project)
        render_click(view, "toggle_subproject", %{"uuid" => link.uuid})

        assert button?(view, inside)
        refute button?(view, outside)
      end
    end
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

    assert has_element?(
             view,
             "#row-start-#{dom(view, row)}[aria-disabled=true][aria-describedby]"
           )

    assert has_element?(view, "#row-step-hint-#{dom(view, row)}", "tick 1 condition")

    # The keys reach it, and a press says why.
    refute has_element?(view, "#row-start-#{dom(view, row)}[disabled]")

    assert view |> element("#row-start-#{dom(view, row)}") |> render_click() =~
             "Tick the conditions first"

    assert status(row) == "todo"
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
    flags!(ctx.route, %{"strict_order" => true})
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
