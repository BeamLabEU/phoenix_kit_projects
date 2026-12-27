defmodule PhoenixKitProjects.Web.ConditionsFlagTest do
  @moduledoc """
  The `conditions` flag: off, a condition cannot be added; the ones a task
  has stay in sight, can be removed and go on holding the task.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Checks, Features, Projects}

  setup %{conn: conn} do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "conditions-#{System.unique_integer([:positive])}@example.com",
        "password" => "ValidPassword123!"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    {:ok, conn: conn, project: project, user: user}
  end

  defp task!(project, checks) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "Fit", "ad_hoc" => true},
        %{"status" => "todo"},
        checks: checks
      )

    a
  end

  defp start!(title), do: [%{"phase" => "start", "title" => title}]

  defp titles(a), do: Enum.map(Checks.list(a.uuid), & &1.title)

  defp edit(ctx, a),
    do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/#{a.uuid}/edit")

  defp new_form(ctx), do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}/assignments/new")

  defp on!(project) do
    {:ok, project} = Features.set_flags(project, %{"conditions" => true})
    project
  end

  describe "the flag" do
    test "is off unless the site or the project turns it on, and no part of Full", ctx do
      refute Features.on?(ctx.project, "conditions")
      refute Map.has_key?(Features.get_preset("full").flags, "conditions")

      {:ok, _} = Features.set_site_default("conditions", true)
      assert Features.on?(ctx.project, "conditions")

      {:ok, project} = Features.set_flags(ctx.project, %{"conditions" => false})
      refute Features.on?(project, "conditions")
    end
  end

  test "the embedded preset leaves it to the site's default", ctx do
    {:ok, project} = Features.apply_preset(ctx.project, "embedded")
    refute Features.on?(project, "conditions")

    {:ok, _} = Features.set_site_default("conditions", true)
    assert Features.on?(project, "conditions")
  end

  describe "a new task's form" do
    test "off: no section, and a forged add writes nothing", ctx do
      {:ok, view, _} = new_form(ctx)

      refute has_element?(view, "[id^=checks-section-]")
      refute has_element?(view, "[id^=check-add-form-]")
      render_submit(view, "check_add", %{"phase" => "start", "title" => "Keys"})
      render_submit(view, "check_add_system", %{"phase" => "start", "check_key" => "host.paid"})
      view |> form("#assignment-form", task: %{"title" => "Fit"}) |> render_submit()

      assert [a] = Projects.list_assignments(ctx.project.uuid)
      assert Checks.list(a.uuid) == []
    end

    test "on: the section is there", ctx do
      on!(ctx.project)
      {:ok, view, _} = new_form(ctx)

      assert has_element?(view, "[id^=checks-section-]")
      assert has_element?(view, "[id^=check-add-form-]")
    end
  end

  describe "a task that has conditions, flag off" do
    test "shows them without an add box; a plain save keeps them holding", ctx do
      a = task!(ctx.project, start!("Keys"))
      {:ok, view, _} = edit(ctx, a)

      assert has_element?(view, "[id^=check-title-]")
      refute has_element?(view, "[id^=check-add-]")
      render_submit(view, "check_add", %{"phase" => "start", "title" => "More"})
      view |> form("#assignment-form") |> render_submit()

      assert titles(a) == ["Keys"]

      assert {:error, _} =
               Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{
                 status: "in_progress"
               })

      [check] = Checks.list(a.uuid)
      assert {:ok, _} = Checks.tick(check.uuid, assignment_uuid: a.uuid)

      assert {:ok, _} =
               Projects.update_assignment_status(Projects.get_assignment(a.uuid), %{
                 status: "in_progress"
               })
    end

    test "its buttons name the condition", ctx do
      a = task!(ctx.project, start!("Keys"))
      {:ok, view, _} = edit(ctx, a)

      for {button, label} <- [up: "up", down: "down", remove: "Remove"] do
        element = "[id^=check-#{button}-][aria-label*='“Keys”']"
        assert view |> element(element) |> render() =~ label
      end
    end

    test "lets one be removed", ctx do
      a = task!(ctx.project, start!("Keys"))
      {:ok, view, _} = edit(ctx, a)

      view |> element("[id^=check-remove-]") |> render_click()
      view |> form("#assignment-form") |> render_submit()

      assert Checks.list(a.uuid) == []
    end

    test "is tickable on the project page", ctx do
      a = task!(ctx.project, start!("Keys"))
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}")

      assert has_element?(view, "#checks-#{a.uuid} [role=checkbox]:not([disabled])")
    end
  end

  describe "a block inside a project" do
    setup ctx do
      {:ok, %{child_project: block}} =
        Projects.create_subproject(ctx.project.uuid, %{
          "name" => "Block #{System.unique_integer([:positive])}",
          "start_mode" => "immediate"
        })

      {:ok, block: block, a: task!(block, [])}
    end

    defp block_edit(ctx),
      do: live(ctx.conn, "/en/admin/projects/#{ctx.block.uuid}/assignments/#{ctx.a.uuid}/edit")

    test "takes the flag from above: the add box and the event work", ctx do
      on!(ctx.project)
      {:ok, view, _} = block_edit(ctx)

      assert has_element?(view, "[id^=check-add-form-]")
      render_submit(view, "check_add", %{"phase" => "start", "title" => "Keys"})
      view |> form("#assignment-form") |> render_submit()

      assert titles(ctx.a) == ["Keys"]
    end

    test "off everywhere: both are refused", ctx do
      {:ok, view, _} = block_edit(ctx)

      refute has_element?(view, "[id^=check-add-form-]")
      render_submit(view, "check_add", %{"phase" => "start", "title" => "Keys"})
      view |> form("#assignment-form") |> render_submit()

      assert titles(ctx.a) == []
    end

    test "its own switch does not reach the project above", ctx do
      on!(ctx.block)
      a = task!(ctx.project, [])
      {:ok, view, _} = edit(ctx, a)

      refute has_element?(view, "[id^=check-add-form-]")
    end
  end

  describe "a template" do
    test "takes its own switch", ctx do
      template = on!(fixture_template())
      a = task!(template, [])

      {:ok, view, _} =
        live(ctx.conn, "/en/admin/projects/#{template.uuid}/assignments/#{a.uuid}/edit")

      assert has_element?(view, "[id^=check-add-form-]")
    end
  end

  describe "the library task's form follows the site default" do
    test "off: nothing to add", ctx do
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/tasks/new")

      refute has_element?(view, "#checks-section-task")
      render_submit(view, "check_add", %{"phase" => "start", "title" => "Keys"})
      refute has_element?(view, "[id^=check-title-]")
    end

    test "on: the section is there", ctx do
      {:ok, _} = Features.set_site_default("conditions", true)
      {:ok, view, _} = live(ctx.conn, "/en/admin/projects/tasks/new")

      assert has_element?(view, "#check-add-form-task-start")
    end
  end
end
