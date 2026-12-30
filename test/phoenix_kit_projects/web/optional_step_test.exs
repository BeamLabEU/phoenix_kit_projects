defmodule PhoenixKitProjects.Web.OptionalStepTest do
  @moduledoc """
  A step that may not be needed: an `optional` task is closed as done and
  marked `skipped`. It asks the strict order as a Done does and not the
  conditions, and nobody is told that it "is done".
  """

  use PhoenixKitProjects.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Checks, Features, Members, Projects, TaskConversion}
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Test.Repo

  setup %{conn: conn} do
    PhoenixKitProjects.Extensions.Registry.refresh()
    admin = user!("admin")

    %{
      admin: admin,
      conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid)),
      project: strict(fixture_project(%{"start_mode" => "immediate"}))
    }
  end

  defp strict(project) do
    {:ok, project} =
      Features.set_flags(project, %{"strict_order" => true, "turn_passing" => true})

    under_way!(project)
  end

  defp step!(project, title, attrs \\ %{}) do
    task!(project, title, attrs["assignees"] || [], Map.delete(attrs, "assignees"))
  end

  defp optional!(project, title, attrs \\ %{}),
    do: step!(project, title, Map.put(attrs, "optional", true))

  defp after!(row, before) do
    {:ok, _} = Projects.add_dependency(row.uuid, before.uuid)
    row
  end

  defp fresh(row), do: Projects.get_assignment(row.uuid)

  defp skip(row, opts \\ []) do
    Projects.update_assignment_status(
      Keyword.get(opts, :as, fresh(row)),
      %{status: "done", skipped: true, progress_pct: 100, completed_at: DateTime.utc_now()}
    )
  end

  defp page(ctx, project \\ nil) do
    {:ok, lv, _} = live(ctx.conn, "/en/admin/projects/#{(project || ctx.project).uuid}")
    lv
  end

  describe "the write" do
    test "closes the row as skipped and says so in the event", %{project: p} do
      a = optional!(p, "a")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(p.uuid))

      assert {:ok, %{status: "done", skipped: true}} = skip(a)

      uuid = a.uuid

      assert_receive {:projects, :assignment_status_changed,
                      %{uuid: ^uuid, to: "done", skipped: true}}
    end

    test "an ordinary Done carries no mark", %{project: p} do
      a = optional!(p, "a")
      ProjectsPubSub.subscribe(ProjectsPubSub.topic_project(p.uuid))

      {:ok, done} = Projects.complete_assignment(a, nil)

      refute done.skipped
      assert_receive {:projects, :assignment_status_changed, payload}
      refute Map.has_key?(payload, :skipped)
    end

    test "is only for an optional row that is not done", %{project: p} do
      required = step!(p, "required")
      assert {:error, %Ecto.Changeset{}} = skip(required)
      assert fresh(required).status == "todo"

      a = optional!(p, "a")
      {:ok, _} = Projects.complete_assignment(a, nil)
      assert {:error, %Ecto.Changeset{}} = skip(a)
      refute fresh(a).skipped
    end

    test "reads the row as stored, not the caller's copy", %{project: p} do
      a = optional!(p, "a")
      stale = fresh(a)

      from(x in Assignment, where: x.uuid == ^a.uuid)
      |> Repo.update_all(set: [optional: false])

      assert {:error, %Ecto.Changeset{}} = skip(a, as: stale)
      assert fresh(a).status == "todo"
    end

    test "asks the order as closing does", %{project: p} do
      first = step!(p, "first")
      a = p |> optional!("a", %{"status" => "waiting"}) |> after!(first)

      assert {:error, {:refused, [%{kind: :order}]}} = skip(a)
      assert fresh(a).status == "waiting"
    end

    test "does not ask the conditions", %{project: p} do
      a = optional!(p, "a")
      {:ok, _} = Checks.replace(a, [%{"title" => "Guards are on", "phase" => "finish"}])

      assert {:error, {:refused, _}} = Projects.complete_assignment(fresh(a), nil)
      assert {:ok, %{skipped: true}} = skip(a)
    end

    test "leaves a task with open subtasks alone", %{project: p} do
      a = optional!(p, "a")
      sub = subtask!(a, "sub")

      assert {:error, %Ecto.Changeset{}} = skip(a)
      assert fresh(a).status == "todo"
      assert fresh(sub).status != "done"
    end

    test "is never set by a form", %{project: p} do
      a = optional!(p, "a")

      {:ok, _} = Projects.update_assignment_form(a, %{"status" => "done", "skipped" => "true"})

      refute fresh(a).skipped
      {:ok, _} = Projects.update_assignment_form(fresh(a), %{"skipped" => "true"})
      refute fresh(a).skipped
    end

    test "leaving done clears the mark, on a stale copy too", %{project: p} do
      a = optional!(p, "a")
      stale = fresh(a)
      {:ok, skipped} = skip(a)

      {:ok, _} = Projects.reopen_assignment(skipped)
      assert {fresh(a).status, fresh(a).skipped} == {"todo", false}

      {:ok, _} = skip(a)
      {:ok, _} = Projects.update_assignment_status(stale, %{status: "waiting"})
      assert {fresh(a).status, fresh(a).skipped} == {"waiting", false}

      {:ok, _} = skip(a)
      {:ok, _} = Projects.update_assignment_form(fresh(a), %{"status" => "todo"})
      refute fresh(a).skipped
    end

    test "a subtask added under a skipped task reopens it without the mark", %{project: p} do
      a = optional!(p, "a")
      {:ok, _} = skip(a)

      {:ok, _} =
        PhoenixKitProjects.Outline.sync(
          p.uuid,
          [%{"id" => a.uuid, "text" => "a"}] ++
            [%{"text" => "under", "depth" => 1}],
          [a.uuid]
        )

      assert fresh(a).status != "done"
      refute fresh(a).skipped
    end
  end

  describe "the turn" do
    test "passes on, and the next person is not told it is done", %{project: p} do
      user!("first")
      worker = user!("worker")
      person = person!(worker)
      a = optional!(p, "a")

      b =
        p
        |> step!("b", %{"status" => "waiting", "assignees" => [{"person", person.uuid}]})
        |> after!(a)

      {:ok, _} = skip(a)

      assert fresh(b).status == "todo"

      assert [text] =
               Repo.all(
                 from(e in PhoenixKit.Activity.Entry,
                   where:
                     e.action == "projects.assignment_ready" and e.target_uuid == ^worker.uuid,
                   select: e.metadata["notification_text"]
                 )
               )

      assert text =~ "“b” can be started"
      refute text =~ "is done"
    end
  end

  describe "copies" do
    test "a template's copy keeps optional" do
      template = strict(fixture_template())
      optional!(template, "maybe")

      {:ok, project} =
        Projects.create_project_from_template(template.uuid, %{"name" => "From it"})

      assert [%{optional: true, skipped: false}] = Projects.list_assignments(project.uuid)
    end

    test "a repeating task's next occurrence keeps optional, not the mark", %{project: p} do
      a = optional!(p, "weekly", %{"repeat_rule" => %{"every" => 1, "unit" => "week"}})

      {:ok, _} = skip(a)

      next = p.uuid |> Projects.list_assignments() |> Enum.find(&(&1.uuid != a.uuid))
      assert {next.optional, next.skipped} == {true, false}
    end

    test "a skipped task made a sub-project is not marked", %{project: p} do
      a = optional!(p, "a")
      {:ok, _} = skip(a)

      {:ok, %{assignment: link}} = TaskConversion.to_subproject(fresh(a))

      refute link.skipped
    end
  end

  describe "the page" do
    test "the button is drawn on an optional open row only", %{project: p} = ctx do
      a = optional!(p, "a")
      required = step!(p, "required")
      closed = optional!(p, "closed")
      {:ok, _} = Projects.complete_assignment(closed, nil)

      lv = page(ctx)

      assert has_element?(lv, "#row-skip-#{a.uuid}")
      refute has_element?(lv, "#row-skip-#{required.uuid}")
      refute has_element?(lv, "#row-skip-#{closed.uuid}")
    end

    test "asks, then marks the row, and the badge and history say so", %{project: p} = ctx do
      a = optional!(p, "a")
      lv = page(ctx)

      html = lv |> element("#row-skip-#{a.uuid}") |> render_click()
      assert html =~ "Mark “a” as not needed?"
      assert fresh(a).status == "todo"

      html = render_click(lv, "confirm_action_ok", %{})

      assert {fresh(a).status, fresh(a).skipped} == {"done", true}
      assert fresh(a).completed_by_uuid == ctx.admin.uuid
      assert html =~ "Not needed"
      refute has_element?(lv, "#row-skip-#{a.uuid}")
      assert_activity_logged("projects.assignment_skipped", resource_uuid: a.uuid)

      {:ok, _, history} = live(ctx.conn, "/en/admin/projects/#{p.uuid}/history")
      assert history =~ "marked as not needed:"
    end

    test "is refused to someone who may not move the task", %{project: p, conn: conn} do
      a = optional!(p, "a")
      user!("first")
      viewer = user!("viewer")
      {:ok, _} = Members.add_member(p, viewer.uuid, role: "viewer")
      {:ok, _} = PhoenixKitProjects.Authz.set_overrides(p, %{"update_status" => "managers"})

      {:ok, lv, _} =
        conn
        |> put_test_scope(worker_scope(viewer))
        |> live("/en/admin/projects/#{p.uuid}")

      refute has_element?(lv, "#row-skip-#{a.uuid}")
      render_click(lv, "skip_task", %{"uuid" => a.uuid})
      assert fresh(a).status == "todo"
    end

    test "says why where the order keeps the step", %{project: p} = ctx do
      first = step!(p, "first")
      a = p |> optional!("a", %{"status" => "waiting"}) |> after!(first)
      lv = page(ctx)

      html = render_click(lv, "skip_task", %{"uuid" => a.uuid})
      assert html =~ "Close these first: first"
      assert fresh(a).status == "waiting"
    end
  end

  describe "the form" do
    defp edit_form(ctx, project, row) do
      {:ok, lv, _} =
        live(ctx.conn, "/en/admin/projects/#{project.uuid}/assignments/#{row.uuid}/edit")

      lv
    end

    test "saves the box, on a project and on a template", %{project: p} = ctx do
      for project <- [p, strict(fixture_template())] do
        a = step!(project, "a")

        ctx
        |> edit_form(project, a)
        |> form("#assignment-form", assignment: %{"optional" => "true"})
        |> render_submit()

        assert fresh(a).optional
      end
    end

    test "a forged box is dropped where the order does not act", ctx do
      loose = fixture_project(%{"start_mode" => "immediate"})
      a = step!(loose, "a")

      ctx
      |> edit_form(loose, a)
      |> element("#assignment-form")
      |> render_submit(%{"assignment" => %{"optional" => "true"}})

      refute fresh(a).optional
    end

    test "offers the box only where the strict order acts", %{project: p} = ctx do
      loose = fixture_project(%{"start_mode" => "immediate"})

      for {project, drawn?} <- [{p, true}, {loose, false}] do
        a = step!(project, "a")

        {:ok, lv, _} =
          live(ctx.conn, "/en/admin/projects/#{project.uuid}/assignments/#{a.uuid}/edit")

        assert has_element?(lv, ~s(input[type="checkbox"][name="assignment[optional]"])) == drawn?
        # Where it is not offered, the form says where it would be.
        assert has_element?(lv, "#optional-needs-order-#{a.uuid}") == not drawn?
      end
    end
  end
end
