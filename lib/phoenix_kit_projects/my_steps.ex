defmodule PhoenixKitProjects.MySteps do
  @moduledoc """
  What a person has to do now: their open steps in a set of projects and the
  blocks inside them, for "My Projects".

  The caller says which projects (`Members.listed_projects/1`), so a step is
  never listed from a project that page would not open. A step is the
  person's as `AssigneeAccess.tasks_among/3` counts it. Only work that is
  under way gives steps: not a project that has not started, is archived or
  completed, nor a block of one, nor a template.

  Which projects are under way and what status a step reads as is
  `OpenSteps`' answer, the one the project page draws. The reads grow with the depth of the trees, never with the
  number of steps or projects.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{AssigneeAccess, OpenSteps, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  require Logger

  @limit 50

  @typedoc """
  One step: its row, the status it reads as, its project, and the topmost
  project above that one the person may open (nil when there is none).
  """
  @type step :: %{
          assignment: Assignment.t(),
          status: String.t(),
          project: Project.t(),
          top: Project.t() | nil
        }

  @type t :: %{
          steps: [step()],
          more: non_neg_integer(),
          waiting: [step()],
          waiting_count: non_neg_integer(),
          around: MapSet.t(binary()) | nil
        }

  @empty %{steps: [], more: 0, waiting: [], waiting_count: 0, around: nil}

  @doc "No steps, and nothing known of what they hang on."
  @spec empty() :: t()
  def empty, do: @empty

  @doc """
  The steps of `user_uuid` in `projects` and the blocks inside them: those in
  progress, then those that can be started, each by deadline and then the
  oldest first; `waiting` apart, in the same order. At most #{@limit} of each,
  with how many there are. `around` is `around/1`'s answer, read anyway. A
  failed read is `empty/0`.
  """
  @spec list(binary(), [Project.t()]) :: t()
  def list(user_uuid, projects) when is_binary(user_uuid) and is_list(projects) do
    {seen, lines} = trees(projects)

    tasks =
      user_uuid
      |> AssigneeAccess.tasks_in(OpenSteps.running(lines))
      |> Enum.reject(&(&1.status == "done"))
      |> OpenSteps.shown()
      |> Enum.sort_by(&order/1)

    {waiting, open} = Enum.split_with(tasks, &(&1.status == "waiting"))
    [steps, folded] = [open, waiting] |> Enum.map(&Enum.take(&1, @limit)) |> load(seen, lines)

    %{
      steps: steps,
      more: length(open) - length(steps),
      waiting: folded,
      waiting_count: length(waiting),
      around: projects_in(lines)
    }
  rescue
    e ->
      Logger.warning("[Projects.MySteps] failed: #{Exception.message(e)}")
      @empty
  catch
    :exit, _ -> @empty
  end

  @doc """
  The projects a change in which can change what is said of `projects`: they
  themselves, the blocks inside them, and the projects above, whose order can
  hold a step back. Nil when that cannot be read: any project may be one.
  """
  @spec around([Project.t()]) :: MapSet.t(binary()) | nil
  def around(projects) when is_list(projects) do
    {_seen, lines} = trees(projects)
    projects_in(lines)
  rescue
    e ->
      Logger.warning("[Projects.MySteps] failed: #{Exception.message(e)}")
      nil
  catch
    :exit, _ -> nil
  end

  defp trees(projects) do
    seen = projects |> Enum.map(& &1.uuid) |> Projects.viewable_subtrees_uuids()
    {seen, Projects.lines(seen)}
  end

  defp projects_in(lines),
    do: for({_uuid, line} <- lines, project <- line, into: MapSet.new(), do: project.uuid)

  # A number sorts before an atom: a step with no deadline comes last.
  defp order(task) do
    {task.status != "in_progress", task.deadline && DateTime.to_unix(task.deadline),
     DateTime.to_unix(task.inserted_at, :microsecond), task.uuid}
  end

  defp load(lists, seen, lines) do
    seen = MapSet.new(seen)

    rows =
      from(a in Assignment,
        where: a.uuid in ^(lists |> Enum.concat() |> Enum.map(& &1.uuid)),
        preload: [:task, parent: :task]
      )
      |> RepoHelper.repo().all()
      |> Map.new(&{&1.uuid, &1})

    for tasks <- lists do
      for %{uuid: uuid} = task <- tasks, a = rows[uuid] do
        [project | above] = lines[task.project_uuid]

        %{
          assignment: a,
          status: task.status,
          project: project,
          top: above |> Enum.filter(&MapSet.member?(seen, &1.uuid)) |> List.last()
        }
      end
    end
  end
end
