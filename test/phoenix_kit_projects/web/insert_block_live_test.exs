defmodule PhoenixKitProjects.Web.InsertBlockLiveTest do
  @moduledoc """
  Inserting a block from the project page: the button (drawn only where the
  event would pass), the window of templates, the insert, and the rights the
  handlers ask for themselves — `insert_block_open` and `insert_block` are in
  no role table, so a forged event is only as safe as the handler.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Authz, Features, Members, Projects}
  alias PhoenixKitProjects.Web.InsertBlock

  setup %{conn: conn} do
    # The first account a database gets is its Owner, who opens everything.
    {:ok, _} =
      Auth.register_user(%{
        "email" => "ib-owner-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    {:ok, conn: put_test_scope(conn, fake_scope([])), project: fixture_project()}
  end

  defp user!(name) do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "ib-#{name}-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!",
        "first_name" => name
      })

    user
  end

  defp template!(name, attrs \\ %{}), do: fixture_template(Map.put(attrs, "name", name))

  defp show(conn, project), do: live(conn, "/en/admin/projects/#{project.uuid}")

  defp children(project),
    do: for(a <- Projects.list_assignments(project.uuid), a.child_project_uuid, do: a)

  defp member_conn(ctx, project, role, opts \\ []) do
    user = user!("member")
    {:ok, _} = Members.add_member(project, user.uuid, role: role)
    perms = Keyword.get(opts, :permissions, ["projects"])
    {put_test_scope(ctx.conn, fake_scope(user_uuid: user.uuid, permissions: perms)), user}
  end

  describe "the button and the window on a project" do
    test "the button opens a window of the templates, by name; archived and nested ones are not in it",
         ctx do
      beta = template!("Beta block")
      alpha = template!("Alpha block")
      archived = template!("Old block")
      {:ok, _} = Projects.archive_project(archived)
      nested = template!("Nested block")
      host = template!("Host")
      {:ok, _} = Projects.link_subproject(host.uuid, nested.uuid)

      {:ok, view, _} = show(ctx.conn, ctx.project)
      assert has_element?(view, "#insert-block-button")
      refute has_element?(view, "#insert-block-modal")

      view |> element("#insert-block-button") |> render_click()

      assert has_element?(view, "#insert-block-modal")
      assert has_element?(view, "#insert-block-row-#{alpha.uuid}")
      assert has_element?(view, "#insert-block-row-#{beta.uuid}")
      refute has_element?(view, "#insert-block-row-#{archived.uuid}")
      refute has_element?(view, "#insert-block-row-#{nested.uuid}")

      html = render(view)
      assert :binary.match(html, "Alpha block") < :binary.match(html, "Beta block")
    end

    test "the window says how the copy's steps begin and what is not copied", ctx do
      note = fn project ->
        {:ok, view, _} = show(ctx.conn, project)
        view |> element("#insert-block-button") |> render_click()
        view |> element("#insert-block-note") |> render()
      end

      assert note.(ctx.project) =~ "wait until somebody lets them go"
      assert note.(ctx.project) =~ "Files, deadlines and own dates are not copied."

      {:ok, passing} = Features.set_flags(ctx.project, %{"turn_passing" => true})
      assert note.(passing) =~ "wait until the block is started"

      # A template's steps wait for nothing yet.
      template = note.(template!("Target"))
      assert template =~ "Files, deadlines"
      refute template =~ "wait until"
    end

    test "the list is in the order of the names shown, without regard to case", ctx do
      template!("zulu block")
      template!("Mike block")
      template!("alpha block")

      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      names =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#insert-block-list li[data-filter-text]")
        |> Enum.map(&LazyHTML.attribute(&1, "data-filter-text"))
        |> List.flatten()

      assert names == ["alpha block", "Mike block", "zulu block"]
    end

    test "a letter with a mark sorts with its letter: Õun between Oaas and Pirn", ctx do
      template!("Pirn")
      template!("Õun")
      template!("Oaas")

      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      names =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#insert-block-list li[data-filter-text]")
        |> Enum.map(&LazyHTML.attribute(&1, "data-filter-text"))
        |> List.flatten()

      assert names == ["Oaas", "Õun", "Pirn"]
    end

    test "an archived project has no button: nothing can be added to it", ctx do
      {:ok, archived} = Projects.archive_project(ctx.project)

      {:ok, view, _} = show(ctx.conn, archived)
      refute has_element?(view, "#insert-block-button")

      # A forged event is refused, saying the project is archived.
      tpl = template!("Into the archive")
      render_click(view, "insert_block_open", %{})
      html = render_click(view, "insert_block", %{"template" => tpl.uuid})
      assert html =~ "This project is archived. Unarchive it to change its tasks."
      assert children(archived) == []
    end

    test "a right lost with the window open is said in the window, not under the page", ctx do
      tpl = template!("Mine until it is not")

      {:ok, _} =
        PhoenixKitProjects.Authz.set_overrides(ctx.project, %{"create_tasks" => "managers"})

      {conn, user} = member_conn(ctx, ctx.project, "manager")

      {:ok, view, _} = show(conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      # Still a member: taken off the project, the page itself would close.
      {:ok, _} = Members.add_member(ctx.project, user.uuid, role: "member")
      render_click(view, "insert_block", %{"template" => tpl.uuid})

      assert has_element?(view, "#insert-block-modal #insert-block-error")
      assert children(ctx.project) == []
    end

    test "the search is the browser's: a hook over the loaded rows, no server event", ctx do
      tpl = template!("Findable")
      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      assert has_element?(view, "#insert-block-search[phx-hook=ListFilter]")
      assert has_element?(view, "#insert-block-search[data-filter-list='#insert-block-list']")
      assert has_element?(view, "#insert-block-row-#{tpl.uuid}[data-filter-text='Findable']")
      assert has_element?(view, "#insert-block-empty.hidden")
      refute has_element?(view, "#insert-block-search[phx-change]")
    end

    test "Insert makes the copy a sub-project, closes the window and shows the row", ctx do
      tpl = template!("Kitchen block")
      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      view |> element("#insert-block-pick-#{tpl.uuid}") |> render_click()

      refute has_element?(view, "#insert-block-modal")
      assert [%{child_project: %{name: "Kitchen block"}}] = children(ctx.project)
      assert render(view) =~ "Block inserted"
      # The template is where it was.
      assert Projects.get_project(tpl.uuid)
    end

    test "a window with no template says so, and has no search", ctx do
      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      assert has_element?(view, "#insert-block-none")
      refute has_element?(view, "#insert-block-search")
    end

    test "a template too deep to fit is refused in the window, and nothing is added", ctx do
      flat = template!("Flat")

      deep = template!("Deep")
      {:ok, %{child_project: l1}} = Projects.create_subproject(deep.uuid, %{"name" => "L1"})
      {:ok, %{child_project: _}} = Projects.create_subproject(l1.uuid, %{"name" => "L2"})
      {:ok, %{child_project: _}} = Projects.create_subproject(l1.uuid, %{"name" => "L2b"})

      target =
        Enum.reduce(1..7, ctx.project, fn n, parent ->
          {:ok, %{child_project: child}} =
            Projects.create_subproject(parent.uuid, %{"name" => "Level #{n}"})

          child
        end)

      {:ok, view, _} = show(ctx.conn, target)
      view |> element("#insert-block-button") |> render_click()

      before = length(children(target))

      view |> element("#insert-block-pick-#{deep.uuid}") |> render_click()

      assert has_element?(view, "#insert-block-error")
      assert has_element?(view, "#insert-block-row-#{flat.uuid}")
      assert length(children(target)) == before
    end

    test "a refusal of the copy is said in the window, which stays", ctx do
      tpl = template!("Soon gone")
      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      {:ok, _} = Projects.archive_project(tpl)
      view |> element("#insert-block-pick-#{tpl.uuid}") |> render_click()

      assert has_element?(view, "#insert-block-modal")
      assert has_element?(view, "#insert-block-error")
      assert children(ctx.project) == []
    end

    test "closing the window drops its list", ctx do
      template!("Anything")
      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()
      render_click(view, "insert_block_close", %{})

      refute has_element?(view, "#insert-block-modal")
      assert :sys.get_state(view.pid).socket.assigns.insert_block == nil
    end

    test "its Close button leaves without inserting (a phone has no backdrop or Esc)", ctx do
      template!("Anything")
      {:ok, view, _} = show(ctx.conn, ctx.project)
      view |> element("#insert-block-button") |> render_click()

      view |> element("#insert-block-close") |> render_click()

      refute has_element?(view, "#insert-block-modal")
      assert children(ctx.project) == []
    end
  end

  describe "on a template" do
    test "the button stands in the template's bar for whoever holds the projects module", ctx do
      target = template!("Target")
      other = template!("Other")
      conn = put_test_scope(ctx.conn, fake_scope(permissions: ["projects"]))

      {:ok, view, _} = show(conn, target)
      assert has_element?(view, "#insert-block-button")

      view |> element("#insert-block-button") |> render_click()
      # Itself is not offered.
      refute has_element?(view, "#insert-block-row-#{target.uuid}")
      view |> element("#insert-block-pick-#{other.uuid}") |> render_click()

      assert [%{child_project: copy}] = children(target)
      assert copy.is_template
      assert Projects.get_project(other.uuid)
    end

    test "a template is not offered into itself, nor into a block of its own tree", ctx do
      outer = template!("Outer")
      inner_src = template!("Inner source")

      {:ok, %{child_project: block}} =
        Projects.insert_template_copy(outer.uuid, inner_src.uuid, [])

      {:ok, view, _} = show(ctx.conn, block)
      view |> element("#insert-block-button") |> render_click()

      # The block's own source is no ancestor: it is offered. The block itself
      # and the template it lies in are not.
      assert has_element?(view, "#insert-block-row-#{inner_src.uuid}")
      refute has_element?(view, "#insert-block-row-#{block.uuid}")
      refute has_element?(view, "#insert-block-row-#{outer.uuid}")
    end
  end

  describe "who may" do
    test "a viewer who may not create tasks sees no button, and a forged event writes nothing",
         ctx do
      tpl = template!("Forbidden")
      {:ok, _} = Authz.set_overrides(ctx.project, %{"create_tasks" => "managers"})
      {conn, _user} = member_conn(ctx, ctx.project, "viewer")

      {:ok, view, _} = show(conn, ctx.project)
      refute has_element?(view, "#insert-block-button")

      html = render_click(view, "insert_block_open", %{})
      assert html =~ "permission"
      refute has_element?(view, "#insert-block-modal")

      html = render_click(view, "insert_block", %{"template" => tpl.uuid})
      assert html =~ "permission"
      assert children(ctx.project) == []
    end

    test "a member who may create tasks but lacks the projects module has no button either",
         ctx do
      tpl = template!("Module only")
      {conn, _user} = member_conn(ctx, ctx.project, "owner", permissions: [])

      {:ok, view, _} = show(conn, ctx.project)
      refute has_element?(view, "#insert-block-button")

      html = render_click(view, "insert_block", %{"template" => tpl.uuid})
      assert html =~ "permission"
      assert children(ctx.project) == []
    end

    test "a member with the module and the right gets the button and the insert", ctx do
      tpl = template!("Allowed")
      {conn, user} = member_conn(ctx, ctx.project, "manager")

      {:ok, view, _} = show(conn, ctx.project)
      assert has_element?(view, "#insert-block-button")
      view |> element("#insert-block-button") |> render_click()
      view |> element("#insert-block-pick-#{tpl.uuid}") |> render_click()

      assert [%{child_project: copy}] = children(ctx.project)
      # The one who inserted owns the block, so they can work in it.
      assert Members.get_member(copy.uuid, user.uuid)
    end

    test "the target is the page's project, not a parameter", ctx do
      tpl = template!("Where")
      elsewhere = fixture_project()
      {:ok, view, _} = show(ctx.conn, ctx.project)

      render_click(view, "insert_block", %{"template" => tpl.uuid, "project" => elsewhere.uuid})

      assert [_] = children(ctx.project)
      assert children(elsewhere) == []
    end

    test "with sub-projects off the button is gone and the events are refused", ctx do
      tpl = template!("Off")
      {:ok, _} = Features.set_flags(ctx.project, %{"subprojects" => false})
      {:ok, view, _} = show(ctx.conn, ctx.project)

      refute has_element?(view, "#insert-block-button")

      html = render_click(view, "insert_block", %{"template" => tpl.uuid})
      assert html =~ "turned off"
      assert children(ctx.project) == []
    end

    test "InsertBlock.allowed?/2 is the one rule: a template needs the module, a project the module and the right",
         ctx do
      template = template!("Rule")
      admin = fake_scope([])
      plain = fake_scope(permissions: ["projects"])

      assert InsertBlock.allowed?(admin, ctx.project)
      assert InsertBlock.allowed?(plain, template)
      # A plain module holder has no seat in a project.
      refute InsertBlock.allowed?(plain, ctx.project)
      refute InsertBlock.allowed?(nil, template)
      refute InsertBlock.allowed?(admin, nil)
    end
  end
end
