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
  @type blocker :: %{
          uuid: binary(),
          label: String.t() | nil,
          project_uuid: binary(),
          child_project_uuid: binary() | nil
        }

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
  # `strict?`: read so wherever the project's own switch stands, for a copy the
  # order acts on.
  @spec waits(binary(), [{binary(), binary()}], boolean()) :: %{binary() => [binary()]}
  def waits(project_uuid, pairs, strict? \\ false),
    do: waits_many([project_uuid], %{project_uuid => pairs}, strict?)[project_uuid]

  defp waits_many(project_uuids, pairs, strict? \\ false) do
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
    read_through = for {uuid, _} <- held, strict? or strict[uuid], do: uuid
    parents = parents_of(read_through)

    Map.new(project_uuids, fn uuid ->
      deps = pairs |> Map.get(uuid, []) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      if uuid in read_through do
        chain = chain(deps, Map.get(parents, uuid, %{}), held[uuid])
        {uuid, Map.new(deps, fn {row, on} -> {row, beyond(row, on, chain)} end)}
      else
        {uuid, deps}
      end
    end)
  end

  # `%{project_uuid => %{row_uuid => parent_uuid}}`, held rows too.
  defp parents_of([]), do: %{}

  defp parents_of(project_uuids) do
    from(a in Assignment,
      where: a.project_uuid in ^project_uuids,
      select: {a.project_uuid, {a.uuid, a.parent_uuid}}
    )
    |> repo().all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {uuid, pairs} -> {uuid, Map.new(pairs)} end)
  end

  @doc false
  # What `beyond/3` reads: the dependencies (`%{row => [on]}`), the places
  # (`%{row => parent}`) and the rows taken out of the plan before they were
  # done, which the chain goes on through.
  @spec chain(map(), map(), [binary()]) :: map()
  def chain(deps, parents, out) do
    %{
      deps: deps,
      parents: parents,
      children: with_children(%{parents: parents}).children,
      out: Map.new(out, &{&1, true})
    }
  end

  @doc false
  # What `row`, which waits on `on`, waits on with the rows of `chain.out`
  # read through: for each of those also what it waited on itself, what the
  # tasks above it wait on, and what is under it, closed before it. Never the
  # row itself or a task above it.
  @spec beyond(binary(), [binary()], map()) :: [binary()]
  def beyond(row, on, chain) do
    own = [row | above(row, chain.parents, @max_hops)]
    through(on, chain, %{}, []) |> Enum.reject(&(&1 in own and &1 not in on))
  end

  defp above(uuid, parents, hops) do
    case Map.get(parents, uuid) do
      parent when is_binary(parent) and hops > 0 -> [parent | above(parent, parents, hops - 1)]
      _ -> []
    end
  end

  # Each row is read once (`seen`): held rows that wait on several others each
  # would otherwise be walked by every path between them.
  defp through([], _chain, _seen, acc), do: Enum.reverse(acc)

  defp through([uuid | rest], chain, seen, acc) when is_map_key(seen, uuid),
    do: through(rest, chain, seen, acc)

  defp through([uuid | rest], chain, seen, acc) do
    next = if is_map_key(chain.out, uuid), do: passed_on(uuid, chain), else: []
    through(next ++ rest, chain, Map.put(seen, uuid, true), [uuid | acc])
  end

  defp passed_on(uuid, chain) do
    inherited(%{waits: chain.deps, parents: chain.parents}, uuid, @max_hops) ++
      Enum.filter(Map.get(chain.children, uuid, []), &is_map_key(chain.out, &1))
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

  # ── A circle through a parent ───────────────────────────────────────

  @doc """
  Whether the dependency of `uuid` on `on_uuid` would close a circle no written
  dependency shows. A task needs what it waits on, what the tasks above it
  wait on, and the tasks under it, which are closed with it; a task that needs
  itself this way can never be started. False where the strict order does not
  act: a circle stops nothing there. Ask under the project's lock.
  """
  @spec circle_by_wait?(binary(), binary(), binary()) :: boolean()
  def circle_by_wait?(project_uuid, uuid, on_uuid) do
    enabled?(project_uuid) and
      (
        tree = tree(project_uuid)
        needs_any?(tree, on_uuid, branch(tree, uuid))
      )
  end

  @doc """
  `circle_by_wait?/3` for `uuid` moved, with everything under it, under
  `parent_uuid`: its rows would wait on what the new parents wait on, and the
  parents would need them. A circle that is there already is not the move's:
  taking a task out of one is how it is undone.
  """
  @spec circle_by_move?(binary(), binary(), binary() | nil) :: boolean()
  def circle_by_move?(_project_uuid, _uuid, nil), do: false

  def circle_by_move?(project_uuid, uuid, parent_uuid) do
    enabled?(project_uuid) and
      (
        tree = project_uuid |> tree() |> detach(uuid)
        branch = branch(tree, uuid)

        is_map_key(needed(tree, [uuid], %{}), parent_uuid) or
          Enum.any?(inherited(tree, parent_uuid, @max_hops), &needs_any?(tree, &1, branch))
      )
  end

  # Every row of the project, held and pending ones too: they come back into
  # the list with their place and their dependencies.
  defp tree(project_uuid) do
    parents =
      from(a in Assignment,
        where: a.project_uuid == ^project_uuid,
        select: {a.uuid, a.parent_uuid}
      )
      |> repo().all()
      |> Map.new()

    waits =
      from(d in Dependency,
        join: a in Assignment,
        on: a.uuid == d.assignment_uuid,
        where: a.project_uuid == ^project_uuid,
        select: {d.assignment_uuid, d.depends_on_uuid}
      )
      |> repo().all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    with_children(%{parents: parents, waits: waits})
  end

  defp detach(tree, uuid), do: with_children(put_in(tree, [:parents, uuid], nil))

  defp with_children(%{parents: parents} = tree) do
    children = Enum.group_by(parents, &elem(&1, 1), &elem(&1, 0)) |> Map.delete(nil)
    Map.put(tree, :children, children)
  end

  # The rows of a walk are the keys of a plain map (`%{uuid => true}`):
  # dialyzer takes an empty MapSet seeding a recursion for a broken opaque.
  defp branch(tree, uuid), do: under(tree, [uuid], %{})

  defp under(_tree, [], seen), do: seen

  defp under(tree, [uuid | rest], seen) do
    if is_map_key(seen, uuid),
      do: under(tree, rest, seen),
      else: under(tree, Map.get(tree.children, uuid, []) ++ rest, Map.put(seen, uuid, true))
  end

  # Whether `uuid` needs one of `rows` other than itself: a whole that waits
  # on one of its own parts holds the other parts, not that one.
  defp needs_any?(tree, uuid, rows) do
    needed = needed(tree, [uuid], %{})
    Enum.any?(rows, fn {row, true} -> row != uuid and is_map_key(needed, row) end)
  end

  defp needed(_tree, [], seen), do: seen

  defp needed(tree, [uuid | rest], seen) do
    if is_map_key(seen, uuid) do
      needed(tree, rest, seen)
    else
      next = inherited(tree, uuid, @max_hops) ++ Map.get(tree.children, uuid, [])
      needed(tree, next ++ rest, Map.put(seen, uuid, true))
    end
  end

  # What the row waits on, and every row above it.
  defp inherited(_tree, nil, _hops), do: []
  defp inherited(_tree, _uuid, 0), do: []

  defp inherited(tree, uuid, hops),
    do: Map.get(tree.waits, uuid, []) ++ inherited(tree, tree.parents[uuid], hops - 1)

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

  # The task's own dependencies, then those of every task above it. The rows
  # climbed through count as closing: a parent that waits on its own part does
  # not hold that part back, and the part is closed with what is under it.
  defp task_blockers(nil, _level, _closing, _hops, acc), do: acc
  defp task_blockers(_uuid, _level, _closing, 0, acc), do: acc

  defp task_blockers(uuid, level, closing, hops, acc) do
    closing = MapSet.put(closing, uuid)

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
          else: [Map.take(row, [:uuid, :label, :project_uuid, :child_project_uuid])]
    end
  end
end
