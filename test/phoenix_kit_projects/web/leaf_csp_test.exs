defmodule PhoenixKitProjects.Web.LeafCSPTest do
  @moduledoc """
  The description editor on a host with a nonce Content-Security-Policy: the
  inline `<style>` and `<script>` Leaf renders carry the page's nonces, on the
  first (dead) render, on a routed page (dead and connected), and in a popup's
  root view and stacked frame (nested LiveViews). Two different nonces, so each is seen to reach its own
  tag. Not async: `csp_nonce_assign_key` is the application environment.
  """
  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Web.Components.DescriptionEditor

  # `PhoenixKitWeb.CSP` is newer than the module's core floor, and Leaf's
  # `style_nonce` newer than the Leaf an older core admits: each is skipped,
  # visibly, where it is missing.
  @compile {:no_warn_undefined, PhoenixKitWeb.CSP}
  @core_csp? Code.ensure_loaded?(PhoenixKitWeb.CSP)
  @leaf_style_nonce? Code.ensure_loaded?(Leaf) and
                       function_exported?(Leaf, :__components__, 0) and
                       :style_nonce in Enum.map(
                         Map.get(Leaf.__components__(), :leaf_editor, %{attrs: []}).attrs,
                         & &1.name
                       )
  @missing Enum.filter(
             [
               !@core_csp? && "the installed core has no PhoenixKitWeb.CSP",
               !@leaf_style_nonce? && "the installed Leaf has no style_nonce"
             ],
             & &1
           )

  @nonces %{"style" => ["style-n0nce"], "script" => ["script-n0nce"]}

  setup %{conn: conn} do
    me = embed_user_uuid!()
    project = fixture_project(%{"start_mode" => "immediate"})

    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "Seal the worktop", "ad_hoc" => true},
        %{}
      )

    {:ok, conn: conn, me: me, project: project, a: a}
  end

  defp configure_nonces do
    previous = Application.fetch_env(:phoenix_kit, :csp_nonce_assign_key)

    Application.put_env(:phoenix_kit, :csp_nonce_assign_key, %{
      script: :script_nonce,
      style: :style_nonce
    })

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phoenix_kit, :csp_nonce_assign_key, value)
        :error -> Application.delete_env(:phoenix_kit, :csp_nonce_assign_key)
      end
    end)
  end

  # What the host's own plug does.
  defp with_nonces(conn) do
    conn
    |> Plug.Conn.assign(:script_nonce, "script-n0nce")
    |> Plug.Conn.assign(:style_nonce, "style-n0nce")
  end

  # The session core's live session hands the LiveView (the test router has
  # none of core's).
  defp csp_session(conn), do: PhoenixKitWeb.CSP.live_session(with_nonces(conn))

  defp popup_host(conn, session, topic, user_uuid, extra \\ %{}) do
    {:ok, host, _html} =
      live_isolated(conn, PhoenixKitProjects.Web.PopupHostLive,
        session:
          session
          |> Map.merge(%{"pubsub_topic" => topic, "current_user_uuid" => user_uuid})
          |> Map.merge(extra)
      )

    host
  end

  defp editors(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-description-editor] [phx-hook='Leaf']")
  end

  # The nonces of Leaf's own inline tags, one tag of each.
  defp leaf_nonces(html) do
    editor = editors(html)
    assert Enum.count(editor) == 1

    for tag <- ["style", "script"], into: %{} do
      tags = LazyHTML.query(editor, tag)
      assert Enum.count(tags) == 1
      {tag, LazyHTML.attribute(tags, "nonce")}
    end
  end

  describe "with the host's nonces" do
    if @missing != [] do
      @describetag skip: Enum.join(@missing, "; ")
    end

    setup %{conn: conn} do
      configure_nonces()
      {:ok, session: csp_session(conn)}
    end

    # The request process, where core's plug puts the nonces.
    test "the first render carries them", %{conn: conn} do
      PhoenixKitWeb.CSP.put_nonces(with_nonces(conn))

      html =
        render_component(&DescriptionEditor.description_editor/1,
          id: "task-description--en",
          name: "task[description]"
        )

      assert leaf_nonces(html) == @nonces
      # Leaf's `style="…"` attributes, which such a policy blocks, moved aside.
      assert html |> editors() |> LazyHTML.attribute("data-leaf-style") != []
      assert html |> editors() |> LazyHTML.attribute("style") == []
    end

    test "a routed page carries them, dead and connected", %{conn: conn, me: me, session: session} do
      scope = fake_scope(user_uuid: me)

      conn =
        Plug.Test.init_test_session(
          conn,
          Map.put(session, "phoenix_kit_test_scope", scope)
        )

      conn = get(conn, "/en/admin/projects/new")
      assert conn |> html_response(200) |> leaf_nonces() == @nonces

      {:ok, view, _html} = live(conn)
      assert view |> render() |> leaf_nonces() == @nonces
    end

    test "a form in a popup's root view carries them",
         %{conn: conn, me: me, project: project, a: a, session: session} do
      host =
        popup_host(conn, session, "csp:#{a.uuid}", me, %{
          "root_view" => %{
            "lv" => "PhoenixKitProjects.Web.AssignmentFormLive",
            "session" => %{"project_id" => project.uuid, "id" => a.uuid, "live_action" => "edit"}
          }
        })

      [frame] = live_children(host)

      assert frame |> render() |> leaf_nonces() == @nonces
    end

    # How a page opens a task form: a frame pushed on the stack, rendered by a
    # `live_render` of its own.
    test "a form in a stacked popup frame carries them",
         %{conn: conn, me: me, project: project, a: a, session: session} do
      topic = "csp:#{a.uuid}"
      host = popup_host(conn, session, topic, me)
      assert live_children(host) == []

      ProjectsPubSub.broadcast_embed(topic, :opened, %{
        lv: PhoenixKitProjects.Web.AssignmentFormLive,
        session: %{"project_id" => project.uuid, "id" => a.uuid, "live_action" => "edit"},
        frame_ref: nil
      })

      render(host)
      [frame] = live_children(host)

      assert frame |> render() |> leaf_nonces() == @nonces
    end
  end

  test "without a nonce the editor renders as before" do
    html =
      render_component(&DescriptionEditor.description_editor/1,
        id: "task-description--en",
        name: "task[description]"
      )

    assert leaf_nonces(html) == %{"style" => [""], "script" => [""]}
    assert html |> editors() |> LazyHTML.attribute("data-leaf-style") == []
    assert html |> editors() |> LazyHTML.attribute("style") != []
  end
end
