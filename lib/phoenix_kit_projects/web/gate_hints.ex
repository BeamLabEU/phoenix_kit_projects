defmodule PhoenixKitProjects.Web.GateHints do
  @moduledoc """
  What the page says in advance about the two steps a task may be held back
  from — **start** and **done** (`PhoenixKitProjects.Gate`): the caption that
  stands under a button or a menu entry, and the line at a parent whose
  subtasks are all done and that did not close by itself.

  Everything comes from one `Gate.context/2` per page load, built from the
  rows the page already holds; the rows are judged in memory, as the write
  judges them (`Gate.transition_refusals/3`: a row closes with the open tasks
  under it, and the rows closed together count as done for the order). A
  project with no condition left to tick and no strict order has an inactive
  context, and there is nothing to say (`empty/0`).

  A hint says `disabled?` when something in this project holds the step: a
  condition of the row, or a row of this project it waits on. The page and the
  window hear only this project's changes, so when everything that holds the
  step lies in **another** project (an ancestor's row, under the strict
  order), the button stays on and only the caption is shown: the blocker may
  have been closed since, and the page would not be told. The server judges
  the step in any case.

  The page's rows only: the tasks of an expanded sub-project belong to another
  project's context and are not judged in advance.

  Names of the rows a task waits on are said as `Projects.refusal_text/2`
  says them: a task of a project the viewer cannot open is not named
  (`Projects.mask_refusals/2`).
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  alias PhoenixKitProjects.{CheckCatalog, Features, Gate, Outline, Projects}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  @names_shown 3

  @typedoc "What stands at a step: the caption, and whether the button is off."
  @type hint :: %{text: String.t(), disabled?: boolean()}

  @typedoc """
  `rows`: `%{row_uuid => %{"in_progress" => hint, "done" => hint}}`, only the
  steps that are held back; `parents`: `%{row_uuid => line}`.
  """
  @type t :: %{rows: %{binary() => %{optional(String.t()) => hint()}}, parents: map()}

  @doc "Nothing is held back."
  @spec empty() :: t()
  def empty, do: %{rows: %{}, parents: %{}}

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

      judged |> judge(ctx, rows) |> render(project, rows, scope)
    else
      empty()
    end
  end

  # ── The reasons ─────────────────────────────────────────────────────

  # `%{row_uuid => %{"in_progress" => [reason], "done" => [reason]}}`.
  defp judge(judged, ctx, rows) do
    by_parent = Enum.group_by(rows, & &1.parent_uuid)

    for row <- judged, into: %{} do
      {row.uuid,
       %{
         "in_progress" => start_reasons(ctx, row),
         "done" => done_reasons(ctx, row, by_parent)
       }}
    end
  end

  # One row at a time, with the rows closed with it counted as done, as the
  # server judges it: the rule is in memory (no read per row).
  defp start_reasons(ctx, %{status: status} = row) when status in ~w(waiting todo),
    do: group_reasons(ctx, [row], "in_progress")

  defp start_reasons(_ctx, _row), do: []

  defp done_reasons(_ctx, %{status: "done"}, _by_parent), do: []

  defp done_reasons(ctx, row, by_parent),
    do: group_reasons(ctx, [row | open_below(by_parent, row)], "done")

  defp group_reasons(ctx, group, to) do
    ctx
    |> Gate.refusals(group, to, closing_together: Enum.map(group, & &1.uuid))
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
  end

  # The tasks closed with `row`: all open task rows under it
  # (`Outline.would_tick_below/1`, from the rows already read).
  defp open_below(_by_parent, %{child_project_uuid: uuid}) when is_binary(uuid), do: []

  defp open_below(by_parent, row), do: descend(by_parent, row.uuid, 0)

  defp descend(_by_parent, _uuid, depth) when depth > 100, do: []

  defp descend(by_parent, uuid, depth) do
    for child <- Map.get(by_parent, uuid, []),
        row <- [child | descend(by_parent, child.uuid, depth + 1)],
        row.status != "done" and is_nil(row.child_project_uuid),
        do: row
  end

  # ── What is said ────────────────────────────────────────────────────

  defp render(reasons, project, rows, scope) do
    all = reasons |> Map.values() |> Enum.flat_map(&Map.values/1) |> List.flatten()
    open = Projects.open_projects(all, scope)
    # The words of every reason in the viewer's language, read once.
    words = all |> Projects.localize_refusals() |> Map.new(&{reason_id(&1), &1})

    reasons =
      Map.new(reasons, fn {uuid, steps} ->
        {uuid,
         Map.new(steps, fn {step, list} -> {step, Enum.map(list, &words[reason_id(&1)])} end)}
      end)

    parent_auto? = Outline.parent_auto?(project)
    by_parent = Enum.group_by(rows, & &1.parent_uuid)
    rows_by_uuid = Map.new(rows, &{&1.uuid, &1})

    texts =
      for {uuid, steps} <- reasons,
          held = Map.reject(steps, fn {_step, list} -> list == [] end),
          held != %{},
          into: %{} do
        {uuid, Map.new(held, fn {step, list} -> {step, hint(list, project, open)} end)}
      end

    parents =
      for {uuid, steps} <- reasons,
          steps["done"] != [],
          parent_auto? and parent_waiting?(rows_by_uuid[uuid], by_parent),
          into: %{} do
        {uuid, parent_line(steps["done"], open)}
      end

    %{rows: texts, parents: parents}
  end

  defp reason_id(%{kind: kind, uuid: uuid}), do: {kind, uuid}

  defp hint(reasons, %Project{uuid: project_uuid}, open),
    do: %{text: caption(reasons, open), disabled?: Enum.any?(reasons, &own?(&1, project_uuid))}

  # A condition of the row, or a row of this project: what this project's
  # own changes would lift. A row of another project is lifted there.
  defp own?(%{kind: :check}, _project_uuid), do: true
  defp own?(%{kind: :order, project_uuid: uuid}, project_uuid), do: uuid == project_uuid

  # A task whose subtasks are all done and that is still open: what closing
  # it would need is the line at it (`Outline`'s climb closes it when it can).
  defp parent_waiting?(%{child_project_uuid: nil, status: status, uuid: uuid}, by_parent)
       when status != "done" do
    case Map.get(by_parent, uuid, []) do
      [] -> false
      children -> Enum.all?(children, &(&1.status == "done"))
    end
  end

  defp parent_waiting?(_row, _by_parent), do: false

  defp mask(reasons, open), do: Projects.mask_refusals(reasons, &Map.get(open, &1, false))

  @doc """
  The caption under a step that is held back: how many conditions to tick,
  and what is waited for. `open` is `Projects.open_projects/2`'s answer.
  """
  @spec caption([Gate.reason()], %{binary() => boolean()}) :: String.t()
  def caption(reasons, open) do
    masked = mask(reasons, open)
    {system, manual} = masked |> Enum.filter(&(&1.kind == :check)) |> Enum.split_with(&system?/1)

    [tick_part(length(manual)), system_part(system) | waiting_parts(masked)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  # The parent's line: its subtasks are done, so it is the parent's own
  # conditions and order that are left.
  defp parent_line(reasons, open) do
    masked = mask(reasons, open)

    [
      if(Enum.any?(masked, &(&1.kind == :check)),
        do: gettext("subtasks are done — tick the conditions")
      )
      | waiting_parts(masked)
    ]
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

  defp names(order), do: order |> Enum.map(&(&1.label || "?")) |> shown()

  defp shown(names) do
    names = Enum.uniq(names)
    shown = names |> Enum.take(@names_shown) |> Enum.join(", ")
    more = length(names) - @names_shown
    if more > 0, do: "#{shown} +#{more}", else: shown
  end
end
