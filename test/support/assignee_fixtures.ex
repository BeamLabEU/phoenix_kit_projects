defmodule PhoenixKitProjects.AssigneeFixtures do
  @moduledoc """
  A small tree with one worker on it, for the `assignee_access` tests:

      top (no flag)
      ├── sibling
      └── route (flag)          root_task: nobody
          └── block             mine, sub_inherits, sub_other, others, nobody

  The worker is on `mine` as `kind` says: themselves, a team they are in,
  or a department that is their primary one.
  """

  import Ecto.Query, only: [from: 2]
  import PhoenixKitProjects.DataCase, only: [fixture_project: 1]

  alias PhoenixKit.Users.Auth
  alias PhoenixKitProjects.{Features, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}
  alias PhoenixKitProjects.Test.Repo
  alias PhoenixKitStaff.Schemas.{Department, Person, Team, TeamMembership}

  def uniq, do: System.unique_integer([:positive])

  def user!(label) do
    {:ok, user} =
      Auth.register_user(%{
        "email" => "#{label}-#{uniq()}@example.com",
        "password" => "ValidPassword123!"
      })

    user
  end

  def person!(user, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Person{user_uuid: user.uuid, status: "active", name: "Worker #{uniq()}"},
        attrs
      )
    )
  end

  @doc "The worker, their person, and the assignee key of `kind` that reaches them."
  def worker!(kind) do
    # The first account a site registers is its Owner, who may do anything;
    # the worker must not be that one.
    user!("first")
    user = user!("worker")
    dept = Repo.insert!(%Department{name: "Workshop #{uniq()}"})

    case kind do
      :person ->
        person = person!(user)
        %{user: user, person: person, key: {"person", person.uuid}}

      :team ->
        team = Repo.insert!(%Team{name: "Fitters #{uniq()}", department_uuid: dept.uuid})
        person = person!(user)
        Repo.insert!(%TeamMembership{team_uuid: team.uuid, staff_person_uuid: person.uuid})
        %{user: user, person: person, key: {"team", team.uuid}}

      :department ->
        person = person!(user, %{primary_department_uuid: dept.uuid})
        %{user: user, person: person, key: {"department", dept.uuid}}
    end
  end

  def task!(project, title, assignees \\ [], attrs \\ %{}, opts \\ []) do
    {:ok, %{assignment: a}} =
      Projects.create_task_with_assignment(
        project.uuid,
        %{"title" => title, "ad_hoc" => true},
        Map.merge(%{"status" => "todo", "assignees" => assignees}, attrs),
        opts
      )

    Projects.get_assignment(a.uuid)
  end

  # A subtask: the place is the outline's to write, never the form's.
  def subtask!(parent, title, assignees \\ []) do
    project = Projects.get_project(parent.project_uuid)
    row = task!(project, title, assignees)

    from(a in Assignment, where: a.uuid == ^row.uuid)
    |> Repo.update_all(set: [parent_uuid: parent.uuid])

    Projects.get_assignment(row.uuid)
  end

  def subproject!(parent, name) do
    {:ok, %{child_project: child, assignment: link}} =
      Projects.create_subproject(parent.uuid, %{"name" => "#{name} #{uniq()}"})

    {child, link}
  end

  def flag!(project, on? \\ true) do
    {:ok, project} = Features.set_flags(project, %{"assignee_access" => on?})
    project
  end

  @doc """
  Turns turn passing (`turn_passing`) on or off for `project`; on, its work is
  under way, since the turn passes in a started project only.
  """
  def passing!(project, on? \\ true) do
    project = passing_flag!(project, on?)
    if on?, do: under_way!(project), else: project
  end

  @doc "The switch alone: the project may still have to start."
  def passing_flag!(project, on? \\ true) do
    {:ok, project} = Features.set_flags(project, %{"turn_passing" => on?})
    project
  end

  @doc """
  The whole that `project` is a part of has started. Only the date is written:
  nothing is released or told, as `Projects.start_project/2` would.
  """
  def under_way!(project) do
    top = List.first(Projects.parent_chain(project.uuid)) || project

    from(p in Project, where: p.uuid == ^top.uuid and is_nil(p.started_at))
    |> Repo.update_all(set: [started_at: DateTime.utc_now()])

    Projects.get_project(project.uuid)
  end

  @doc "Turns Done without the dialog (`quick_done`) on or off for `project`."
  def quick!(project, on? \\ true) do
    {:ok, project} = Features.set_flags(project, %{"quick_done" => on?})
    project
  end

  @doc "The whole tree of the moduledoc."
  def tree!(kind, opts \\ []) do
    PhoenixKitProjects.Extensions.Registry.refresh()
    worker = worker!(kind)
    other = person!(user!("other"))

    top = fixture_project(%{"start_mode" => "immediate"})
    {sibling, _} = subproject!(top, "Sibling")
    {route, _} = subproject!(top, "Route")
    {block, block_link} = subproject!(route, "Block")
    # Flagged before the tasks are made: assigning inside a flagged tree
    # adds nobody to it.
    case Keyword.get(opts, :flag, :route) do
      :route -> flag!(route)
      :top -> flag!(top)
      :none -> :ok
    end

    root_task = task!(route, "Root task")
    mine = task!(block, "Mine #{uniq()}", [worker.key])
    others = task!(block, "Others #{uniq()}", [{"person", other.uuid}])
    nobody = task!(block, "Nobody #{uniq()}")

    sub_inherits = subtask!(mine, "Sub inherits #{uniq()}")

    Map.merge(worker, %{
      other: other,
      top: Projects.get_project(top.uuid),
      sibling: Projects.get_project(sibling.uuid),
      route: Projects.get_project(route.uuid),
      block: Projects.get_project(block.uuid),
      block_link: block_link,
      root_task: root_task,
      mine: mine,
      others: others,
      nobody: nobody,
      sub_inherits: sub_inherits
    })
  end

  @doc "The page scope of `user`: the module's permission and no role."
  def worker_scope(user),
    do:
      PhoenixKitProjects.LiveCase.fake_scope(
        user_uuid: user.uuid,
        permissions: ["projects"],
        roles: []
      )
end
