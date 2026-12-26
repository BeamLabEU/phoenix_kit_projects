defmodule PhoenixKitProjects.Integration.AuthzCanEachTest do
  @moduledoc """
  `Authz.can_each/4` answers, for a list of rows, what `Authz.can?/4` answers
  for each of them — read once for the page instead of once per row.

  Every kind of holder is a row here (one person, a team, a department,
  several, none) and every kind of viewer asks (a site admin, a project's
  manager, its viewer under a closed floor, a stranger), for the action the
  assignee exception acts on (`:update_status`) and for one it does not.
  """

  use PhoenixKitProjects.DataCase, async: false

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Authz, Members, Projects, QueryCounter}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitStaff.Schemas.{Department, Person, Team, TeamMembership}

  import PhoenixKitProjects.LiveCase, only: [fake_scope: 1]

  defp uniq, do: System.unique_integer([:positive])

  defp user!(label) do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "#{label}-#{uniq()}@example.com",
        "password" => "ValidPassword123!"
      })

    user
  end

  defp person!(user, name),
    do: Repo.insert!(%Person{user_uuid: user.uuid, status: "active", name: name})

  setup do
    tag = uniq()
    dept = Repo.insert!(%Department{name: "Finance #{tag}"})
    team = Repo.insert!(%Team{name: "Fitters #{tag}", department_uuid: dept.uuid})

    manager = user!("manager")
    viewer = user!("viewer")
    stranger = user!("stranger")
    viewer_person = person!(viewer, "Vera")
    other_person = person!(user!("other"), "Otto")

    # The viewer belongs to the team a row is given to: a team's member is
    # not one of the row's persons, for `can?/4` and so for `can_each/4`.
    Repo.insert!(%TeamMembership{team_uuid: team.uuid, staff_person_uuid: viewer_person.uuid})

    project = fixture_project()
    {:ok, _} = Members.add_member(project, manager.uuid, role: "manager")
    {:ok, _} = Members.add_member(project, viewer.uuid, role: "viewer")
    {:ok, _} = Authz.set_overrides(project, %{"update_status" => "managers"})
    project = Projects.get_project(project.uuid)

    rows = %{
      person: row!(project, [{"person", viewer_person.uuid}]),
      other_person: row!(project, [{"person", other_person.uuid}]),
      team: row!(project, [{"team", team.uuid}]),
      department: row!(project, [{"department", dept.uuid}]),
      several: row!(project, [{"person", other_person.uuid}, {"person", viewer_person.uuid}]),
      mixed: row!(project, [{"team", team.uuid}, {"person", viewer_person.uuid}]),
      none: row!(project, [])
    }

    %{project: project, rows: rows, manager: manager, viewer: viewer, stranger: stranger}
  end

  defp row!(project, assignees) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => "Row #{uniq()}", "ad_hoc" => true},
        %{"status" => "todo", "assignees" => assignees}
      )

    Projects.get_assignment(a.uuid)
  end

  defp subjects(ctx) do
    [
      admin: fake_scope([]),
      manager: fake_scope(user_uuid: ctx.manager.uuid, permissions: ["projects"]),
      viewer: fake_scope(user_uuid: ctx.viewer.uuid, permissions: ["projects"]),
      stranger: fake_scope(user_uuid: ctx.stranger.uuid, permissions: ["projects"]),
      anonymous: nil
    ]
  end

  test "can_each is can? row by row, for every holder and every viewer", ctx do
    rows = Map.values(ctx.rows)

    for {who, scope} <- subjects(ctx), action <- [:update_status, :log_time, :edit_tasks] do
      expected =
        for row <- rows,
            Authz.can?(scope, ctx.project, action, row),
            into: MapSet.new(),
            do: row.uuid

      assert Authz.can_each(scope, ctx.project, action, rows) == expected,
             "#{who} / #{action}"
    end
  end

  test "under a closed floor the viewer may act on the rows that name them, only", ctx do
    scope = fake_scope(user_uuid: ctx.viewer.uuid, permissions: ["projects"])

    allowed = Authz.can_each(scope, ctx.project, :update_status, Map.values(ctx.rows))

    assert allowed ==
             MapSet.new([ctx.rows.person.uuid, ctx.rows.several.uuid, ctx.rows.mixed.uuid])
  end

  test "a site admin may act on all of them, a manager too", ctx do
    all = ctx.rows |> Map.values() |> MapSet.new(& &1.uuid)

    assert Authz.can_each(fake_scope([]), ctx.project, :update_status, Map.values(ctx.rows)) ==
             all

    manager = fake_scope(user_uuid: ctx.manager.uuid, permissions: ["projects"])
    assert Authz.can_each(manager, ctx.project, :update_status, Map.values(ctx.rows)) == all
  end

  test "no project is no rights, as for can?/4 — even for the person a row names", ctx do
    scope = fake_scope(user_uuid: ctx.viewer.uuid, permissions: ["projects"])
    rows = Map.values(ctx.rows)

    refute Authz.can?(scope, nil, :update_status, ctx.rows.person)
    assert Authz.can_each(scope, nil, :update_status, rows) == MapSet.new()
    assert Authz.can_each(fake_scope([]), nil, :update_status, rows) == MapSet.new()
  end

  test "no rows is an empty set without a read, for a real project and a plain member", ctx do
    scope = fake_scope(user_uuid: ctx.viewer.uuid, permissions: ["projects"])

    for subject <- [fake_scope([]), scope] do
      {answer, reads} =
        QueryCounter.count(fn ->
          Authz.can_each(subject, ctx.project, :update_status, [])
        end)

      assert answer == MapSet.new()
      assert reads == 0
    end
  end
end
