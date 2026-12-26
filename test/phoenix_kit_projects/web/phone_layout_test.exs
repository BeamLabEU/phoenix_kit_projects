defmodule PhoenixKitProjects.Web.PhoneLayoutTest do
  @moduledoc """
  The project page below 640 px, as far as markup proves it: what the classes
  say about the scroll windows, the header, the tabs, the summary and a row.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Features, Members, Projects}
  alias PhoenixKitProjects.Web.{AssignmentViewLive, OverviewLive, ProjectShowLive}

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
        assert "max-sm:sticky" in strip and "max-sm:top-[var(--pkp-sticky-top,4.5rem)]" in strip

        [row] = classes(ctx.view, "#task-#{ctx.a.uuid}")
        assert "max-sm:scroll-mt-[calc(var(--pkp-sticky-top,4.5rem)+1.5rem)]" in row
      end
    end
  end

  test "what an embed says stands as far down, and a popup has its own", ctx do
    view = embedded(ctx)

    # The row waits for the other one: refused.
    render_hook(view, "board_move", %{
      "fromStatus" => "waiting",
      "moved_id" => ctx.b.uuid,
      "status" => "in_progress"
    })

    [alert] = classes(view, "#project-flash-#{ctx.root.uuid}")
    assert "max-sm:top-[var(--pkp-sticky-top,4.5rem)]" in alert

    # The host's bar is not over a popup, which scrolls by itself.
    {:ok, page, _} = live(ctx.conn, "/en/dashboard/projects?open=#{ctx.root.uuid}")
    assert render(page) =~ ".pkp-frame { --pkp-sticky-top: 0.5rem; }"
  end

  test "the statuses of a row's menu are drawn in the menu, not beside it", ctx do
    menu = "#assignment-menu-#{ctx.b.uuid}"
    view = standalone(ctx)
    [list] = classes(view, "#{menu} [data-pkp-submenu-list]")
    assert "max-sm:static" in list
    # It takes the menu's width and adds nothing to it: a long reason wraps.
    assert "max-sm:w-0" in list and "max-sm:min-w-full" in list
    # A finger's press opens it, not a pointer passing over.
    refute "group-hover/pkpsub:block" in list

    for item <- classes(view, "#{menu} [data-pkp-submenu] [role=menuitem]"),
        do: assert("max-sm:min-h-11" in item)
  end

  test "the buttons under a task's form fit: Delete is its icon, the rest wraps", ctx do
    path = "/en/admin/projects/#{ctx.root.uuid}/assignments/#{ctx.a.uuid}/edit"
    {:ok, view, _} = live(ctx.conn, path)

    [buttons] = classes(view, "#assignment-save-bar > div")
    assert "flex-wrap" in buttons and "justify-end" in buttons
    # Read out by its name still.
    assert has_element?(view, "#assignment-delete > .max-sm\\:sr-only", "Delete")
  end

  # What a phone does not draw is in the row's or the page's menu.
  defp wide_only?(view, selector) do
    found = classes(view, selector)
    found != [] and Enum.all?(found, &("max-sm:hidden" in &1))
  end

  test "an embed's header: the name, then the key, the mark and the menu", ctx do
    {:ok, root} =
      Projects.update_project(ctx.root, %{
        "external_url" => "https://example.com/order/1",
        "external_label" => "The order",
        "settings" =>
          Map.put(ctx.root.settings, "header", %{"since" => true, "link_show" => "always"})
      })

    {:ok, root} = Features.set_flags(root, %{"ledger" => true, "project_time" => true})
    view = embedded(%{ctx | root: root})

    assert has_element?(view, "h1.max-sm\\:truncate")
    assert has_element?(view, "#project-head-#{root.uuid}.max-sm\\:flex-nowrap")

    for part <- ["[data-project-link]", "[data-since]", "#project-logged-#{root.uuid}"] do
      assert has_element?(view, "#project-head-#{root.uuid} #{part}")
      assert wide_only?(view, "#project-head-#{root.uuid} #{part}")
    end

    menu = "#project-header-menu-#{root.uuid}-content .sm\\:hidden"
    assert has_element?(view, ~s(#{menu} a[href="https://example.com/order/1"]), "The order")
    assert has_element?(view, "#{menu} [phx-click=open_log_time]", "Log time")
  end

  # A site may lay the page in a flex item that grows with what is in it.
  test "a page a member opens gives its place no width of its own on a phone", ctx do
    shared = %{"current_user_uuid" => ctx.admin.uuid}

    roots = [
      {ProjectShowLive, %{"id" => ctx.root.uuid}},
      {AssignmentViewLive, %{"project_id" => ctx.root.uuid, "id" => ctx.a.uuid}},
      {OverviewLive, %{}}
    ]

    for {lv, session} <- roots do
      session = Map.merge(shared, Map.put(session, "wrapper_class", "host-class w-full"))
      {:ok, view, _} = live_isolated(ctx.conn, lv, session: session)
      assert [class] = classes(view, ".host-class")
      assert {lv, "max-sm:w-0" in class, "max-sm:min-w-full" in class} == {lv, true, true}
    end
  end

  test "how it stands against its plan has a line of its own on a phone", ctx do
    long = %{"status" => "todo", "estimated_duration" => 90, "estimated_duration_unit" => "days"}
    done = task!(ctx.root, "long", [], long)
    {:ok, _} = Projects.complete_assignment(Projects.get_assignment(done.uuid), ctx.admin.uuid)

    for open <- [&embedded/1, &standalone/1] do
      view = open.(ctx)
      assert wide_only?(view, "[data-schedule-mark]")
      mark = "#project-stands-#{ctx.root.uuid} #project-mark-#{ctx.root.uuid}"
      assert has_element?(view, "#{mark}.sm\\:hidden[title*='ahead'] .truncate", "ahead")
    end
  end

  test "so has that it is archived or completed: the key and the menu keep the first line", ctx do
    root = Projects.get_project(ctx.root.uuid)
    {:ok, root} = Projects.archive_project(root)
    view = embedded(%{ctx | root: root})

    assert wide_only?(view, "#project-head-#{root.uuid} [data-archived]")
    assert has_element?(view, "#project-stands-#{root.uuid} .sm\\:hidden", "Archived")
  end

  test "\"On hold\" in the task's window is never wider than its column", ctx do
    {:ok, _} = Features.set_flags(ctx.root, %{"strict_order" => false})

    {:ok, _} =
      Projects.update_assignment_status(Projects.get_assignment(ctx.b.uuid), %{
        status: "in_progress"
      })

    {:ok, view, _} =
      live_isolated(ctx.conn, AssignmentViewLive,
        session: %{
          "project_id" => ctx.root.uuid,
          "id" => ctx.b.uuid,
          "current_user_uuid" => ctx.admin.uuid
        }
      )

    assert [badge] = classes(view, "[data-view-status] [data-on-hold]")
    assert "max-w-full" in badge
    assert has_element?(view, "[data-on-hold][title] .truncate", "On hold")
  end

  test "tabs and views are one line that scrolls sideways", ctx do
    view = standalone(ctx)

    for strip <- ["#project-tabs-#{ctx.root.uuid}", "#project-task-views-#{ctx.root.uuid}"] do
      [list] = classes(view, "#{strip} [role=tablist]")
      assert "max-sm:flex-nowrap" in list
      assert "max-sm:overflow-x-auto" in list
    end
  end

  test "the summary is one line: what remains and the forecast", ctx do
    view = standalone(ctx)
    [line] = classes(view, "#project-summary-#{ctx.root.uuid} [data-summary-line]")
    assert "max-sm:flex-nowrap" in line
    assert has_element?(view, "[data-summary-line] .max-sm\\:hidden", "at planned pace")
  end

  test "a step's title and menu share a line; ref and chain are in the menu", ctx do
    view = standalone(ctx)
    row = "#task-#{ctx.b.uuid} [data-row-title]"

    [title] = classes(view, row)
    refute "flex-col" in title

    for part <- ["[data-ref]", "[data-pkp-trace]:not([role=menuitem])"],
        do: assert(wide_only?(view, "#{row} #{part}"))

    menu = "#assignment-menu-#{ctx.b.uuid}-content"
    [ref] = view |> attrs("#{row} [data-ref]", "data-ref")
    assert has_element?(view, ~s(#{menu} .sm\\:hidden [data-pkp-copy="#{ref}"]))
  end

  test "a step held by the order draws no Start on a phone, one that can go does", ctx do
    view = standalone(ctx)

    assert wide_only?(view, "#row-start-#{ctx.b.uuid}")
    assert [start] = classes(view, "#row-start-#{ctx.a.uuid}")
    refute "max-sm:hidden" in start
    assert "max-sm:min-h-11" in start
  end

  defp attrs(view, selector, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
  end

  def open(:standalone, ctx), do: standalone(ctx)
  def open(:embedded, ctx), do: embedded(ctx)
  def open(:my_projects, ctx), do: my_projects(ctx)

  @tall "max-sm\\:\\[\\&_\\[role\\=menuitem\\]\\]\\:min-h-11"

  # Every ⋮ menu of a page, as drawn (closed ones too).
  defp menus!(view, path) do
    page = view |> render() |> LazyHTML.from_fragment()
    items = "[data-row-menu-content] [role=menuitem]"
    count = &(page |> LazyHTML.query(&1) |> Enum.count())

    assert count.(items) > 0, "no menu on #{path}"
    assert count.("ul[role=menu] > :not(li), ul[role=group] > :not(li)") == 0

    assert count.("[data-row-menu-content] ul[role=group].#{@tall} [role=menuitem]") ==
             count.(items)
  end

  test "the menus are lists of items a finger can hit", ctx do
    {:ok, _} = Projects.create_subproject(ctx.root.uuid, %{"name" => "Block"})
    fixture_task(%{"title" => "Of the library"})
    template = fixture_template(%{})
    task!(template, "t", [], %{})

    pages =
      ["", "/#{ctx.root.uuid}", "/#{ctx.root.uuid}/tasks/board"] ++
        ["/tasks", "/templates", "/templates/#{template.uuid}"]

    for path <- pages do
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects#{path}")
      menus!(view, path)
    end
  end

  test "so are the statuses in the task's window", ctx do
    session = %{
      "project_id" => ctx.root.uuid,
      "id" => ctx.a.uuid,
      "current_user_uuid" => ctx.admin.uuid,
      "mode" => "emit",
      "pubsub_topic" => "phone-test-#{ctx.a.uuid}",
      "step_intents" => "1"
    }

    {:ok, view, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
    items = classes(view, "#view-status-pop-#{ctx.a.uuid} [role=menuitemradio]")
    assert length(items) > 1
    assert Enum.all?(items, &("max-sm:min-h-11" in &1))
  end
end
