defmodule PhoenixKitProjects.Web.RouteRowTest do
  @moduledoc """
  What a step waits for, where the steps go one after another: said once, under
  its status in the page's text colour; the "depends on" chips say the same and
  are in the row's menu there. Elsewhere the row keeps its chips.

      root    one (block): x           two (block, after one): a, b (after a)
              last (after two)
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Projects}
  alias PhoenixKitProjects.Web.AssignmentViewLive

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    worker = worker!(:person)
    admin = user!("admin")

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid)), admin: admin, worker: worker}
  end

  defp plan!(strict) do
    root = fixture_project(%{"start_mode" => "immediate"})
    {:ok, root} = Features.set_flags(root, %{"strict_order" => strict})
    {one, one_link} = subproject!(root, "One")
    x = step!(one, "x")
    {two, two_link} = subproject!(root, "Two")
    [a, b] = [step!(two, "a"), step!(two, "b")]
    last = step!(root, "last")

    for {row, on} <- [{two_link, one_link}, {b, a}, {last, two_link}],
        do: {:ok, _} = Projects.add_dependency(row.uuid, on.uuid)

    %{root: root, one_link: one_link, x: x, two: two, two_link: two_link, a: a, b: b, last: last}
  end

  defp step!(project, title), do: task!(project, title, [], %{"status" => "todo"})

  defp page(conn, plan) do
    {:ok, view, _} = live(conn, "/en/admin/projects/#{plan.root.uuid}")
    render_click(view, "toggle_subproject", %{"uuid" => plan.two_link.uuid})
    view
  end

  defp menu(view, row), do: "#assignment-menu-#{dom(view, row)}-content"
  defp chip(view, row), do: "#task-#{dom(view, row)} .badge"

  test "what a step or a block waits for is in the text colour, with an icon", ctx do
    plan = plan!(true)
    view = page(ctx.conn, plan)

    for id <- [
          "#row-step-hint-#{dom(view, plan.last)}",
          "#row-step-hint-#{dom(view, plan.b)}",
          "#block-waits-#{plan.two_link.uuid}"
        ] do
      assert has_element?(view, "#{id}.text-base-content", "waiting for")
      assert has_element?(view, "#{id} .hero-lock-closed")
    end

    refute has_element?(view, "[id^='row-step-hint'].text-warning")
    refute has_element?(view, "[id^='status-menu-hint'].text-warning")

    assert has_element?(
             view,
             "#status-menu-hint-#{dom(view, plan.last)}-in_progress.text-base-content"
           )
  end

  test "so is it on the board and in the task window", ctx do
    plan = plan!(true)
    view = page(ctx.conn, plan)
    render_click(view, "switch_tab", %{"tab" => "board"})
    refute has_element?(view, "[id^='board-start-hint'].text-warning")
    assert has_element?(view, "[id^='board-start-hint'].text-base-content .hero-lock-closed")

    session = %{
      "project_id" => plan.two.uuid,
      "id" => plan.b.uuid,
      "current_user_uuid" => ctx.admin.uuid,
      "mode" => "emit",
      "pubsub_topic" => "row-test-#{uniq()}"
    }

    {:ok, window, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
    refute has_element?(window, "[id^='view-status-hint'].text-warning")
  end

  test "the chips are in the menu, for the project's rows, a block's and a block itself", ctx do
    plan = plan!(true)
    view = page(ctx.conn, plan)

    for {row, on} <- [{plan.last, "Two"}, {plan.b, "a"}, {plan.two_link, "One"}] do
      refute has_element?(view, chip(view, row), "depends on:")
      assert has_element?(view, "#{menu(view, row)} [data-menu-dependency]", "Depends on: #{on}")
    end

    refute has_element?(view, "#{menu(view, plan.a)} [data-menu-dependency]")
  end

  test "without the strict order, and in a template, they stay on the row", ctx do
    plan = plan!(false)
    view = page(ctx.conn, plan)

    for row <- [plan.last, plan.b, plan.two_link] do
      assert has_element?(view, chip(view, row), "depends on:")
      refute has_element?(view, "#{menu(view, row)} [data-menu-dependency]")
    end

    template = fixture_template(%{})
    {:ok, template} = Features.set_flags(template, %{"strict_order" => true})
    [a, b] = [task!(template, "a"), task!(template, "b")]
    {:ok, _} = Projects.add_dependency(b.uuid, a.uuid)
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/templates/#{template.uuid}")
    assert has_element?(view, chip(view, b), "depends on:")
  end

  test "removed from the menu: the same question, then it is gone", ctx do
    plan = plan!(true)
    view = page(ctx.conn, plan)

    # The arrow keys go from × to ×: each names its step.
    remove = "#{menu(view, plan.b)} [data-menu-dependency] button[role=menuitem]"
    assert has_element?(view, "#{remove}[aria-label='Remove the dependency on “a”']")

    html =
      view
      |> element(remove)
      |> render_click()

    assert html =~ "Remove the dependency?"
    assert html =~ "It can then be started without “a” being done."
    assert [_] = Projects.list_dependencies(plan.b.uuid)

    assert render_click(view, "confirm_action_ok", %{}) =~ "Dependency removed."
    assert Projects.list_dependencies(plan.b.uuid) == []
    refute has_element?(view, "#{menu(view, plan.b)} [data-menu-dependency]")
  end

  test "an id the page does not show removes nothing", ctx do
    plan = plan!(true)
    other = plan!(true)
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{plan.root.uuid}")

    # Another project's pair, a pair of a block that is folded, half a pair.
    for {row, on} <- [{other.b, other.a}, {plan.b, plan.a}, {plan.last, other.two_link}] do
      render_click(view, "request_confirm", %{
        "event" => "remove_dependency",
        "assignment" => row.uuid,
        "depends_on" => on.uuid
      })

      refute render_click(view, "confirm_action_ok", %{}) =~ "Dependency removed."
      assert [_] = Projects.list_dependencies(row.uuid)
    end
  end

  test "who may neither move nor edit a step reads what it waits for", ctx do
    plan = plan!(true)
    flag!(plan.root)
    {:ok, _} = Projects.update_assignment_form(plan.a, %{"assignees" => [ctx.worker.key]})
    view = ctx.conn |> put_test_scope(worker_scope(ctx.worker.user)) |> page(plan)

    refute has_element?(view, "#row-start-#{dom(view, plan.b)}")
    assert has_element?(view, "#row-step-hint-#{dom(view, plan.b)}", "waiting for: a")
    # Nothing to press, but the keys reach it (core skips only `disabled`).
    line = "#{menu(view, plan.b)} [data-menu-dependency] button[role=menuitem]"
    assert has_element?(view, "#{line}[aria-disabled=true]:not([disabled])", "Depends on: a")
    refute has_element?(view, "#{menu(view, plan.b)} [data-menu-dependency] button[phx-click]")
  end
end
