defmodule PhoenixKitProjects.Web.GateHints do
  @moduledoc """
  What the page says in advance about the two steps a task may be held back
  from — **start** and **done** (`PhoenixKitProjects.Gate`): the caption that
  stands under a button or a menu entry.

  The rows are judged in memory, as the write judges them
  (`Gate.transition_refusals/3`: a row closes with the open tasks under it, and
  the rows closed together count as done for the order). A project with no
  condition left to tick and no strict order has nothing to say (`empty/0`).

  The task window asks for its one project (`build/4`, one `Gate.context/2`).
  The project page draws the rows of its open sub-projects too, each judged by
  its own project's rules: it hands over all of them at once with what it has
  read already (`build_many/3`), so the reads do not grow with their number.

  A hint says `disabled?` when something in this project holds the step: a
  condition of the row, or a row of this project it waits on. The page and the
  window hear only this project's changes, so when everything that holds the
  step lies in **another** project (an ancestor's row, under the strict
  order), the button stays on and only the caption is shown: the blocker may
  have been closed since, and the page would not be told. The server judges
  the step in any case.

  Names of the rows a task waits on are said as `Projects.refusal_text/2`
  says them: a task of a project the viewer cannot open is not named
  (`Projects.mask_refusals/2`).
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKitProjects.{CheckCatalog, Features, Gate, Outline, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  @names_shown 3

  @typedoc """
  What stands at a step: the caption, whether the button is off, and where
  the rows the strict order waits on are (`nil`: it does not hold the step).
  """
  @type hint :: %{text: String.t(), disabled?: boolean(), order: :here | :elsewhere | nil}

  @typedoc """
  `rows`: `%{row_uuid => %{"todo" => hint, "in_progress" => hint, "done" =>
  hint}}`, only the steps that are held back. `"todo"` is the release of a
  waiting row: the strict order alone holds it, a condition does not.
  """
  @type t :: %{rows: %{binary() => %{optional(String.t()) => hint()}}}

  @doc "Nothing is held back."
  @spec empty() :: t()
  def empty, do: %{rows: %{}}

  @doc """
  The hints for the rows of `project` (its own rows, as the page holds them)
  as `scope` may be told them. With `only: uuid` just that row is judged
  (the task window needs its own row's, not the page's).
  """
  @spec build(Project.t(), [Assignment.t()], term(), keyword()) :: t()
  def build(project, rows, scope, opts \\ [])
  def build(%Project{is_template: true}, _rows, _scope, _opts), do: empty()
  def build(_project, [], _scope, _opts), do: empty()

  def build(%Project{} = project, rows, scope, opts) do
    ctx = Gate.context(project.uuid)

    if ctx.active? do
      # Asked once here, not by the gate in each row's call.
      ctx = Map.put(ctx, :subproject_auto, Features.on?(project.uuid, "subproject_auto"))

      judged =
        case Keyword.get(opts, :only) do
          nil -> rows
          uuid -> Enum.filter(rows, &(&1.uuid == uuid))
        end

      render([{project.uuid, judge(judged, ctx, rows)}], scope)
    else
      empty()
    end
  end

  @doc """
  `build/4` for a page: the rows of several projects, `[{project, rows}]`, with
  what the page has read for all of them: `checks` — the conditions of the
  rows, by row (`Checks.list_many/1`; the ticked ones are left out here),
  `strict` — the projects the strict order acts on, `order` —
  `Order.load_many/1`'s answer for those.
  """
  @spec build_many([{Project.t(), [Assignment.t()]}], term(), %{
          checks: %{binary() => [map()]},
          strict: MapSet.t(binary()),
          order: map() | nil
        }) :: t()
  def build_many(groups, scope, %{checks: checks, strict: strict, order: order}) do
    judged =
      for {%Project{} = project, rows} <- groups,
          project.is_template != true,
          ctx =
            Gate.known_context(
              project.uuid,
              to_tick(rows, checks),
              if(MapSet.member?(strict, project.uuid), do: order)
            ),
          ctx.active?,
          do: {project, ctx, rows}

    auto = judged |> Enum.map(&elem(&1, 0)) |> Features.on_many("subproject_auto")

    judged
    |> Enum.map(fn {%{uuid: uuid}, ctx, rows} ->
      {uuid, judge(rows, Map.put(ctx, :subproject_auto, auto[uuid]), rows)}
    end)
    |> render(scope)
  end

  defp to_tick(rows, checks) do
    for %{uuid: uuid} <- rows,
        [_ | _] = open <- [checks |> Map.get(uuid, []) |> Enum.filter(&is_nil(&1.checked_at))],
        into: %{},
        do: {uuid, open}
  end

  @doc """
  The status a row's badge reads, from the row's hints: a `todo` task the
  strict order holds reads as waiting. Display only.
  """
  @spec shown_status(%{optional(String.t()) => hint()}, String.t()) :: String.t()
  def shown_status(%{"in_progress" => %{order: order}}, "todo") when order != nil,
    do: "waiting"

  def shown_status(_hints, status), do: status

  # ── The reasons ─────────────────────────────────────────────────────

  # `%{row_uuid => %{"todo" => [reason], "in_progress" => [reason], "done" => [reason]}}`.
  defp judge(judged, ctx, rows) do
    for row <- judged, into: %{} do
      start = start_reasons(ctx, row)

      {row.uuid,
       %{
         "todo" =>
           if(row.status == "waiting", do: Enum.filter(start, &(&1.kind == :order)), else: []),
         "in_progress" => start,
         "done" => done_reasons(ctx, row, rows)
       }}
    end
  end

  # One row at a time, with the rows closed with it counted as done, as the
  # server judges it: the rule is in memory (no read per row).
  defp start_reasons(ctx, %{status: status} = row) when status in ~w(waiting todo),
    do: group_reasons(ctx, [row], "in_progress")

  defp start_reasons(_ctx, _row), do: []

  defp done_reasons(_ctx, %{status: "done"}, _rows), do: []

  defp done_reasons(ctx, row, rows),
    do: group_reasons(ctx, [row | open_below(rows, row)], "done")

  defp group_reasons(ctx, group, to) do
    ctx
    |> Gate.refusals(group, to, closing_together: Enum.map(group, & &1.uuid))
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
  end

  # The tasks closed with `row`, from the rows already read.
  defp open_below(_rows, %{child_project_uuid: uuid}) when is_binary(uuid), do: []
  defp open_below(rows, row), do: Outline.would_tick_below(rows, row.uuid)

  # ── What is said ────────────────────────────────────────────────────

  # `judged`: `[{project_uuid, what judge/3 answered for its rows}]`.
  defp render(judged, scope) do
    all =
      for {_project, rows} <- judged,
          {_row, steps} <- rows,
          {_step, list} <- steps,
          reason <- list,
          do: reason

    open = Projects.open_projects(all, scope)
    # The words of every reason in the viewer's language, read once.
    words =
      all |> Projects.localize_refusals() |> Gate.mark_empty() |> Map.new(&{reason_id(&1), &1})

    rows =
      for {project_uuid, rows} <- judged,
          {uuid, steps} <- rows,
          held = Map.reject(steps, fn {_step, list} -> list == [] end),
          held != %{},
          into: %{} do
        {uuid,
         Map.new(held, fn {step, list} ->
           {step, list |> Enum.map(&words[reason_id(&1)]) |> hint(project_uuid, open)}
         end)}
      end

    %{rows: rows}
  end

  defp reason_id(%{kind: kind, uuid: uuid}), do: {kind, uuid}

  defp hint(reasons, project_uuid, open),
    do: %{
      text: caption(reasons, open),
      disabled?: Enum.any?(reasons, &own?(&1, project_uuid)),
      order: order_at(reasons, project_uuid)
    }

  defp order_at(reasons, project_uuid) do
    case for %{kind: :order} = r <- reasons, do: r.project_uuid do
      [] -> nil
      uuids -> if project_uuid in uuids, do: :here, else: :elsewhere
    end
  end

  # A condition of the row, or a row of this project: what this project's
  # own changes would lift. A row of another project is lifted there.
  defp own?(%{kind: :check}, _project_uuid), do: true
  defp own?(%{kind: :order, project_uuid: uuid}, project_uuid), do: uuid == project_uuid

  defp mask(reasons, open), do: Projects.mask_refusals(reasons, &Map.get(open, &1, false))

  @doc """
  The caption under a step that is held back: how many conditions to tick,
  and what is waited for, a sub-project without a task said to have none
  (`Gate.mark_empty/1`). `open` is `Projects.open_projects/2`'s answer.
  """
  @spec caption([Gate.reason()], %{binary() => boolean()}) :: String.t()
  def caption(reasons, open) do
    masked = mask(reasons, open)
    {system, manual} = masked |> Enum.filter(&(&1.kind == :check)) |> Enum.split_with(&system?/1)

    [tick_part(length(manual)), system_part(system) | waiting_parts(masked)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp tick_part(0), do: nil

  defp tick_part(count),
    do: ngettext("tick %{count} condition", "tick %{count} conditions", count)

  # A condition the system answers is named with what it waits for: the
  # host's text is made here, in the viewer's process.
  defp system?(reason), do: Map.get(reason, :mode, "manual") != "manual"

  defp system_part([]), do: nil

  defp system_part(system) do
    list =
      system
      |> Enum.map(fn reason ->
        case CheckCatalog.reason_text(reason) do
          text when is_binary(text) and text != "" -> "#{reason.title} — #{text}"
          _ -> reason.title
        end
      end)
      |> shown()

    gettext("first: %{list}", list: list)
  end

  defp waiting_parts(masked) do
    {hidden, order} =
      masked |> Enum.filter(&(&1.kind == :order)) |> Enum.split_with(&Map.get(&1, :hidden, false))

    [
      if(order != [], do: gettext("waiting for: %{list}", list: names(order))),
      if(hidden != [], do: gettext("waiting for a step outside this project"))
    ]
  end

  defp names(order), do: order |> Enum.map(&name/1) |> shown()

  defp name(%{empty: true} = reason),
    do: gettext("%{block} (has no tasks)", block: reason.label || "?")

  defp name(reason), do: reason.label || "?"

  defp shown(names) do
    names = Enum.uniq(names)
    shown = names |> Enum.take(@names_shown) |> Enum.join(", ")
    more = length(names) - @names_shown
    if more > 0, do: "#{shown} +#{more}", else: shown
  end
end
