defmodule PhoenixKitProjects.Order do
  @moduledoc """
  The strict order (the `strict_order` flag): a task cannot be started or
  closed while what it waits on is open.

  The flag acts on a task when it is on for the task's project **or for any
  project above it** (`enabled_map/1`): it is a choice made once, on the
  project that holds the blocks.

  A task is *free* — `blockers/2` is empty — when:

    1. every dependency of it is done, or is not among the accepted rows of
       the project (held out of the list, or waiting for review) — exactly
       what `Handoffs` calls clear. A row held out of the list before it was
       done is read through where the strict order acts: what it waits on is
       waited on (`waits/2`), so taking a step out does not break the chain;
    2. the same holds for every task above it (`parent_uuid`);
    3. when its project is a sub-project, the row that links it into its
       parent project is free by 1–3, and so on upwards (no deeper than the
       links `Projects.parent_chain/1` follows). Dependencies never cross
       projects, so "between blocks" is the dependencies of that row.

  Nothing here writes. The rules that stop a transition are `PhoenixKitProjects.Gate`'s.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitProjects.Features
  alias PhoenixKitProjects.Projects
  alias PhoenixKitProjects.Schemas.{Assignment, Dependency, Project}

  @flag "strict_order"
  # The links above a project that are followed (`Projects` bounds its own
  # walks at the same number).
  @max_levels 8
  # Tasks above a task.
  @max_hops 100

  @typedoc "What a task waits on: the open row, its title and the project it sits in."
  @type blocker :: %{uuid: binary(), label: String.t() | nil, project_uuid: binary()}

  defp repo, do: RepoHelper.repo()

  # ── The flag ────────────────────────────────────────────────────────

  @doc """
  Whether the strict order acts on each project: `%{project_uuid => boolean}`
  — on for the project itself or for one above it. A few reads however many
  projects are asked about.
  """
  @spec enabled_map([binary()]) :: %{binary() => boolean()}
  def enabled_map(project_uuids) when is_list(project_uuids) do
    case project_uuids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        %{}

      uuids ->
        parents = Projects.parent_map(uuids)

        on =
          from(p in Project,
            where: p.uuid in ^Map.keys(parents),
            select: %{uuid: p.uuid, settings: p.settings}
          )
          |> repo().all()
          |> Features.on_many(@flag)

        Map.new(uuids, &{&1, on_above?(&1, parents, on, @max_levels + 1)})
    end
  end

  @doc "`enabled_map/1` for one project."
  @spec enabled?(binary()) :: boolean()
  def enabled?(project_uuid) when is_binary(project_uuid),
    do: Map.get(enabled_map([project_uuid]), project_uuid, false)

  defp on_above?(_uuid, _parents, _on, 0), do: false
  defp on_above?(nil, _parents, _on, _hops), do: false

  defp on_above?(uuid, parents, on, hops),
    do: Map.get(on, uuid, false) or on_above?(Map.get(parents, uuid), parents, on, hops - 1)

  @doc """
  The projects of `project_uuids` whose steps go one after another now: the
  strict order acts on them (on there or above, never past a template) and the
  top project of the line has started. `%{project_uuid => line}`, the line
  nearest first (`Projects.lines/1`); the others are absent. The reads grow
  with the depth of the tree, not with the number of projects.
  """
  @spec routes([binary()]) :: %{binary() => [Project.t()]}
  def routes([]), do: %{}

  def routes(project_uuids) when is_list(project_uuids) do
    lines =
      for {uuid, line} <- Projects.lines(Enum.uniq(project_uuids)),
          line = Enum.take_while(line, &(not &1.is_template)),
          line != [] and List.last(line).started_at != nil,
          into: %{},
          do: {uuid, line}

    on =
      lines |> Map.values() |> Enum.concat() |> Enum.uniq_by(& &1.uuid) |> Features.on_many(@flag)

    Map.filter(lines, fn {_uuid, line} -> Enum.any?(line, &on[&1.uuid]) end)
  end

  # ── What is read ────────────────────────────────────────────────────

  @doc """
  What `blockers/2` reads for a project: its accepted rows and dependencies,
  and the same for every project above it, with the row each is linked by.
  `%{projects: %{project_uuid => %{rows, deps}}, links: %{child_project_uuid => row}}`.
  """
  @spec load(binary()) :: map()
  def load(project_uuid) when is_binary(project_uuid), do: load_many([project_uuid])

  @doc """
  `load/1` for several projects in one: what it returns serves the context
  of each. The reads grow with how deep the projects lie, not with their
  number.
  """
  @spec load_many([binary()]) :: map()
  def load_many(project_uuids) when is_list(project_uuids),
    do: load_level(Enum.uniq(project_uuids), %{projects: %{}, links: %{}}, @max_levels)

  defp load_level([], acc, _hops), do: acc

  defp load_level(uuids, acc, hops) do
    acc = %{acc | projects: Map.merge(acc.projects, read_projects(uuids))}
    links = if hops > 0, do: links_of(uuids), else: %{}
    acc = %{acc | links: Map.merge(acc.links, links)}

    links
    |> Enum.map(fn {_uuid, link} -> link.project_uuid end)
    |> Enum.uniq()
    |> Enum.reject(&Map.has_key?(acc.projects, &1))
    |> load_level(acc, hops - 1)
  end

  defp read_projects(uuids) do
    rows =
      from(a in Assignment,
        left_join: t in assoc(a, :task),
        left_join: cp in assoc(a, :child_project),
        where: a.project_uuid in ^uuids and a.review_status == "accepted",
        select: %{
          uuid: a.uuid,
          project_uuid: a.project_uuid,
          parent_uuid: a.parent_uuid,
          status: a.status,
          child_project_uuid: a.child_project_uuid,
          label: coalesce(t.title, cp.name)
        }
      )
      |> repo().all()
      |> Enum.group_by(& &1.project_uuid)

    pairs =
      from(d in Dependency,
        join: a in Assignment,
        on: a.uuid == d.assignment_uuid,
        where: a.project_uuid in ^uuids,
        select: {a.project_uuid, {d.assignment_uuid, d.depends_on_uuid}}
      )
      |> repo().all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    waits = waits_many(uuids, pairs)

    Map.new(uuids, fn uuid ->
      {uuid, %{rows: rows |> Map.get(uuid, []) |> Map.new(&{&1.uuid, &1}), deps: waits[uuid]}}
    end)
  end

  @doc false
  # What each row of the project waits on, from its dependency `pairs`. Where
  # the strict order acts, a row held out of the list before it was done also
  # passes on what it waits on. Nothing is rewritten: it can be restored.
  @spec waits(binary(), [{binary(), binary()}]) :: %{binary() => [binary()]}
  def waits(project_uuid, pairs),
    do: waits_many([project_uuid], %{project_uuid => pairs})[project_uuid]

  defp waits_many(project_uuids, pairs) do
    held =
      from(a in Assignment,
        where:
          a.project_uuid in ^project_uuids and a.review_status == "removed" and
            a.status != "done",
        select: {a.project_uuid, a.uuid}
      )
      |> repo().all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    strict = enabled_map(Map.keys(held))

    Map.new(project_uuids, fn uuid ->
      deps = pairs |> Map.get(uuid, []) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      if strict[uuid] do
        held = MapSet.new(held[uuid])
        {uuid, Map.new(deps, fn {row, on} -> {row, through(on, deps, held, @max_hops)} end)}
      else
        {uuid, deps}
      end
    end)
  end

  defp through(uuids, deps, held, hops) do
    uuids
    |> Enum.flat_map(fn uuid ->
      if hops > 0 and MapSet.member?(held, uuid),
        do: [uuid | through(Map.get(deps, uuid, []), deps, held, hops - 1)],
        else: [uuid]
    end)
    |> Enum.uniq()
  end

  # The row of the parent project that holds each of these (a project has at
  # most one).
  defp links_of(project_uuids) do
    from(a in Assignment,
      where: a.child_project_uuid in ^project_uuids,
      select: {a.child_project_uuid, %{uuid: a.uuid, project_uuid: a.project_uuid}}
    )
    |> repo().all()
    |> Map.new()
  end

  @doc """
  The rows of `order` (what `load/1` read) with `uuids` of `project_uuid`
  taken as `status`: the rows a write has just changed.
  """
  @spec put_status(map(), binary(), [binary()], String.t()) :: map()
  def put_status(%{projects: projects} = order, project_uuid, uuids, status) do
    case Map.fetch(projects, project_uuid) do
      {:ok, %{rows: rows} = level} ->
        rows =
          Enum.reduce(uuids, rows, fn uuid, acc ->
            case acc do
              %{^uuid => row} -> Map.put(acc, uuid, %{row | status: status})
              _ -> acc
            end
          end)

        %{order | projects: Map.put(projects, project_uuid, %{level | rows: rows})}

      :error ->
        order
    end
  end

  # ── Free or not ─────────────────────────────────────────────────────

  @doc """
  What each of `rows` (maps with a `uuid`, in the context's project) waits
  on: `%{uuid => [blocker]}`, only the rows that wait on something. `ctx` is
  a `PhoenixKitProjects.Gate` context — its `order` holds what `load/1`
  read, its `closing` the rows the same write closes (they count as done).
  A context with no order (the flag is off) leaves nothing blocked.
  """
  @spec blockers([map()], map()) :: %{binary() => [blocker()]}
  def blockers(rows, %{order: %{} = order, project_uuid: project_uuid} = ctx) do
    closing = Map.get(ctx, :closing, MapSet.new())

    for row <- rows,
        found = row_blockers(row.uuid, project_uuid, order, closing, 0),
        found != [],
        into: %{},
        do: {row.uuid, found}
  end

  def blockers(_rows, _ctx), do: %{}

  @doc "Whether the row waits on nothing (`blockers/2` is empty for it)."
  @spec clear?(map(), map()) :: boolean()
  def clear?(row, ctx), do: blockers([row], ctx) == %{}

  defp row_blockers(uuid, project_uuid, order, closing, depth) do
    own =
      case Map.fetch(order.projects, project_uuid) do
        {:ok, level} -> task_blockers(uuid, level, closing, @max_hops, [])
        :error -> []
      end

    above =
      case order.links do
        %{^project_uuid => %{uuid: link, project_uuid: parent}} when depth < @max_levels ->
          row_blockers(link, parent, order, closing, depth + 1)

        _ ->
          []
      end

    Enum.uniq_by(own ++ above, & &1.uuid)
  end

  # The task's own dependencies, then those of every task above it.
  defp task_blockers(nil, _level, _closing, _hops, acc), do: acc
  defp task_blockers(_uuid, _level, _closing, 0, acc), do: acc

  defp task_blockers(uuid, level, closing, hops, acc) do
    open =
      level.deps
      |> Map.get(uuid, [])
      |> Enum.flat_map(&open_dependency(&1, level, closing))

    parent = get_in(level.rows, [uuid, :parent_uuid])
    task_blockers(parent, level, closing, hops - 1, acc ++ open)
  end

  # Done, held out of the list (`removed`, `pending`) or closed by the same
  # write: not in the way.
  defp open_dependency(uuid, level, closing) do
    case Map.get(level.rows, uuid) do
      nil ->
        []

      %{status: "done"} ->
        []

      row ->
        if MapSet.member?(closing, uuid),
          do: [],
          else: [%{uuid: uuid, label: row.label, project_uuid: row.project_uuid}]
    end
  end
end
