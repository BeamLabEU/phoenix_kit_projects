defmodule PhoenixKitProjects.Web.ProjectShowRightsReadsTest do
  @moduledoc """
  What the project page reads to know what its viewer may do does not grow
  with the number of its blocks: for a member, whose role is read from the
  database (a site admin's right is in the session).
  """

  use PhoenixKitProjects.LiveCase, async: false

  import PhoenixKitProjects.AssigneeFixtures

  alias PhoenixKitProjects.{Members, Projects, QueryCounter}

  # Where a role comes from: the seats, the group grants, the site roles.
  @role_tables ~w(phoenix_kit_project_members phoenix_kit_project_subject_grants
                  phoenix_kit_user_role_assignments)

  setup %{conn: conn} do
    # The first account of a site is its Owner.
    user!("first")
    member = user!("member")
    %{conn: put_test_scope(conn, worker_scope(member)), member: member}
  end

  # A project with `count` blocks of one task each, the viewer a member of all.
  defp page!(member, count, opts) do
    project = fixture_project(%{"start_mode" => "immediate"})
    if opts[:flag], do: flag!(project)
    task!(project, "Own")

    links =
      for n <- 1..count do
        {block, link} = subproject!(project, "Block #{n}")
        task!(block, "Step")
        {:ok, _} = Members.add_member(block, member.uuid, role: "member")
        link
      end

    {:ok, _} = Members.add_member(project, member.uuid, role: "member")
    if opts[:archived], do: {:ok, _} = Projects.archive_project(project)
    {project, links}
  end

  defp role_reads(fun) do
    statements = QueryCounter.statements(fun)

    for table <- @role_tables,
        do: {table, Enum.count(statements, &(&1 =~ ~s("#{table}")))}
  end

  for {name, opts} <- [
        {"an archived project", [archived: true]},
        {"assignee_access on", [flag: true]}
      ] do
    test "#{name}: opened, its blocks folded", %{conn: conn, member: member} do
      [few, many] =
        for count <- [1, 4] do
          {project, _} = page!(member, count, unquote(opts))
          role_reads(fn -> {:ok, _, _} = live(conn, "/en/admin/projects/#{project.uuid}") end)
        end

      assert few == many
      # It is this viewer's role that was read.
      assert Enum.all?(few, fn {_table, reads} -> reads > 0 end)
    end

    test "#{name}: read again with its blocks open", %{conn: conn, member: member} do
      [few, many] =
        for count <- [1, 4] do
          {project, links} = page!(member, count, unquote(opts))
          {:ok, lv, _} = live(conn, "/en/admin/projects/#{project.uuid}")
          for link <- links, do: render_click(lv, "toggle_subproject", %{"uuid" => link.uuid})

          role_reads(fn ->
            send(lv.pid, {:projects, :project_updated, %{uuid: project.uuid}})
            assert render(lv) =~ "Step"
          end)
        end

      assert few == many
    end
  end
end
