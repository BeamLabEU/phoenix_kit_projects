defmodule PhoenixKitProjects.Integration.NoticePathTest do
  @moduledoc """
  `phoenix_kit_project_notice_path/2`: a host names the page a notice of its
  project should lead to.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Notices, Projects}

  defmodule Host do
    def phoenix_kit_project_notice_path(root, assignment) do
      send(:notice_path_test, {:asked, root.uuid, assignment && assignment.uuid})

      case Application.get_env(:phoenix_kit_projects, :test_notice_path) do
        :raise -> raise "no"
        :slow -> Process.sleep(2_000) && "/late"
        :locale -> "/" <> Gettext.get_locale()
        :linked_crash -> spawn_link(fn -> exit(:boom) end) && Process.sleep(500) && "/late"
        path -> path
      end
    end
  end

  setup do
    Process.register(self(), :notice_path_test)
    before = Application.get_env(:phoenix_kit_projects, :extension_providers)
    Application.put_env(:phoenix_kit_projects, :extension_providers, [Host])

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_projects, :test_notice_path)

      if before,
        do: Application.put_env(:phoenix_kit_projects, :extension_providers, before),
        else: Application.delete_env(:phoenix_kit_projects, :extension_providers)
    end)

    tree!(:person)
  end

  defp answer(path), do: Application.put_env(:phoenix_kit_projects, :test_notice_path, path)

  defp link(ctx, subject) do
    Notices.notify("projects.assignment_ready", subject,
      actor_uuid: nil,
      recipients: [ctx.user.uuid]
    )

    [entry | _] =
      Repo.all(
        from(e in PhoenixKit.Activity.Entry,
          where: e.action == "projects.assignment_ready" and e.target_uuid == ^ctx.user.uuid,
          order_by: [desc: e.inserted_at, desc: e.uuid],
          limit: 1
        )
      )

    entry.metadata["notification_link"]
  end

  defp own_link(ctx) do
    before = Application.get_env(:phoenix_kit_projects, :extension_providers)
    Application.put_env(:phoenix_kit_projects, :extension_providers, [])
    link = link(ctx, Projects.get_assignment(ctx.mine.uuid))
    Application.put_env(:phoenix_kit_projects, :extension_providers, before)
    link
  end

  test "a task inside nested blocks asks with the project at the top", ctx do
    answer("/orders/7/project")

    assert link(ctx, Projects.get_assignment(ctx.mine.uuid)) == "/orders/7/project"
    assert_received {:asked, root, task}
    assert root == ctx.top.uuid
    assert task == ctx.mine.uuid
  end

  test "the path is asked in the reader's language", ctx do
    Repo.update_all(
      from(u in PhoenixKit.Users.Auth.User, where: u.uuid == ^ctx.user.uuid),
      set: [custom_fields: %{"preferred_locale" => "et"}]
    )

    answer(:locale)
    assert link(ctx, Projects.get_assignment(ctx.mine.uuid)) == "/et"
  end

  test "a process the host linked that crashes does not reach the writer", ctx do
    own = own_link(ctx)
    answer(:linked_crash)
    assert link(ctx, Projects.get_assignment(ctx.mine.uuid)) == own
  end

  test "no provider leaves the module's link", ctx do
    assert own_link(ctx) =~ ctx.mine.uuid
    refute_received {:asked, _, _}
  end

  test "nil, a raise, a slow answer and anything not a local path leave it", ctx do
    own = own_link(ctx)

    for path <- [
          nil,
          :raise,
          :slow,
          "https://elsewhere.example/x",
          "//elsewhere.example/x",
          "/\\elsewhere.example",
          "relative/path",
          "/line\nbreak",
          42
        ] do
      answer(path)
      assert {path, link(ctx, Projects.get_assignment(ctx.mine.uuid))} == {path, own}
    end
  end
end
