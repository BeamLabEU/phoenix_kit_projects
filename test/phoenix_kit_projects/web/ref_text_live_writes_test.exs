defmodule PhoenixKitProjects.Web.RefTextLiveWritesTest do
  @moduledoc """
  The project page writes three comments of its own, not through the
  comments box: the Done note, the notes handed on to what a task lets
  start, and the reopen's reason. Each is `RefText.expand/1`ed, so a short
  ref typed in them (`#KEY-42`) is stored as that task's mention token, as
  everywhere else a person writes.
  """

  use PhoenixKitProjects.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.Schemas.Assignment
  alias PhoenixKitProjects.Test.Repo

  setup %{conn: conn} do
    {:ok, _} = Settings.update_setting("comments_enabled", "true")
    on_exit(fn -> Settings.update_setting("comments_enabled", "false") end)
    :ok = PhoenixKitProjects.DataCase.with_comments_module()

    {:ok, user} =
      Auth.register_user(%{
        "email" => "reftext-#{System.unique_integer([:positive])}@example.com",
        "password" => "ActorPass123!"
      })

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))

    project = fixture_project(%{"start_mode" => "immediate"})
    {:ok, _} = Projects.start_project(project)
    project = Projects.get_project!(project.uuid)

    consult = assignment!(project, "Consultation", %{"status" => "todo"})
    measure = assignment!(project, "Measurement")
    {:ok, _} = Projects.add_dependency(measure.uuid, consult.uuid)
    target = Projects.get_assignment(assignment!(project, "Drawings").uuid)

    {:ok,
     conn: conn,
     project: project,
     consult: consult,
     measure: measure,
     ref: Assignment.ref(target),
     token: "#[project_task:#{target.uuid}|#{Assignment.ref(target)}]"}
  end

  defp assignment!(project, title, attrs \\ %{}) do
    task = fixture_task(%{"title" => title})

    {:ok, a} =
      Projects.create_assignment(
        Map.merge(%{"project_uuid" => project.uuid, "task_uuid" => task.uuid}, attrs)
      )

    a
  end

  defp show(ctx), do: live(ctx.conn, "/en/admin/projects/#{ctx.project.uuid}")

  defp contents(uuid),
    do: "assignment" |> PhoenixKitComments.list_comments(uuid) |> Enum.map(& &1.content)

  test "a ref in the Done note is stored as the task's token", ctx do
    {:ok, view, _html} = show(ctx)
    render_click(view, "complete", %{"uuid" => ctx.consult.uuid})

    render_submit(view, "next_up_confirm", %{
      "uuid" => ctx.consult.uuid,
      "done_note" => "Done, see ##{ctx.ref}."
    })

    assert contents(ctx.consult.uuid) == ["Done, see #{ctx.token}."]
  end

  test "a ref in a note handed on to the next task is stored as the task's token", ctx do
    {:ok, view, _html} = show(ctx)
    render_click(view, "ask_ready", %{"uuid" => ctx.measure.uuid})

    render_submit(view, "next_up_confirm", %{
      "uuid" => ctx.measure.uuid,
      "notes" => %{ctx.measure.uuid => "Use ##{ctx.ref} for the sizes."}
    })

    assert contents(ctx.measure.uuid) == ["Use #{ctx.token} for the sizes."]
  end

  test "a ref in the reopen's reason is stored as the task's token", ctx do
    {:ok, _} =
      ctx.consult
      |> Ecto.Changeset.change(status: "done")
      |> Repo.update()

    {:ok, view, _html} = show(ctx)

    render_click(view, "reopen", %{
      "uuid" => ctx.consult.uuid,
      "reason" => "Redo per ##{ctx.ref}."
    })

    assert Projects.get_assignment(ctx.consult.uuid).status == "todo"
    assert contents(ctx.consult.uuid) == ["Redo per #{ctx.token}."]
  end
end
