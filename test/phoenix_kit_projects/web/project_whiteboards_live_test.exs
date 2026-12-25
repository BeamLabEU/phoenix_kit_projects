defmodule PhoenixKitProjects.Web.ProjectWhiteboardsLiveTest do
  @moduledoc """
  The whiteboards extension TAB: mounted the way the hub mounts it —
  off-router with the extension-tab session contract (`live_isolated`) —
  plus the show-page integration (tab appears only when the extension is
  enabled).
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Extensions, Whiteboards}
  alias PhoenixKitProjects.Web.ProjectWhiteboardsLive

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()

    {:ok, user} =
      Auth.register_user(%{
        email: "wb-lv-#{System.unique_integer([:positive])}@example.com",
        password: "ValidPassword123!"
      })

    # A writer re-asked at every write (`WebHelpers.tab_write?/5`): a real
    # account that may upload files here, on a project with the tab on.
    PhoenixKitProjects.Test.Access.grant_projects!(user)
    project = fixture_project()
    {:ok, _} = PhoenixKitProjects.Extensions.enable(project, "whiteboards")

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    {:ok, conn: conn, project: project, user: user}
  end

  defp mount_tab(conn, project, user) do
    live_isolated(conn, ProjectWhiteboardsLive,
      session: %{
        "project_uuid" => project.uuid,
        "ext_key" => "whiteboards",
        "instance_key" => "default",
        "config" => %{},
        "current_user_uuid" => user && user.uuid,
        "can_write" => true,
        "locale" => "en"
      }
    )
  end

  defp mount_tab_readonly(conn, project, user) do
    live_isolated(conn, ProjectWhiteboardsLive,
      session: %{
        "project_uuid" => project.uuid,
        "ext_key" => "whiteboards",
        "instance_key" => "default",
        "config" => %{},
        "current_user_uuid" => user && user.uuid,
        "can_write" => false,
        "locale" => "en"
      }
    )
  end

  defp fixture_file(user) do
    {:ok, file} =
      %Storage.File{}
      |> Ecto.Changeset.change(%{
        user_uuid: user.uuid,
        original_file_name: "board.png",
        file_name: "board.png",
        file_path: "/tmp/board.png",
        ext: ".png",
        file_type: "image",
        mime_type: "image/png",
        file_checksum: "wblv-#{System.unique_integer([:positive])}",
        user_file_checksum: "wblv-u-#{System.unique_integer([:positive])}",
        size: 99,
        width: 1920,
        height: 1080,
        status: "active"
      })
      |> PhoenixKit.RepoHelper.repo().insert()

    file
  end

  describe "show-page integration" do
    test "the tab appears only when the whiteboards extension is enabled",
         %{conn: conn, project: project} do
      path = "/en/admin/projects/#{project.uuid}"
      # The setup switched it on for the tab tests below.
      {:ok, _} = Extensions.disable(project, "whiteboards")

      {:ok, _view, html} = live(conn, path)
      refute html =~ "Whiteboards"

      {:ok, _} = Extensions.enable(project, "whiteboards")
      {:ok, _view, html} = live(conn, path)
      assert html =~ "Whiteboards"
    end
  end

  describe "the tab LV" do
    test "renders the empty state and the create modal", %{
      conn: conn,
      project: project,
      user: user
    } do
      {:ok, view, html} = mount_tab(conn, project, user)

      assert html =~ "No whiteboards yet."

      html = render_click(view, "open_new_board", %{})
      assert html =~ "New whiteboard"
      assert html =~ "1920 × 1080"
    end

    test "boards list renders and opens into the canvas branch",
         %{conn: conn, project: project, user: user} do
      file = fixture_file(user)

      {:ok, _instance} =
        Storage.create_file_instance(%{
          variant_name: "original",
          file_name: file.file_name,
          mime_type: "image/png",
          ext: ".png",
          checksum: "chk",
          size: 99,
          processing_status: "completed",
          file_uuid: file.uuid
        })

      {:ok, board} =
        Whiteboards.create_board_for_file(project, file.uuid, %{
          name: "Sprint sketches",
          width: 1920,
          height: 1080
        })

      {:ok, view, html} = mount_tab(conn, project, user)
      assert html =~ "Sprint sketches"
      assert html =~ "1920 × 1080"

      html = render_click(view, "open_board", %{"uuid" => board.uuid})
      assert html =~ "All whiteboards"
      # The MediaCanvasViewer component mounted over the background file.
      assert html =~ "project-whiteboard-canvas-#{file.uuid}"
    end

    test "create through the modal creates the board and opens its canvas",
         %{conn: conn, project: project, user: user} do
      {:ok, view, _} = mount_tab(conn, project, user)

      render_click(view, "open_new_board", %{})

      html =
        render_submit(view, "create_board", %{"name" => "Fresh board", "size" => "1920x1080"})

      assert [board] = Whiteboards.list_for_project(project.uuid)
      assert board.name == "Fresh board"
      # File-less (core V183): no background file, the viewer mounts in
      # board mode over an empty infinite canvas keyed by the board itself.
      assert board.file_uuid == nil
      assert html =~ "All whiteboards"
      assert html =~ "project-whiteboard-canvas-#{board.uuid}"
      assert html =~ ~s(id="media-zoom-#{board.uuid}")
      assert html =~ ~s(data-infinite-canvas="true")
      refute html =~ "background file for this whiteboard is missing"
    end

    test "create without a session user is refused", %{conn: conn, project: project} do
      {:ok, view, _} = mount_tab(conn, project, nil)

      html = render_submit(view, "create_board", %{"name" => "Board", "size" => "1920x1080"})
      assert html =~ "Sign in to create a whiteboard."
      assert Whiteboards.list_for_project(project.uuid) == []
    end

    test "can_write false hides the buttons and refuses forged writes",
         %{conn: conn, project: project, user: user} do
      file = fixture_file(user)
      {:ok, board} = Whiteboards.create_board_for_file(project, file.uuid, %{name: "Kept"})

      {:ok, view, html} = mount_tab_readonly(conn, project, user)

      refute html =~ "New whiteboard"
      refute html =~ "delete_board"

      html = render_submit(view, "create_board", %{"name" => "Forged", "size" => "1920x1080"})
      assert html =~ "permission to change whiteboards"

      # A refused delete says so (it used to do nothing at all).
      html = render_click(view, "delete_board", %{"uuid" => board.uuid})
      assert length(Whiteboards.list_for_project(project.uuid)) == 1
      assert html =~ "permission to change whiteboards"
    end

    test "a read-only viewer opens a board LOCKED: no tools, no pencil, shapes marked readonly",
         %{conn: conn, project: project, user: user} do
      {:ok, board} = Whiteboards.create(project, "Locked", actor_uuid: user.uuid)

      {:ok, _} =
        PhoenixKit.Annotations.create(%{
          target_type: Whiteboards.target_type(),
          target_uuid: board.uuid,
          kind: "rectangle",
          geometry: %{"x" => 1, "y" => 2, "w" => 3, "h" => 4}
        })

      # The sweep (2026-09-05): the canvas used to ignore can_write — a
      # member who could not create a board could still draw on one and,
      # through the sync, wipe everyone else's shapes.
      {:ok, view, _} = mount_tab_readonly(conn, project, user)
      html = render_click(view, "open_board", %{"uuid" => board.uuid})
      assert html =~ "project-whiteboard-canvas-#{board.uuid}"
      assert html =~ ~s(data-toolbar="false")
      assert html =~ ~s(data-tools="[]")
      assert html =~ "readonly"

      # A writer gets the full surface.
      {:ok, view, _} = mount_tab(conn, project, user)
      html = render_click(view, "open_board", %{"uuid" => board.uuid})
      refute html =~ ~s(data-toolbar="false")
      refute html =~ "readonly"
    end

    test "delete without a session user is refused (no nil-actor destruction)",
         %{conn: conn, project: project, user: user} do
      {:ok, board} = Whiteboards.create(project, "Kept", actor_uuid: user.uuid)

      {:ok, view, _} = mount_tab(conn, project, nil)
      render_click(view, "delete_board", %{"uuid" => board.uuid})
      assert length(Whiteboards.list_for_project(project.uuid)) == 1
    end

    test "delete removes the board row", %{conn: conn, project: project, user: user} do
      file = fixture_file(user)
      {:ok, board} = Whiteboards.create_board_for_file(project, file.uuid, %{name: "Gone"})

      {:ok, view, _} = mount_tab(conn, project, user)
      html = render_click(view, "delete_board", %{"uuid" => board.uuid})

      assert html =~ "Whiteboard removed."
      assert Whiteboards.list_for_project(project.uuid) == []
    end
  end
end
