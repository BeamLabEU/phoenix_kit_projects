defmodule PhoenixKitProjects.Web.BlockAnswerTest do
  @moduledoc """
  How the turn enters a block, the finer points: it is entered in the same
  Done, unasked; a step put back is left alone; the release is
  written down, told once and never gets in the way of the Done.
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias Ecto.Adapters.SQL
  alias PhoenixKitProjects.{Handoffs, Projects}
  alias PhoenixKitProjects.Test.Repo

  defp block!(parent, name) do
    {child, link} = subproject!(parent, name)
    {child, Projects.get_assignment(link.uuid)}
  end

  defp step!(project, title, person),
    do: task!(project, title, [{"person", person.uuid}], %{"status" => "waiting"})

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    row
  end

  defp status(row), do: Projects.get_assignment(row.uuid).status

  defp notices(person) do
    Repo.all(
      from(e in PhoenixKit.Activity.Entry,
        where: e.action == "projects.assignment_ready" and e.target_uuid == ^person.user_uuid
      )
    )
  end

  defp finish!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.complete_assignment(row, nil)
    Projects.recompute_project_completion(row.project_uuid)
  end

  defp reopen!(row) do
    row = Projects.get_assignment(row.uuid)
    {:ok, _} = Projects.reopen_assignment(row)
    Projects.recompute_project_completion(row.project_uuid)
  end

  # A flagged route as a copy leaves it: One (x) → Two ([Site: visit] and
  # nothing before it).
  defp route(_context \\ %{}) do
    PhoenixKitProjects.Extensions.Registry.refresh()
    user!("first")
    [a, b] = for n <- ~w(a b), do: person!(user!(n))
    route = fixture_project(%{"start_mode" => "immediate"})
    flag!(route)
    passing!(route)
    {one, one_link} = block!(route, "One")
    x = step!(one, "x", a)
    {two, two_link} = block!(route, "Two")
    {site, site_link} = block!(two, "Site")
    visit = step!(site, "visit", b)
    after!(two_link, one_link)

    %{
      a: a,
      b: b,
      route: route,
      one: one,
      two: two,
      one_link: one_link,
      two_link: two_link,
      site: site,
      site_link: site_link,
      x: x,
      visit: visit
    }
  end

  describe "the block behind a finished one" do
    setup %{conn: conn} do
      ctx = route()
      conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
      {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.one.uuid}")
      render_click(lv, "complete", %{"uuid" => ctx.x.uuid})
      render_submit(lv, "next_up_confirm", %{"uuid" => ctx.x.uuid, "done_note" => "Gate 4711"})
      Map.merge(ctx, %{lv: lv, conn: conn})
    end

    test "is entered in the same Done, its people told once, with the comment", ctx do
      assert status(ctx.one_link) == "done"
      assert status(ctx.two_link) == "todo"
      assert status(ctx.visit) == "todo"
      assert [notice] = notices(ctx.b)
      assert notice.metadata["note"] == "Gate 4711"
    end

    test "nothing is asked about it", ctx do
      refute has_element?(ctx.lv, "[id^=next-up-form-]")
    end

    test "reopening and closing again tells nobody twice", ctx do
      reopen!(ctx.x)
      {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{ctx.one.uuid}")
      render_click(lv, "complete", %{"uuid" => ctx.x.uuid})
      render_submit(lv, "next_up_confirm", %{"uuid" => ctx.x.uuid})

      assert status(ctx.two_link) == "todo"
      assert status(ctx.visit) == "todo"
      assert length(notices(ctx.b)) == 1
    end
  end

  describe "a comment in the task's own Done dialog" do
    setup :route

    test "the Done's own note reaches a listed block with no comment of its own",
         %{conn: conn} = ctx do
      y = step!(ctx.two, "y", ctx.a)
      {inner, inner_link} = block!(ctx.two, "Inner")
      z = step!(inner, "z", ctx.b)
      after!(inner_link, y)
      finish!(ctx.x)
      Repo.update!(Ecto.Changeset.change(inner_link, status: "waiting"))

      conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
      {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.two.uuid}")
      render_click(lv, "complete", %{"uuid" => y.uuid})

      # Listed, and with nothing to keep idle.
      assert has_element?(lv, "#next-up-task-#{inner_link.uuid}")
      refute has_element?(lv, "[phx-click='next_up_toggle_idle']")

      render_submit(lv, "next_up_confirm", %{
        "uuid" => y.uuid,
        "done_note" => "Use the back door",
        "notes" => %{inner_link.uuid => ""}
      })

      assert status(z) == "todo"
      assert Enum.any?(notices(ctx.b), &(&1.metadata["note"] == "Use the back door"))
    end

    test "reaches the people in the block that follows it", %{conn: conn} = ctx do
      y = step!(ctx.two, "y", ctx.a)
      {inner, inner_link} = block!(ctx.two, "Inner")
      z = step!(inner, "z", ctx.b)
      after!(inner_link, y)
      finish!(ctx.x)
      before = length(notices(ctx.b))

      conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
      {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.two.uuid}")
      render_click(lv, "complete", %{"uuid" => y.uuid})

      # The block's row is listed for who hears of it, with nothing to hold.
      refute has_element?(
               lv,
               "[phx-click='next_up_toggle_idle'][phx-value-uuid='#{inner_link.uuid}']"
             )

      render_click(lv, "next_up_toggle_idle", %{"uuid" => inner_link.uuid})

      render_submit(lv, "next_up_confirm", %{
        "uuid" => y.uuid,
        "notes" => %{inner_link.uuid => "Use the back door"}
      })

      assert status(z) == "todo"
      assert length(notices(ctx.b)) == before + 1
      assert Enum.any?(notices(ctx.b), &(&1.metadata["note"] == "Use the back door"))
    end
  end

  describe "a waiting block row where the turn passes" do
    setup %{conn: conn} do
      ctx = route()
      wait = fn -> Repo.update!(Ecto.Changeset.change(ctx.two_link, status: "waiting")) end
      conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
      Map.merge(ctx, %{wait: wait, conn: conn})
    end

    test "is released and entered with the Done, with nothing to hold", ctx do
      ctx.wait.()
      {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{ctx.one.uuid}")
      render_click(lv, "complete", %{"uuid" => ctx.x.uuid})

      render_submit(lv, "next_up_confirm", %{"uuid" => ctx.x.uuid, "done_note" => "Gate 4711"})

      assert status(ctx.two_link) == "todo"
      assert status(ctx.visit) == "todo"
      assert [notice] = notices(ctx.b)
      assert notice.metadata["note"] == "Gate 4711"
    end

    test "one a person put back to waiting stays", ctx do
      ctx.wait.()

      PhoenixKitProjects.Activity.log("projects.assignment_made_idle",
        resource_type: "assignment",
        resource_uuid: ctx.two_link.uuid,
        tell: false,
        metadata: %{}
      )

      {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{ctx.one.uuid}")
      render_click(lv, "complete", %{"uuid" => ctx.x.uuid})
      render_submit(lv, "next_up_confirm", %{"uuid" => ctx.x.uuid})

      assert status(ctx.two_link) == "waiting"
      assert status(ctx.visit) == "waiting"
      assert notices(ctx.b) == []
    end
  end

  describe "entering a held block" do
    setup :route

    test "a step's note does not stay in the process", ctx do
      step = %{step_uuid: ctx.x.uuid, project_uuid: ctx.one.uuid, note: "once"}
      assert Handoffs.enter([step]) == :ok
      assert status(ctx.x) == "todo"
      assert Process.get(:projects_handoff_overrides) == nil
    end

    test "never raises", ctx do
      block = %{link_uuid: ctx.two_link.uuid, child_uuid: ctx.two.uuid}

      Repo.transaction(fn ->
        {:error, _} = SQL.query(Repo, "SELECT * FROM no_such_table", [])
        assert Handoffs.enter([block]) == :ok
        Repo.rollback(:done)
      end)
    end
  end

  describe "a release" do
    setup :route

    test "is written in the step's history", ctx do
      finish!(ctx.x)

      assert [entry] =
               Repo.all(
                 from(e in PhoenixKit.Activity.Entry,
                   where:
                     e.action == "projects.assignment_made_ready" and
                       e.resource_uuid == ^ctx.visit.uuid
                 )
               )

      assert entry.metadata["auto"]
    end

    test "is not repeated for a step put back to waiting", %{conn: conn} = ctx do
      finish!(ctx.x)
      conn = put_test_scope(conn, fake_scope(user_uuid: user!("admin").uuid))
      {:ok, lv, _} = live(conn, "/en/admin/projects/#{ctx.site.uuid}")
      render_click(lv, "make_idle", %{"uuid" => ctx.visit.uuid})
      assert status(ctx.visit) == "waiting"

      reopen!(ctx.x)
      finish!(ctx.x)

      assert status(ctx.visit) == "waiting"
      assert length(notices(ctx.b)) == 1
    end

    test "leaves a step somebody started in the meantime", ctx do
      uuid = ctx.visit.uuid
      {:ok, dumped} = Ecto.UUID.dump(uuid)
      test = self()

      :telemetry.attach(
        "start-meanwhile",
        [:phoenix_kit_projects, :test, :repo, :query],
        fn _, _, meta, _ ->
          if meta.source == "phoenix_kit_project_assignments" and self() == test and
               Enum.any?(meta.params, &(&1 in [uuid, dumped])) and
               String.starts_with?(meta.query, "SELECT") and !Process.put(:started, true) do
            Repo.update_all(
              from(a in PhoenixKitProjects.Schemas.Assignment, where: a.uuid == ^uuid),
              set: [status: "in_progress"]
            )
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("start-meanwhile") end)

      finish!(ctx.x)

      assert Process.get(:started)
      assert status(ctx.visit) == "in_progress"
    end

    test "tells a person on two first steps of a block once", ctx do
      step!(ctx.site, "also", ctx.b)

      finish!(ctx.x)

      assert [notice] = notices(ctx.b)
      assert notice.metadata["more"] == 1
    end

    # A read that fails in the database: every one after it in the same
    # transaction raises.
    test "that fails does not break the write that caused it", ctx do
      release = %{
        uuid: ctx.two_link.uuid,
        project_uuid: ctx.route.uuid,
        from: "waiting",
        to: "todo"
      }

      Repo.transaction(fn ->
        {:error, _} = SQL.query(Repo, "SELECT * FROM no_such_table", [])
        assert Handoffs.statuses_changed([release], :direct) == :ok
        Repo.rollback(:done)
      end)

      finish!(ctx.x)

      assert [_] = notices(ctx.b)
    end

    test "waits for the block above: a step closed early opens nothing ahead", ctx do
      y = step!(ctx.two, "y", ctx.a)
      {inner, inner_link} = block!(ctx.two, "Inner")
      z = step!(inner, "z", ctx.a)
      after!(inner_link, y)

      finish!(y)
      assert status(z) == "waiting"

      finish!(ctx.x)
      assert status(z) == "todo"
    end
  end
end
