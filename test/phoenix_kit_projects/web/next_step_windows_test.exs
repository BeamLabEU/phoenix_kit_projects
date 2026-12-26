defmodule PhoenixKitProjects.Web.NextStepWindowsTest do
  @moduledoc """
  What the windows and rows say about the next step: who the Done dialog's
  next tasks are on, "Not needed" and the status badge of a task the strict
  order holds, and names in the viewer's language.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitProjects.{Features, Outline, Projects}
  alias PhoenixKitProjects.Test.Repo, as: TestRepo
  alias PhoenixKitProjects.Web.{AssignmentViewLive, ProjectShowLive}

  @nobody "Nobody is told — nobody is on it."
  @only_you "Nobody is told — nobody but you can be notified."

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    # The first account of a site is its Owner: what an embed reads it as.
    admin = user!("admin")
    me = person!(admin, %{name: "Me Myself"})
    other = person!(user!("other"), %{name: "Olga Other"})
    root = fixture_project(%{"start_mode" => "immediate"})

    {:ok, root} =
      Features.set_flags(root, %{"strict_order" => true, "turn_passing" => true})

    first = task!(root, "first", [], %{"status" => "todo"})

    %{
      admin: admin,
      me: me,
      other: other,
      root: root,
      first: first,
      conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid))
    }
  end

  defp after!(ctx, row) do
    {:ok, _} = Projects.add_dependency(row.uuid, ctx.first.uuid)
    Projects.get_assignment(row.uuid)
  end

  defp next!(ctx, title, assignees, attrs \\ %{}) do
    row =
      task!(ctx.root, title, assignees, Map.merge(%{"status" => "waiting"}, attrs))

    after!(ctx, row)
  end

  defp page(ctx) do
    {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{ctx.root.uuid}")
    lv
  end

  defp done_dialog(ctx) do
    lv = page(ctx)
    render_click(lv, "complete", %{"uuid" => ctx.first.uuid})
    lv
  end

  defp card(row), do: "#next-up-task-#{row.uuid}"

  describe "the Done dialog names who is next" do
    test "people, teams and departments", ctx do
      %{key: team} = worker!(:team)
      next = next!(ctx, "next", [{"person", ctx.other.uuid}, team])
      lv = done_dialog(ctx)

      assert has_element?(lv, card(next), "Olga Other")
      assert has_element?(lv, card(next), "Fitters")
      refute has_element?(lv, card(next), @nobody)
    end

    test "nobody on it", ctx do
      next = next!(ctx, "next", [])
      assert has_element?(done_dialog(ctx), card(next), @nobody)
    end

    test "on it, but nobody besides the one closing can be told", ctx do
      next = next!(ctx, "next", [{"person", ctx.me.uuid}])
      lv = done_dialog(ctx)

      assert has_element?(lv, card(next), "Me Myself")
      assert has_element?(lv, card(next), @only_you)
      refute has_element?(lv, card(next), @nobody)
    end

    test "on it only someone whose account is off", ctx do
      gone = user!("gone")
      ghost = person!(gone, %{name: "Gus Ghost"})

      TestRepo.update_all(
        from(u in User, where: u.uuid == ^gone.uuid),
        set: [is_active: false]
      )

      next = next!(ctx, "next", [{"person", ghost.uuid}])
      lv = done_dialog(ctx)

      assert has_element?(lv, card(next), "Gus Ghost")
      assert has_element?(lv, card(next), @only_you)
    end

    test "taking everyone off does not claim nobody is on it", ctx do
      next = next!(ctx, "next", [{"person", ctx.other.uuid}])
      lv = done_dialog(ctx)

      send(
        lv.pid,
        {PhoenixKitWeb.Components.PeoplePicker, ProjectShowLive.row_picker_id(next.uuid),
         {:changed, []}}
      )

      refute render(lv) =~ "Nobody is told"
      assert has_element?(lv, card(next), "Olga Other")
    end

    test "a block with nobody on its own row: the steps that open first", ctx do
      {block, link} = subproject!(ctx.root, "A")
      one = task!(block, "one", [{"person", ctx.other.uuid}], %{"status" => "waiting"})
      two = task!(block, "two", [{"person", ctx.me.uuid}], %{"status" => "waiting"})
      {:ok, _} = Projects.add_dependency(two.uuid, one.uuid)
      link = after!(ctx, link)
      lv = done_dialog(ctx)

      assert has_element?(lv, card(link), "Olga Other")
      refute has_element?(lv, card(link), "Me Myself")
    end
  end

  defp assert_marked_waiting(lv, id) do
    assert has_element?(lv, id <> "-waiting[aria-checked=true][aria-disabled=true]")
    assert has_element?(lv, id <> "-todo[aria-checked=false][aria-disabled=true]")
    assert has_element?(lv, id <> "-done[aria-checked=false]")
  end

  # A block offers only "waiting" and "can be started".
  defp assert_marked_waiting_block(lv, id) do
    assert has_element?(lv, id <> "-waiting[aria-checked=true][aria-disabled=true]")
    assert has_element?(lv, id <> "-todo[aria-checked=false][aria-disabled=true]")
  end

  describe "a task the strict order holds" do
    test "has Not needed off, and reads as waiting", ctx do
      held = next!(ctx, "held", [], %{"status" => "todo", "optional" => true})
      lv = page(ctx)

      assert has_element?(lv, "#row-skip-#{dom(lv, held)}[aria-disabled=true][title*='first']")
      assert has_element?(lv, "#board-skip-#{dom(lv, held)}[aria-disabled=true]")

      badge = lv |> element("#row-status-pop-#{dom(lv, held)} [data-pop-trigger]") |> render()
      assert badge =~ "Waiting"
      refute badge =~ "Can be started"
      assert Projects.get_assignment(held.uuid).status == "todo"
    end

    test "its menus mark waiting, and offer neither waiting nor the stored status", ctx do
      held = next!(ctx, "held", [], %{"status" => "todo"})
      lv = page(ctx)

      for menu <- ~w(row-status status-menu board-status),
          do: assert_marked_waiting(lv, "##{menu}-#{held.uuid}")

      session = %{
        "project_id" => ctx.root.uuid,
        "id" => held.uuid,
        "current_user_uuid" => ctx.admin.uuid,
        "mode" => "emit",
        "pubsub_topic" => "menus-#{System.unique_integer([:positive])}",
        "frame_ref" => 1,
        "step_intents" => "1"
      }

      {:ok, window, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)
      assert_marked_waiting(window, "#view-status-#{held.uuid}")
    end

    test "a held block's menus say what its badge says", ctx do
      {block, link} = subproject!(ctx.root, "A")
      task!(block, "one", [], %{"status" => "todo"})
      link = after!(ctx, link)
      assert link.status == "todo"
      lv = page(ctx)

      for menu <- ~w(row-status status-menu board-status),
          do: assert_marked_waiting_block(lv, "##{menu}-#{link.uuid}")
    end

    test "inside an unfolded block too", ctx do
      {block, link} = subproject!(ctx.root, "A")
      one = task!(block, "one", [], %{"status" => "todo"})
      two = task!(block, "two", [], %{"status" => "todo", "optional" => true})
      {:ok, _} = Projects.add_dependency(two.uuid, one.uuid)
      lv = page(ctx)
      render_click(lv, "toggle_subproject", %{"uuid" => link.uuid})

      assert has_element?(lv, "#row-skip-#{dom(lv, two)}[aria-disabled=true]")

      assert lv |> element("#row-status-pop-#{dom(lv, two)} [data-pop-trigger]") |> render() =~
               "Waiting"
    end

    test "reads as waiting in the task window", ctx do
      held = next!(ctx, "held", [], %{"status" => "todo"})

      session = %{
        "project_id" => ctx.root.uuid,
        "id" => held.uuid,
        "current_user_uuid" => ctx.admin.uuid
      }

      {:ok, lv, _} = live_isolated(ctx.conn, AssignmentViewLive, session: session)

      assert has_element?(lv, "[data-view-status]", "Waiting")
      refute has_element?(lv, "[data-view-status]", "Can be started")
      # Edit takes its own room beside the status: laid over the corner, it
      # was covered by a status as long as this one.
      assert has_element?(lv, "[data-view-status] button[phx-click='edit']")
      refute has_element?(lv, "button.absolute[phx-click='edit']")
    end

    test "does not include one that only has a held subtask", ctx do
      parent = task!(ctx.root, "parent", [], %{"status" => "todo"})
      sub = after!(ctx, subtask!(parent, "sub"))
      assert sub.parent_uuid == parent.uuid
      lv = page(ctx)

      badge = lv |> element("#row-status-pop-#{dom(lv, parent)} [data-pop-trigger]") |> render()
      assert badge =~ "Can be started"
      refute has_element?(lv, "#row-start-#{dom(lv, parent)}[aria-disabled=true]")
    end

    test "a condition alone does not turn Not needed off", ctx do
      {:ok, %{assignment: free}} =
        Projects.create_task_with_assignment(
          ctx.root.uuid,
          %{"title" => "free", "ad_hoc" => true},
          %{"status" => "todo", "optional" => true},
          checks: [%{"phase" => "start", "title" => "Keys"}]
        )

      lv = page(ctx)

      assert has_element?(lv, "#row-skip-#{dom(lv, free)}")
      refute has_element?(lv, "#row-skip-#{dom(lv, free)}[aria-disabled=true]")
    end
  end

  describe "names are in the viewer's language" do
    defp translated!(row) do
      task = Projects.get_assignment(row.uuid).task

      {:ok, _} =
        Projects.update_task(task, %{"translations" => %{"et" => %{"title" => "Esimene samm"}}})

      row
    end

    defp estonian(ctx) do
      session = %{
        "id" => ctx.root.uuid,
        "current_user_uuid" => ctx.admin.uuid,
        "locale" => "et"
      }

      {:ok, lv, _} = live_isolated(ctx.conn, ProjectShowLive, session: session)
      lv
    end

    test "in the reopen window", ctx do
      translated!(ctx.first)
      {:ok, _} = Projects.complete_assignment(ctx.first, nil)
      lv = estonian(ctx)
      render_click(lv, "ask_reopen", %{"uuid" => ctx.first.uuid})

      assert lv |> element("#project-reopen-#{ctx.root.uuid}") |> render() =~ "Esimene samm"
    end

    test "in the list of removed lines still kept", ctx do
      {:ok, _} = Outline.sync(ctx.root.uuid, [%{"text" => "Worked on"}], [])
      row = Enum.find(Projects.list_assignments(ctx.root.uuid), &(&1.uuid != ctx.first.uuid))
      translated!(row)
      {:ok, _} = Projects.update_assignment_form(row, %{"description" => "notes"})
      lv = estonian(ctx)

      render_hook(lv, "outline_sync", %{
        "lines" => [%{"id" => ctx.first.uuid, "text" => "first", "depth" => 0}],
        "known" => [ctx.first.uuid, row.uuid]
      })

      tray = lv |> element("#outline-held-#{ctx.root.uuid}") |> render()
      assert tray =~ ~r/line-through">\s*Esimene samm/
      assert tray =~ "„Esimene samm“"
    end

    test "in the Not needed question", ctx do
      row =
        translated!(task!(ctx.root, "opt", [], %{"optional" => true, "status" => "todo"}))

      lv = estonian(ctx)

      assert lv |> element("#row-skip-#{dom(lv, row)}") |> render() =~ "Esimene samm"
    end
  end
end
