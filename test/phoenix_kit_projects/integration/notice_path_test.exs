defmodule PhoenixKitProjects.Integration.NoticePathTest do
  @moduledoc """
  `phoenix_kit_project_notice_path/3`: a host names the page a notice of its
  project should lead to.
  """

  use PhoenixKitProjects.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Notices, Projects}

  defmodule Host do
    def phoenix_kit_project_notice_path(root, assignment, recipient) do
      send(:notice_path_test, {:asked, root.uuid, assignment && assignment.uuid})
      send(:notice_path_test, {:for, recipient && recipient.uuid})

      case Application.get_env(:phoenix_kit_projects, :test_notice_path) do
        :raise -> raise "no"
        :exit -> exit(:no)
        :throw -> throw(:no)
        :locale -> "/" <> Gettext.get_locale()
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

  test "asks for the person the notice is for", ctx do
    answer("/orders/7/project")
    link(ctx, Projects.get_assignment(ctx.mine.uuid))

    assert_received {:for, recipient}
    assert recipient == ctx.user.uuid
  end

  defp line(uuid, reader) do
    a = Projects.get_assignment(uuid)
    Notices.line("projects.assignment_created", a, "Max", %{}, "en", reader)
  end

  test "a task in a block is named with the whole project first", ctx do
    flag!(ctx.top)

    assert line(ctx.mine.uuid, ctx.user.uuid) =~
             ~r/\A#{ctx.top.name} · #{ctx.block.name}: Max gave you a task/

    flat = fixture_project()
    task = task!(flat, "Alone")
    assert line(task.uuid, ctx.user.uuid) == "Max gave you a task: “Alone” · #{flat.name}"
  end

  test "the whole project is not named to someone who may not open it", ctx do
    # The tree of the setup is flagged from "Route" down: the top is closed.
    for reader <- [ctx.user.uuid, nil] do
      text = line(ctx.mine.uuid, reader)

      refute text =~ ctx.top.name
      assert text =~ ~r/\AMax gave you a task: .* · #{ctx.block.name}\z/
    end
  end

  test "a member of the block alone is not told the name above it" do
    top = fixture_project()
    {block, _} = subproject!(top, "Closed")
    task = task!(block, "Sand")
    member = user!("member")
    {:ok, _} = PhoenixKitProjects.Members.add_member(block, member.uuid, role: "member")

    Notices.notify("projects.assignment_ready", Projects.get_assignment(task.uuid),
      actor_uuid: nil,
      recipients: [member.uuid]
    )

    [text] =
      Repo.all(
        from(e in PhoenixKit.Activity.Entry,
          where: e.action == "projects.assignment_ready" and e.target_uuid == ^member.uuid,
          select: e.metadata["notification_text"]
        )
      )

    assert text =~ block.name
    refute text =~ top.name
  end

  test "no provider leaves the module's link", ctx do
    assert own_link(ctx) =~ ctx.mine.uuid
    refute_received {:asked, _, _}
  end

  test "nil, a raise and anything not a local path leave it", ctx do
    own = own_link(ctx)

    for path <- [
          nil,
          :raise,
          :exit,
          :throw,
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
