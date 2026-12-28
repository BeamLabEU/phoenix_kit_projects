defmodule PhoenixKitProjects.Integration.AuthzCanWithRoleTest do
  @moduledoc """
  `Authz.can_with_role?/4`, with the role `Authz.effective_roles/2` read for
  all projects together, answers what `Authz.can?/3` answers: for every way to
  a project and every action, archived or not, whatever the project's floors.
  """

  use PhoenixKitProjects.DataCase, async: false

  import PhoenixKitProjects.AssigneeFixtures
  import PhoenixKitProjects.LiveCase, only: [fake_scope: 1]

  alias PhoenixKit.Users.Roles
  alias PhoenixKitProjects.{Authz, Grants, Members, Projects, QueryCounter}

  @tight Map.new(
           ~w(create_tasks edit_tasks delete_tasks assign_tasks update_status log_time
              log_time_for_others comment upload_files set_health),
           &{&1, "managers"}
         )
  @mixed %{"edit_tasks" => "members", "update_status" => "managers", "comment" => "anyone"}

  setup do
    ctx = tree!(:person)
    n = uniq()
    {:ok, site_role} = Roles.create_role(%{"name" => "Fitters-#{n}"})
    grouped = user!("grouped")
    {:ok, _} = Roles.assign_role(grouped, site_role.name)

    seats = for role <- ~w(owner manager member viewer), do: {role, user!(role)}
    above = user!("above")
    {:ok, _} = Members.add_member(ctx.top, above.uuid, role: "manager")

    projects =
      for visibility <- ["private", "everyone"],
          floors <- [%{}, @tight, @mixed],
          archived? <- [false, true] do
        {p, _link} = subproject!(ctx.top, "Case")
        for {role, user} <- seats, do: {:ok, _} = Members.add_member(p, user.uuid, role: role)
        {:ok, _} = Grants.grant(p, "role", site_role.uuid, "manager")
        {:ok, p} = Projects.set_visibility(p, visibility)
        {:ok, p} = Authz.set_overrides(p, floors)
        if archived?, do: elem(Projects.archive_project(p), 1), else: p
      end

    # The flagged tree (`assignee_access`), with a task of the worker's.
    {:ok, archived_route} = Projects.archive_project(ctx.route)
    flagged = [ctx.block, archived_route]

    subjects =
      [
        admin: fake_scope(user_uuid: user!("admin").uuid),
        nobody: nil,
        no_user: fake_scope(user_uuid: nil, permissions: ["projects"]),
        worker: worker_scope(ctx.user),
        grouped: worker_scope(grouped),
        above: worker_scope(above),
        stranger: worker_scope(user!("stranger")),
        no_module: fake_scope(user_uuid: user!("shopper").uuid, permissions: [], roles: [])
      ] ++ for({role, user} <- seats, do: {String.to_atom(role), worker_scope(user)})

    %{projects: projects ++ flagged, subjects: subjects}
  end

  test "is can?/3, for every way in, action, floor and archive mark", ctx do
    # An action nobody declared is refused by both.
    actions = [:never_declared | Authz.actions()]

    answers =
      for {who, scope} <- ctx.subjects,
          roles = Authz.effective_roles(ctx.projects, scope),
          project <- ctx.projects,
          action <- actions do
        answer = Authz.can_with_role?(scope, project, roles[project.uuid], action)

        assert answer == Authz.can?(scope, project, action),
               "#{who} / #{action} / archived #{project.archived_at != nil} / #{inspect(project.settings)}"

        {who, answer}
      end

    # The table is not all one answer.
    for {who, _} <- ctx.subjects, who not in [:nobody, :no_user] do
      assert {who, false} in answers, "#{who}"
    end

    for who <- ~w(admin owner manager member viewer grouped above worker stranger)a,
        do: assert({who, true} in answers, "#{who}")
  end

  test "reads nothing", ctx do
    actions = Authz.actions() -- [:view]

    for {_who, scope} <- ctx.subjects do
      roles = Authz.effective_roles(ctx.projects, scope)

      {_, reads} =
        QueryCounter.count(fn ->
          for p <- ctx.projects,
              a <- actions,
              do: Authz.can_with_role?(scope, p, roles[p.uuid], a)
        end)

      assert reads == 0
    end
  end
end
