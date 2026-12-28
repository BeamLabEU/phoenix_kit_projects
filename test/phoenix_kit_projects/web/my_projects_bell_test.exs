defmodule PhoenixKitProjects.Web.MyProjectsBellTest do
  @moduledoc """
  Core's notifications bell on My Projects: the one place a person without the
  admin area has to see a notice. Core draws it in the admin header only.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.Members

  setup %{conn: conn} do
    user!("admin")
    worker = user!("worker")
    root = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Members.add_member(root, worker.uuid, role: "member")

    plain = put_test_scope(conn, fake_scope(user_uuid: worker.uuid, permissions: [], roles: []))
    %{worker: worker, root: root, anon: conn, conn: plain}
  end

  @bell "pk-notifications-bell"

  defp page(conn, query \\ "") do
    {:ok, view, _} = live(conn, "/en/dashboard/projects" <> query)
    view
  end

  defp unread(bell) do
    [_, count] = Regex.run(~r/data-pk-notifications-unread="(\d+)"/, render(bell))
    String.to_integer(count)
  end

  test "with the list and with an open project, the same one", ctx do
    view = page(ctx.conn)
    bell = find_live_child(view, @bell)
    # The invitation to the project.
    assert unread(bell) == 1

    view |> element("#my-projects a[href*='#{ctx.root.uuid}']") |> render_click()
    assert find_live_child(view, "member-project-host-#{ctx.root.uuid}")
    assert find_live_child(view, @bell).pid == bell.pid
    assert find_live_child(page(ctx.conn, "?open=#{ctx.root.uuid}"), @bell)
  end

  test "a notice raises its count at once", ctx do
    view = page(ctx.conn)
    before = view |> find_live_child(@bell) |> unread()
    task = task!(ctx.root, "Cut boards")

    {:ok, _} =
      PhoenixKit.Activity.log(%{
        action: "projects.assignment_ready",
        module: "projects",
        mode: "manual",
        resource_type: "assignment",
        resource_uuid: task.uuid,
        target_uuid: ctx.worker.uuid,
        metadata: %{"notice" => true, "notification_text" => "Cut boards can be started"}
      })

    bell = find_live_child(view, @bell)
    assert unread(bell) == before + 1
    assert has_element?(bell, "button", "Cut boards can be started")
  end

  test "not hidden on phones; the inbox only for who may open it", ctx do
    bell = find_live_child(page(ctx.conn), @bell)
    refute has_element?(bell, "div.max-sm\\:hidden")
    refute has_element?(bell, "a[href$='/admin/notifications']")

    admin = put_test_scope(ctx.anon, fake_scope(user_uuid: ctx.worker.uuid))
    bell = find_live_child(page(admin), @bell)
    refute has_element?(bell, "div.max-sm\\:hidden")
    assert has_element?(bell, "a[href$='/admin/notifications']")
  end

  test "its id has the page's language, as core's own", ctx do
    conn = Plug.Test.init_test_session(ctx.conn, %{"pk_test_page" => %{"locale" => "et"}})
    view = page(conn)
    assert find_live_child(view, "#{@bell}-et")
    refute find_live_child(view, @bell)
  end

  test "not drawn while notifications are off", ctx do
    {:ok, _} = PhoenixKit.Settings.update_boolean_setting("notifications_enabled", false)
    refute find_live_child(page(ctx.conn), @bell)
  end

  test "in a layout that has one there is no second", ctx do
    conn =
      ctx.anon
      |> put_test_scope(fake_scope(user_uuid: ctx.worker.uuid))
      |> Plug.Test.init_test_session(%{"pk_test_page" => %{"admin_layout" => true}})

    html = conn |> get("/en/admin/my-projects") |> html_response(200)
    assert length(Regex.scan(~r/id="#{@bell}[^"]*"/, html)) == 1
  end
end
