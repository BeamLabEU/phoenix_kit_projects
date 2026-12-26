defmodule PhoenixKitProjects.OpenSteps do
  @moduledoc """
  What can be worked now in many projects at once: the steps in progress and
  those that can be started, as the project page draws them.

  The status is the shown one. A step the strict order holds reads as waiting
  whatever is stored (after a predecessor is reopened its followers may still
  be stored as `todo`), judged by `Order.blockers/2` as the page and the write
  judge it. Without the strict order a dependency holds nothing, on the page
  either, and the stored status is the answer. A condition still to tick does
  not change the status: such a step is in the answer, its Start is refused.

  Nothing here asks who is looking: rights are the caller's business.

  The reads grow with how deep the blocks and subtasks lie, never with the
  number of projects or steps.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.{Extensions, Handoffs, Order, Outline, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  require Logger

  # Blocks inside blocks; a stored loop ends here.
  @max_depth 20

  @doc """
  The steps that can be worked now in each of `project_uuids` and the blocks
  inside it, at any depth: `%{project_uuid => [{shown_status, step}]}`, in the
  order of the plan, a block's steps where the block stands.

  `shown_status` is `"in_progress"` or `"todo"` ("can be started"); the step is
  an `Assignment` with its `:task` loaded (`Assignment.label/2` works) and its
  stored status as it is. Block rows are not steps, nor is a task that has
  open subtasks: they are.

  A project with nothing to show is absent: one that has not started, is
  completed or archived, a template (`running/1`), one not found. A failed
  read is logged and gives `%{}`.
  """
  @spec by_root([binary()]) :: %{binary() => [{String.t(), Assignment.t()}]}
  def by_root(project_uuids) when is_list(project_uuids) do
    roots = Enum.uniq(project_uuids)

    plan =
      roots
      |> Projects.viewable_subtrees_uuids()
      |> Projects.lines()
      |> running()
      |> plan()

    steps =
      for root <- roots,
          into: %{},
          do: {root, plan |> steps(root, 0) |> Enum.filter(&workable?/1)}

    rows = load(steps)

    for {root, list} <- steps,
        found = for(%{uuid: uuid, status: status} <- list, a = rows[uuid], do: {status, a}),
        found != [],
        into: %{},
        do: {root, found}
  rescue
    e ->
      Logger.warning("[Projects.OpenSteps] failed: #{Exception.message(e)}")
      %{}
  catch
    :exit, _ -> %{}
  end

  @doc """
  The projects of `lines` (`Projects.lines/1`) whose work is under way:
  neither they nor a project above them is archived, completed, a template or
  held out of its parent's list, and the top one has started
  (`Handoffs.under_way/1`). Nor one whose tasks are switched off: its page
  draws none and refuses their moves.
  """
  @spec running(%{binary() => [Project.t()]}) :: [binary()]
  def running(lines) when map_size(lines) == 0, do: []

  def running(lines) do
    under_way = Handoffs.under_way(lines)
    out = held_out(lines)
    enabled = Extensions.enabled_maps(Map.keys(lines))

    for {uuid, line} <- lines,
        MapSet.member?(under_way, uuid),
        get_in(enabled, [uuid, "tasks"]) == true,
        not Enum.any?(line, &(&1.is_template or &1.completed_at != nil or &1.uuid in out)),
        do: uuid
  end

  defp held_out(lines) do
    uuids = lines |> Map.values() |> Enum.concat() |> Enum.map(& &1.uuid) |> Enum.uniq()

    from(a in Assignment,
      where: a.child_project_uuid in ^uuids and a.review_status != "accepted",
      select: a.child_project_uuid
    )
    |> RepoHelper.repo().all()
  end

  @doc """
  `rows` (maps with `uuid`, `project_uuid` and `status`) with the status each
  one reads as.
  """
  @spec shown([row]) :: [row] when row: map()
  def shown(rows) do
    ready = rows |> Enum.filter(&(&1.status == "todo")) |> Enum.group_by(& &1.project_uuid)
    strict = for {uuid, true} <- Order.enabled_map(Map.keys(ready)), do: uuid
    order = Order.load_many(strict)

    held =
      for uuid <- strict,
          {row, _} <- Order.blockers(ready[uuid], %{project_uuid: uuid, order: order}),
          into: MapSet.new(),
          do: row

    Enum.map(rows, &if(MapSet.member?(held, &1.uuid), do: %{&1 | status: "waiting"}, else: &1))
  end

  # The rows of each project, depth first, with the shown status; done ones
  # too, for the place of what is under them.
  defp plan(project_uuids) do
    from(a in Assignment,
      where: a.project_uuid in ^project_uuids and a.review_status == "accepted",
      order_by: [asc: a.position, asc: a.inserted_at],
      select: map(a, [:uuid, :project_uuid, :parent_uuid, :child_project_uuid, :status])
    )
    |> RepoHelper.repo().all()
    |> shown()
    |> Enum.group_by(& &1.project_uuid)
    |> Map.new(fn {uuid, rows} ->
      split = rows |> Enum.reject(&(&1.status == "done")) |> Outline.parents()

      {uuid,
       for({row, _depth} <- Outline.walk(rows), do: Map.put(row, :split?, row.uuid in split))}
    end)
  end

  defp steps(_plan, _uuid, depth) when depth > @max_depth, do: []

  defp steps(plan, uuid, depth) do
    plan
    |> Map.get(uuid, [])
    |> Enum.flat_map(fn
      %{child_project_uuid: child} when is_binary(child) -> steps(plan, child, depth + 1)
      row -> [row]
    end)
  end

  defp workable?(row), do: row.status in ["in_progress", "todo"] and not row.split?

  defp load(steps) do
    uuids = steps |> Map.values() |> Enum.concat() |> Enum.map(& &1.uuid) |> Enum.uniq()

    from(a in Assignment, where: a.uuid in ^uuids, preload: [:task])
    |> RepoHelper.repo().all()
    |> Map.new(&{&1.uuid, &1})
  end
end
