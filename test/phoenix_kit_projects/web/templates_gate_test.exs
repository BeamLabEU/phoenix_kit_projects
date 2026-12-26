defmodule PhoenixKitProjects.Web.TemplatesGateTest do
  @moduledoc """
  The templates list asks the `projects` permission itself: a project page
  on My Projects can open any embeddable page inside it, where no route has
  asked anything.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Members, Projects}
  alias PhoenixKitProjects.Test.Access

  @templates_lv "PhoenixKitProjects.Web.TemplatesLive"

  defp user! do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "templates-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    user
  end

  # The templates page as a project page on My Projects opens it, for a
  # member of that project. A frame reads its viewer's rights from the
  # database, not from the page's session.
  defp templates_frame(conn, permitted? \\ false) do
    # The first account a site registers is its Owner.
    user!()
    user = user!()
    project = fixture_project()
    {:ok, _} = Members.add_member(project, user.uuid, role: "member")

    if permitted?, do: Access.grant_projects!(user)
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, permissions: [], roles: []))

    {:ok, page, _} = live(conn, "/en/dashboard/projects?open=#{project.uuid}")
    host = find_live_child(page, "member-project-host-#{project.uuid}")
    [show] = live_children(host)
    render_click(show, "open_embed", %{"lv" => @templates_lv})
    render(host)
    [frame] = live_children(host) -- [show]
    frame
  end

  defp templates! do
    for name <- ["First template", "Second template"],
        do: fixture_template(%{"name" => "#{name} #{System.unique_integer([:positive])}"})
  end

  defp order, do: Enum.map(Projects.list_templates(sort_by: :position), & &1.uuid)

  describe "without the projects permission" do
    test "no template is listed", %{conn: conn} do
      templates = templates!()
      frame = templates_frame(conn)

      for t <- templates, do: refute(render(frame) =~ t.name)
      assert render(frame) =~ "You don&#39;t have permission to do that here."
    end

    test "a forged delete changes nothing, asked first or not", %{conn: conn} do
      [first, second] = templates!()
      frame = templates_frame(conn)

      render_click(frame, "delete", %{"uuid" => first.uuid})

      render_click(frame, "request_confirm", %{"event" => "delete", "uuid" => second.uuid})
      render_click(frame, "confirm_action_ok", %{})

      assert Projects.get_project(first.uuid)
      assert Projects.get_project(second.uuid)
      refute render(frame) =~ first.name
    end

    test "a forged reorder changes nothing", %{conn: conn} do
      [first, second] = templates!()
      frame = templates_frame(conn)
      before = order()

      render_click(frame, "reorder_templates", %{"ordered_ids" => Enum.reverse(before)})
      assert order() == before

      render_click(frame, "apply_reorder", %{"strategy" => "reverse"})
      assert order() == before

      render_click(frame, "open_reorder_modal", %{})
      assert has_element?(frame, ~s(#templates-reorder-modal[data-show="false"]))

      refute render(frame) =~ first.name
      refute render(frame) =~ second.name
    end
  end

  describe "with the permission" do
    test "lists, reorders and deletes", %{conn: conn} do
      [first, second] = templates!()
      frame = templates_frame(conn, true)
      before = order()

      assert render(frame) =~ first.name

      render_click(frame, "reorder_templates", %{"ordered_ids" => Enum.reverse(before)})
      assert order() == Enum.reverse(before)

      render_click(frame, "apply_reorder", %{"strategy" => "reverse"})
      assert order() == before

      render_click(frame, "delete", %{"uuid" => second.uuid})
      refute Projects.get_project(second.uuid)

      render_click(frame, "request_confirm", %{"event" => "delete", "uuid" => first.uuid})
      render_click(frame, "confirm_action_ok", %{})
      refute Projects.get_project(first.uuid)
    end

    test "a right taken while the page is open stops the writes and empties the list",
         %{conn: conn} do
      [first, _second] = templates!()

      {:ok, view, html} =
        live(put_test_scope(conn, fake_scope()), "/en/admin/projects/templates")

      assert html =~ first.name
      nothing = fake_scope(roles: [], permissions: [])

      :sys.replace_state(view.pid, fn %{socket: socket} = state ->
        %{state | socket: Phoenix.Component.assign(socket, :phoenix_kit_current_scope, nothing)}
      end)

      render_click(view, "delete", %{"uuid" => first.uuid})
      assert Projects.get_project(first.uuid)

      send(view.pid, {:projects, :project_updated, %{uuid: first.uuid}})
      refute render(view) =~ first.name
    end
  end
end
