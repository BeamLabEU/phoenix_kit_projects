defmodule PhoenixKitProjects.Web.PhoneLayoutTest do
  @moduledoc """
  The project page below 640 px, as far as markup proves it: what the classes
  say about the scroll windows, the header, the tabs, the summary and a row.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Members, Projects}
  alias PhoenixKitProjects.Web.ProjectShowLive

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    worker = worker!(:person)
    admin = user!("admin")
    root = fixture_project(%{"start_mode" => "immediate"})

    {:ok, root} = Features.set_flags(root, %{"strict_order" => true, "view_board" => true})
    {:ok, root} = Projects.start_project(root)
    dated = %{"status" => "todo", "estimated_duration" => 2, "estimated_duration_unit" => "days"}
    a = task!(root, "a", [worker.key], dated)
    b = task!(root, "b", [worker.key], dated)
    {:ok, _} = Projects.add_dependency(b.uuid, a.uuid)
    {:ok, _} = Members.add_member(root, admin.uuid, role: "owner")

    conn = put_test_scope(conn, fake_scope(user_uuid: admin.uuid))
    {:ok, conn: conn, admin: admin, worker: worker, root: root, a: a, b: b}
  end

  defp standalone(ctx) do
    {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    view
  end

  defp embedded(ctx) do
    {:ok, view, _} =
      live_isolated(ctx.conn, ProjectShowLive,
        session: %{"id" => ctx.root.uuid, "current_user_uuid" => ctx.admin.uuid}
      )

    view
  end

  defp my_projects(ctx) do
    {:ok, view, _} = live(ctx.conn, "/en/dashboard/projects?open=#{ctx.root.uuid}")

    view
    |> find_live_child("member-project-host-#{ctx.root.uuid}")
    |> live_children()
    |> List.first()
  end

  defp classes(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("class")
    |> Enum.map(&String.split/1)
  end

  for place <- [:standalone, :embedded, :my_projects] do
    describe "#{place}" do
      setup ctx, do: {:ok, view: apply(__MODULE__, :open, [unquote(place), ctx])}

      test "no area under the tabs scrolls by itself on a phone", %{view: view} do
        areas = classes(view, "[data-pkp-fill]")
        assert areas != []

        for area <- areas do
          assert "sm:overflow-y-auto" in area
          refute "overflow-y-auto" in area
          refute "overscroll-contain" in area
        end
      end

      test "what is said and the held Done stay in sight, under a site's fixed header", ctx do
        [strip] = classes(ctx.view, "#held-strips-#{ctx.root.uuid}")
        assert "max-sm:sticky" in strip and "max-sm:top-18" in strip
      end
    end
  end

  def open(:standalone, ctx), do: standalone(ctx)
  def open(:embedded, ctx), do: embedded(ctx)
  def open(:my_projects, ctx), do: my_projects(ctx)
end
