defmodule PhoenixKitProjects.MySteps do
  @moduledoc """
  What a person has to do now: their open steps in a set of projects and the
  blocks inside them, for "My Projects".

  The caller says which projects (`Members.listed_projects/1`), so a step is
  never listed from a project that page would not open. A step is the
  person's as `AssigneeAccess.tasks_among/3` counts it. Only work that is
  under way gives steps: not a project that has not started, is archived or
  completed, nor a block of one, nor a template.

  The status is the shown one: a step the strict order holds waits, whatever
  is stored. The reads grow with the depth of the trees, never with the
  number of steps or projects.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{AssigneeAccess, Features, Order, Projects}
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
          waiting_count: non_neg_integer()
        }

  @empty %{steps: [], more: 0, waiting: [], waiting_count: 0}

  @doc "No steps."
  @spec empty() :: t()
  def empty, do: @empty

  @doc """
  The steps of `user_uuid` in `projects` and the blocks inside them: those in
  progress, then those that can be started, each by deadline and then the
  oldest first; `waiting` apart, in the same order. At most #{@limit} of each,
  with how many there are. A failed read is an empty list.
  """
  @spec list(binary(), [Project.t()]) :: t()
  def list(user_uuid, projects) when is_binary(user_uuid) and is_list(projects) do
    seen = projects |> Enum.map(& &1.uuid) |> Projects.viewable_subtrees_uuids()
    place = place(seen)

    tasks =
      user_uuid
      |> AssigneeAccess.tasks_in(under_way(seen, place))
      |> Enum.reject(&(&1.status == "done"))
      |> shown_status()
      |> Enum.sort_by(&order/1)

    {waiting, open} = Enum.split_with(tasks, &(&1.status == "waiting"))
    [steps, folded] = [open, waiting] |> Enum.map(&Enum.take(&1, @limit)) |> load(seen, place)

    %{
      steps: steps,
      more: length(open) - length(steps),
      waiting: folded,
      waiting_count: length(waiting)
    }
  rescue
    e ->
      Logger.warning("[Projects.MySteps] failed: #{Exception.message(e)}")
      @empty
  catch
    :exit, _ -> @empty
  end

  # The projects and all those above them, and who is whose parent.
  defp place([]), do: %{parents: %{}, projects: %{}}

  defp place(uuids) do
    parents = Projects.parent_map(uuids)

    projects =
      from(p in Project, where: p.uuid in ^Map.keys(parents))
      |> RepoHelper.repo().all()
      |> Map.new(&{&1.uuid, &1})

    %{parents: parents, projects: projects}
  end

  # Nearest first. `parent_map/1` is bounded, so a stored loop is too.
  defp line(uuid, place, seen \\ []) do
    case place.projects[uuid] do
      %Project{} = project ->
        if uuid in seen,
          do: [],
          else: [project | line(place.parents[uuid], place, [uuid | seen])]

      nil ->
        []
    end
  end

  # A block is never started itself: the start is the top project's.
  defp under_way(uuids, place) do
    lines = Enum.map(uuids, &{&1, line(&1, place)})
    tops = for({_, [_ | _] = line} <- lines, do: List.last(line)) |> Enum.uniq_by(& &1.uuid)
    lifecycle = Features.on_many(tops, "lifecycle")

    for {uuid, [_ | _] = line} <- lines,
        Enum.all?(line, &(is_nil(&1.archived_at) and is_nil(&1.completed_at))),
        not Enum.any?(line, & &1.is_template),
        top = List.last(line),
        not lifecycle[top.uuid] or
          Project.derived_status(top) not in [:setup, :scheduled, :overdue],
        do: uuid
  end

  defp shown_status(tasks) do
    ready = tasks |> Enum.filter(&(&1.status == "todo")) |> Enum.group_by(& &1.project_uuid)
    strict = for {uuid, true} <- Order.enabled_map(Map.keys(ready)), do: uuid
    order = Order.load_many(strict)

    held =
      for uuid <- strict,
          {task, _} <- Order.blockers(ready[uuid], %{project_uuid: uuid, order: order}),
          into: MapSet.new(),
          do: task

    Enum.map(tasks, &if(MapSet.member?(held, &1.uuid), do: %{&1 | status: "waiting"}, else: &1))
  end

  # A number sorts before an atom: a step with no deadline comes last.
  defp order(task) do
    {task.status != "in_progress", task.deadline && DateTime.to_unix(task.deadline),
     DateTime.to_unix(task.inserted_at, :microsecond), task.uuid}
  end

  defp load(lists, seen, place) do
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
        [project | above] = line(task.project_uuid, place)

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
