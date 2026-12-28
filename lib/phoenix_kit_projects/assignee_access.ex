defmodule PhoenixKitProjects.AssigneeAccess do
  @moduledoc """
  What being on a task gives, where a project opts in (the
  `assignee_access` flag, off by default).

  The flag acts on a project when it is on there **or on a project above
  it** (`anchor/1` — the topmost one that has it; never past a template).
  Someone who is an assignee of any accepted task in that project's tree —
  themselves, or through a team or department named on the task — then
  gets:

    * `:view` on every project of the tree;
    * `:update_status`, `:log_time` and `:comment` on their own tasks. A
      subtask with nobody on it is theirs when the task above it is.

  Nothing else, and it is **not a role**: `Authz.effective_role/2`, member
  lists and every other action are as without it. A right is asked only by
  `PhoenixKitProjects.Authz` (and never for the `:public` context);
  `ResourceLinks` reads `projects_for/2` for what a mention may show.

  `:view` is a viewer's: somebody with one task in the tree reads all its
  tasks, comments, files, history, and the hours with their report and AI cost.

  The access does not end with the work: somebody whose task is done keeps
  it, to reopen the task or to hear that it is on hold again. It ends when
  they are taken off the task, when their account or staff record is no
  longer active, and when the flag is switched off. Every answer is read
  from the database as stored now; any failed read answers no.

  The API does not read this flag, on purpose: a personal key reaches what
  its owner's **role** reaches, and this is not a role. Such a key is refused
  until the API is designed for it.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{Features, People, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentAssignee, Project}

  require Logger

  @flag "assignee_access"
  @task_actions [:update_status, :log_time, :comment]
  # Tasks above a task.
  @max_hops 100

  @doc "The actions a task's assignee gets on it."
  @spec task_actions() :: [atom()]
  def task_actions, do: @task_actions

  @doc """
  The topmost project that turns the flag on over `project` (itself
  included), or nil: the root of the tree its assignees may see. A template,
  and anything above one, is never an anchor.
  """
  @spec anchor(map() | binary() | nil) :: Project.t() | nil
  def anchor(project) do
    case uuid_of(project) do
      nil -> nil
      uuid -> uuid |> line() |> anchor_in()
    end
  rescue
    e -> failed(e, nil)
  catch
    :exit, _ -> nil
  end

  @doc "Whether the flag acts on `project`; a failed read answers no."
  @spec flagged?(map() | binary() | nil) :: boolean()
  def flagged?(project), do: state(project) == :on

  @doc """
  `flagged?/1` for a caller that holds something back where the flag is on,
  and must go on holding it when the flag cannot be read.
  """
  @spec state(map() | binary() | nil) :: :on | :off | :unknown
  def state(project), do: acting(project, @flag)

  @doc """
  Whether `flag` acts on `project` the way these flags do: on there or on a
  project above it, never past a template. `state/1` for any such flag.
  """
  @spec acting(map() | binary() | nil, String.t()) :: :on | :off | :unknown
  def acting(project, flag) do
    case uuid_of(project) do
      nil ->
        :off

      uuid ->
        line = line(uuid)
        if topmost(line, Features.on_many(line, flag)), do: :on, else: :off
    end
  rescue
    e -> failed(e, :unknown)
  catch
    :exit, _ -> :unknown
  end

  @doc """
  The projects the user reaches for being on a task: the top project of each
  flagged tree with one of their tasks, newest first; never a template or an
  archived one. The same rows `view?/2` asks about, read together: the reads
  grow with the trees' depth, not with the number of projects.

  `archived: true` brings the archived ones too: their pages open as well
  (`view?/2`), only the lists leave them out.
  """
  @spec projects_for(binary(), keyword()) :: [Project.t()]
  def projects_for(user_uuid, opts \\ []) do
    with [_ | _] = keys <- People.keys_of_user(user_uuid),
         [_ | _] = worked <- worked_project_uuids(keys) do
      worked |> tops_of() |> Enum.filter(&(opts[:archived] == true or is_nil(&1.archived_at)))
    else
      _ -> []
    end
  rescue
    e -> failed(e, [])
  catch
    :exit, _ -> []
  end

  @doc """
  Whether being on the task `assignment_uuid` may be new to `projects_for/1`:
  the user is on it, themselves or through a team or department.
  """
  @spec on_task?(binary(), binary()) :: boolean()
  def on_task?(user_uuid, assignment_uuid) do
    case People.keys_of_user(user_uuid) do
      [] ->
        false

      keys ->
        keys
        |> assigned()
        |> where([a], a.uuid == ^assignment_uuid)
        |> RepoHelper.repo().exists?()
    end
  rescue
    e -> failed(e, false)
  catch
    :exit, _ -> false
  end

  defp tops_of(worked) do
    parents = Projects.parent_map(worked)

    by_uuid =
      from(p in Project, where: p.uuid in ^Map.keys(parents))
      |> RepoHelper.repo().all()
      |> Map.new(&{&1.uuid, &1})

    lines = Enum.map(worked, &line_in(&1, parents, by_uuid, 0))
    on = lines |> Enum.concat() |> Enum.uniq_by(& &1.uuid) |> Features.on_many(@flag)

    lines
    |> Enum.map(&topmost(&1, on))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.uuid)
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
  end

  # `line/1` out of rows already read.
  defp line_in(_uuid, _parents, _by_uuid, hops) when hops > @max_hops, do: []

  defp line_in(uuid, parents, by_uuid, hops) do
    case by_uuid[uuid] do
      %Project{is_template: false} = project ->
        [project | line_in(parents[uuid], parents, by_uuid, hops + 1)]

      _ ->
        []
    end
  end

  @doc "May the user see `project` for being on a task of its flagged tree?"
  @spec view?(binary(), map() | binary() | nil) :: boolean()
  def view?(user_uuid, project) do
    with %Project{uuid: root} <- anchor(project),
         [_ | _] = keys <- People.keys_of_user(user_uuid) do
      [root] |> Projects.viewable_subtrees_uuids() |> on_a_task?(keys)
    else
      _ -> false
    end
  rescue
    e -> failed(e, false)
  catch
    :exit, _ -> false
  end

  @doc """
  The rows of `project` among `rows` that are the user's to work, as a set of
  uuids — read together, however many rows there are.
  """
  @spec tasks_among(binary(), map() | binary() | nil, [map()]) :: MapSet.t(binary())
  def tasks_among(user_uuid, project, rows) do
    with [_ | _] = uuids <- row_uuids(rows),
         %Project{} <- anchor(project),
         [_ | _] = keys <- People.keys_of_user(user_uuid) do
      stored = stored_rows(uuids, uuid_of(project))
      assigned = effective_keys(stored)
      mine = MapSet.new(keys)

      for row <- stored,
          row.review_status == "accepted" and is_nil(row.child_project_uuid),
          Enum.any?(Map.get(assigned, row.uuid, []), &MapSet.member?(mine, &1)),
          into: MapSet.new(),
          do: row.uuid
    else
      _ -> MapSet.new()
    end
  rescue
    e -> failed(e, MapSet.new())
  catch
    :exit, _ -> MapSet.new()
  end

  @doc """
  The user's tasks in `project_uuids`, done ones too, by the rule of
  `tasks_among/3` — on the task themselves or through a team or department,
  or on the nearest task above it that has anybody. Whether the flag acts
  there is not asked: the caller says which projects. The reads grow with how
  deep the subtasks go, not with their number or the projects'.
  """
  @spec tasks_in(binary(), [binary()]) :: [map()]
  def tasks_in(_user_uuid, []), do: []

  def tasks_in(user_uuid, project_uuids) do
    case People.keys_of_user(user_uuid) do
      [] ->
        []

      keys ->
        keys
        |> assigned()
        |> where([a], a.project_uuid in ^project_uuids)
        |> distinct(true)
        |> select_task()
        |> RepoHelper.repo().all()
        |> with_inheriting([], @max_hops)
    end
  end

  # The subtasks nobody is on, one level at a time.
  defp with_inheriting([], found, _hops), do: found
  defp with_inheriting(level, found, 0), do: level ++ found

  defp with_inheriting(level, found, hops) do
    from(a in Assignment,
      left_join: r in AssignmentAssignee,
      on: r.assignment_uuid == a.uuid,
      where: a.parent_uuid in ^Enum.map(level, & &1.uuid),
      where: a.review_status == "accepted" and is_nil(a.child_project_uuid),
      where: is_nil(r.assignment_uuid)
    )
    |> select_task()
    |> RepoHelper.repo().all()
    |> with_inheriting(level ++ found, hops - 1)
  end

  defp select_task(query),
    do: select(query, [a], map(a, [:uuid, :project_uuid, :status, :deadline, :inserted_at]))

  # The project and what is above it, nearest first, up to the first
  # template (what sits above a template is not this project's line).
  defp line(uuid) do
    case Projects.get_project(uuid) do
      %Project{} = own ->
        [own | uuid |> Projects.parent_chain() |> Enum.reverse()]
        |> Enum.take_while(&(&1.is_template != true))

      nil ->
        []
    end
  end

  defp anchor_in(line), do: topmost(line, Features.on_many(line, @flag))

  defp topmost(line, on), do: line |> Enum.filter(&on[&1.uuid]) |> List.last()

  defp row_uuids(rows), do: for(%{uuid: uuid} <- rows, is_binary(uuid), do: uuid)

  defp stored_rows(uuids, project_uuid) do
    from(a in Assignment,
      where: a.uuid in ^uuids and a.project_uuid == ^project_uuid,
      select: %{
        uuid: a.uuid,
        parent_uuid: a.parent_uuid,
        review_status: a.review_status,
        child_project_uuid: a.child_project_uuid
      }
    )
    |> RepoHelper.repo().all()
  end

  defp on_a_task?([], _keys), do: false

  defp on_a_task?(project_uuids, keys) do
    keys
    |> assigned()
    |> where([a], a.project_uuid in ^project_uuids)
    |> RepoHelper.repo().exists?()
  end

  defp worked_project_uuids(keys) do
    keys
    |> assigned()
    |> select([a], a.project_uuid)
    |> distinct(true)
    |> RepoHelper.repo().all()
  end

  # The tasks that give their assignee the tree: accepted, not a block row,
  # one of `keys` named on them. `view?/2` and `projects_for/1` both ask
  # this.
  defp assigned(keys) do
    persons = for {"person", uuid} <- keys, do: uuid
    teams = for {"team", uuid} <- keys, do: uuid
    departments = for {"department", uuid} <- keys, do: uuid

    from(a in Assignment,
      join: r in AssignmentAssignee,
      on: r.assignment_uuid == a.uuid,
      where: a.review_status == "accepted" and is_nil(a.child_project_uuid),
      where:
        r.person_uuid in ^persons or r.team_uuid in ^teams or
          r.department_uuid in ^departments
    )
  end

  # `%{row_uuid => keys}`: a row's own assignees, else those of the nearest
  # task above it that has any. One level of rows at a time, two reads each.
  defp effective_keys(rows), do: climb(Map.new(rows, &{&1.uuid, &1}), %{}, 0)

  # `waiting` is `%{row_uuid => the row now being asked for it}`.
  defp climb(waiting, found, _hops) when map_size(waiting) == 0, do: found
  defp climb(_waiting, found, hops) when hops > @max_hops, do: found

  defp climb(waiting, found, hops) do
    own = keys_on(waiting |> Map.values() |> Enum.map(& &1.uuid))

    {done, open} =
      Enum.split_with(waiting, fn {_row, at} -> Map.has_key?(own, at.uuid) end)

    found = Enum.reduce(done, found, fn {row, at}, acc -> Map.put(acc, row, own[at.uuid]) end)

    parents =
      open
      |> Enum.map(fn {_row, at} -> at.parent_uuid end)
      |> Enum.reject(&is_nil/1)
      |> parent_rows()

    next =
      for {row, %{parent_uuid: parent}} <- open, at = parents[parent], into: %{}, do: {row, at}

    climb(next, found, hops + 1)
  end

  defp parent_rows([]), do: %{}

  defp parent_rows(uuids) do
    from(a in Assignment,
      where: a.uuid in ^uuids and a.review_status == "accepted",
      select: {a.uuid, %{uuid: a.uuid, parent_uuid: a.parent_uuid}}
    )
    |> RepoHelper.repo().all()
    |> Map.new()
  end

  defp keys_on(uuids) do
    from(r in AssignmentAssignee,
      where: r.assignment_uuid in ^uuids,
      select: {r.assignment_uuid, r.person_uuid, r.team_uuid, r.department_uuid}
    )
    |> RepoHelper.repo().all()
    |> Enum.group_by(&elem(&1, 0), fn
      {_, person, nil, nil} -> {"person", person}
      {_, nil, team, nil} -> {"team", team}
      {_, _, _, department} -> {"department", department}
    end)
  end

  defp uuid_of(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp uuid_of(uuid) when is_binary(uuid), do: uuid
  defp uuid_of(_), do: nil

  defp failed(error, answer) do
    Logger.warning("[Projects.AssigneeAccess] failed: #{Exception.message(error)}")
    answer
  end
end
