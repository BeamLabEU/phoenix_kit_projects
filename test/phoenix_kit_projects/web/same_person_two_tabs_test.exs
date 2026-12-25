defmodule PhoenixKitProjects.Web.SamePersonTwoTabsTest do
  @moduledoc """
  One person with the same page of the host application open twice: both popup
  hosts listen on the record's topic, and each has only its own windows.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Projects, PubSub}
  alias PhoenixKitProjects.Web.{AssignmentViewLive, PopupHostLive, ProjectShowLive, TaskFormLive}

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    admin = user!("admin")
    root = fixture_project(%{"start_mode" => "immediate"})

    {:ok, root} =
      Features.set_flags(root, %{"view_timeline" => true, "view_calendar" => true})

    row = task!(root, "first", [], %{"status" => "todo"})
    task!(root, "second", [], %{"status" => "waiting"})
    {:ok, root} = Projects.start_project(root)

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid)),
     admin: admin,
     root: root,
     row: row,
     topic: "host:order:#{System.unique_integer([:positive])}"}
  end

  # A tab: the host, and the project's page in it.
  defp tab(ctx) do
    {:ok, host, _} =
      live_isolated(ctx.conn, PopupHostLive,
        session: %{
          "pubsub_topic" => ctx.topic,
          "current_user_uuid" => ctx.admin.uuid,
          "root_view" => %{
            "lv" => to_string(ProjectShowLive),
            "session" => %{"id" => ctx.root.uuid}
          }
        }
      )

    [page] = live_children(host)
    {host, page}
  end

  defp windows(host) do
    render(host)
    for frame <- :sys.get_state(host.pid).socket.assigns.modal_stack, do: frame.lv
  end

  defp open_task(view, ctx) do
    render_click(view, "open_embed", %{
      "lv" => to_string(AssignmentViewLive),
      "session" =>
        Jason.encode!(%{
          "project_id" => ctx.root.uuid,
          "id" => ctx.row.uuid,
          "step_intents" => ctx.root.uuid
        })
    })
  end

  defp window(host), do: Enum.find(live_children(host), &(&1.module == AssignmentViewLive))

  test "a task pressed in one opens there only", ctx do
    {mine, page} = tab(ctx)
    {other, _} = tab(ctx)
    open_task(page, ctx)
    assert windows(mine) == [AssignmentViewLive]
    assert windows(other) == []
  end

  for tab <- ~w(gantt calendar) do
    test "from the project's #{tab} too", ctx do
      {mine, page} = tab(ctx)
      {other, _} = tab(ctx)
      render_click(page, "switch_tab", %{"tab" => unquote(tab)})
      assert [nested] = live_children(page)
      open_task(nested, ctx)
      assert windows(mine) == [AssignmentViewLive]
      assert windows(other) == []
    end
  end

  test "a step pressed in the window is run by the page of that tab", ctx do
    {mine, page} = tab(ctx)
    {other, other_page} = tab(ctx)
    open_task(page, ctx)
    # The same task's window open in the other one as well.
    open_task(other_page, ctx)
    assert windows(other) == [AssignmentViewLive]

    render_click(window(mine), "step", %{"step" => "complete"})
    render(page)
    render(other_page)
    assert has_element?(page, "#project-next-up-#{ctx.root.uuid}")
    refute has_element?(other_page, "#project-next-up-#{ctx.root.uuid}")
  end

  test "what a page saves, swaps or closes is its own host's", ctx do
    {mine, page} = tab(ctx)
    {other, _} = tab(ctx)
    ref = :sys.get_state(mine.pid).socket.assigns.host_ref
    assert is_binary(ref)
    assert :sys.get_state(page.pid).socket.assigns.embed_host_ref == ref

    form = {TaskFormLive, %{"live_action" => "new"}}
    saved = %{frame_ref: nil, close: true, next: form, host_ref: ref}
    PubSub.broadcast_embed(ctx.topic, :saved, saved)
    assert windows(mine) == [TaskFormLive]
    assert windows(other) == []

    # A payload that names no host (the application's own) is for every one.
    PubSub.broadcast_embed(ctx.topic, :saved, Map.delete(saved, :host_ref))
    assert windows(other) == [TaskFormLive]
  end

  test "a window opened after a dropped connection belongs to the new host", ctx do
    {mine, page} = tab(ctx)
    open_task(page, ctx)
    [frame] = :sys.get_state(mine.pid).socket.assigns.modal_stack

    {again, page} = tab(ctx)
    render_hook(again, "pkp_restore_stack", %{"frames" => [frame.restore_token]})
    assert windows(again) == [AssignmentViewLive]
    render_click(window(again), "step", %{"step" => "complete"})
    render(page)
    assert has_element?(page, "#project-next-up-#{ctx.root.uuid}")
  end

  test "a button cannot name another host", ctx do
    {mine, page} = tab(ctx)

    render_click(page, "open_embed", %{
      "lv" => to_string(TaskFormLive),
      "session" => Jason.encode!(%{"live_action" => "new", "host_ref" => "forged"})
    })

    windows(mine)
    %{modal_stack: [frame], host_ref: ref} = :sys.get_state(mine.pid).socket.assigns
    assert frame.session["host_ref"] == ref
  end
end
