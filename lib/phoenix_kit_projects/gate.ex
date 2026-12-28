defmodule PhoenixKitProjects.Gate do
  @moduledoc """
  The one place for the rule that stops a task moving forward: the
  conditions of the task not ticked yet (`PhoenixKitProjects.Checks`) and,
  where the strict order acts, what it still waits on
  (`PhoenixKitProjects.Order`).

  ## The rule

  Judged only when the row's status really changes, and only forward:

    * `waiting` / `todo` → `in_progress`: the conditions "before it starts"
      are ticked, and the order is clear;
    * not `done` → `done` (a jump from `waiting` / `todo` included, and a
      task closed by the tick rules): both phases ticked, and the order is
      clear;
    * everything else — a reopen, going back, a write that changes nothing
      — is not judged.

  A sub-project's row has no conditions; its order is judged only when a
  person sets its status (`subproject_auto` off in the project the row lies
  in: that switch is the parent's). The rows of a template are not judged
  at all.

  ## Cost

  `context/2` is built once per call that needs it (a status write, a
  `settle`, a page) and is lazy: a project with no condition left to tick
  and no strict order gets an inactive context that loads nothing more —
  `refusals/4` answers nothing for it.

  ## Reasons

    * `%{kind: :check, uuid, title, phase, assignment_uuid, mode, check_key,
      hint_code, check_state}` — a condition to tick; `mode` says who ticks it,
      `hint_code` the code of why the system said no (`nil` if it did not),
      `check_state` where the check stands for a condition the system answers
      (`PhoenixKitProjects.CheckCatalog`; `nil` for a manual one);
    * `%{kind: :order, uuid, label, project_uuid, child_project_uuid}` — an
      open row to close first; `child_project_uuid` is set when it is a
      sub-project's row.
  """

  require Logger

  alias PhoenixKitProjects.{Checks, Order, Outline}
  alias PhoenixKitProjects.Schemas.{Assignment, Project}

  import Ecto.Query

  @type reason ::
          %{
            kind: :check,
            uuid: binary(),
            title: String.t(),
            phase: String.t(),
            assignment_uuid: binary(),
            mode: String.t(),
            check_key: String.t() | nil,
            hint_code: String.t() | nil,
            check_state: PhoenixKitProjects.CheckCatalog.state() | nil
          }
          | %{
              kind: :order,
              uuid: binary(),
              label: String.t() | nil,
              project_uuid: binary(),
              child_project_uuid: binary() | nil
            }

  @typedoc "A row to judge: its `uuid`, its current `status` and `child_project_uuid`."
  @type row :: %{
          required(:uuid) => binary(),
          required(:status) => String.t(),
          optional(:child_project_uuid) => binary() | nil,
          optional(atom()) => term()
        }

  @phases %{"in_progress" => ["start"], "done" => ["start", "finish"]}

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # ── The context ─────────────────────────────────────────────────────

  @doc """
  What the rule reads for one project, once: the conditions not ticked yet
  of its tasks and, when the strict order acts on it, its rows and
  dependencies and those of the projects above (`Order.load/1`).

  A cheap look comes first: one read for "is any condition left to tick?"
  and the flag along the chain of parents. With neither, nothing else is
  loaded and the context is inactive. A template is always inactive.

  `order: false` leaves the order out (a new row has no place in the list
  yet; only its conditions are judged).

  A caller that judges many rows may put `subproject_auto: boolean` into the
  returned map: `refusals/4` then takes the project's switch from it instead of
  reading it in each call.
  """
  @spec context(binary(), keyword()) :: map()
  def context(project_uuid, opts \\ []) when is_binary(project_uuid) do
    checks? = Checks.pending?(project_uuid)
    order? = Keyword.get(opts, :order, true) and Order.enabled?(project_uuid)

    if (checks? or order?) and not template?(project_uuid) do
      known_context(
        project_uuid,
        if(checks?, do: Checks.pending(project_uuid), else: %{}),
        if(order?, do: Order.load(project_uuid))
      )
    else
      known_context(project_uuid, %{}, nil)
    end
  end

  @doc """
  `context/2` from what a caller judging several projects has read for all of
  them at once: the conditions left to tick, by task, and what
  `Order.load_many/1` answered (`nil` where the strict order does not act on
  this project). Reads nothing; a template is the caller's to leave out.
  """
  @spec known_context(binary(), map(), map() | nil) :: map()
  def known_context(project_uuid, checks, order) do
    %{
      project_uuid: project_uuid,
      active?: checks != %{} or order != nil,
      checks: checks,
      order: order,
      closing: MapSet.new()
    }
  end

  defp template?(project_uuid) do
    repo().one(from(p in Project, where: p.uuid == ^project_uuid, select: p.is_template)) != false
  end

  @doc """
  Whether a row new to the project is held back to `todo`: the strict order
  acts on the project and it is not a template. Nothing is judged for a
  new row's order (it is placed after it is written), so it is not made
  started or done.
  """
  @spec hold_back?(binary()) :: boolean()
  def hold_back?(project_uuid) when is_binary(project_uuid),
    do: Order.enabled?(project_uuid) and not template?(project_uuid)

  @doc """
  The context after rows were closed: they are `done` for the order from
  now on (`Outline` closes several rows of one write and judges the next
  with what the last one changed).
  """
  @spec mark_closed(map(), [binary()]) :: map()
  def mark_closed(ctx, uuids), do: put_status(ctx, uuids, "done")

  @doc "The context after rows were reopened (`in_progress`)."
  @spec mark_reopened(map(), [binary()]) :: map()
  def mark_reopened(ctx, uuids), do: put_status(ctx, uuids, "in_progress")

  defp put_status(%{order: %{} = order} = ctx, uuids, status),
    do: %{ctx | order: Order.put_status(order, ctx.project_uuid, uuids, status)}

  defp put_status(ctx, _uuids, _status), do: ctx

  # ── The rule ────────────────────────────────────────────────────────

  @doc """
  What stops each of `rows` going to `to` (`"in_progress"` or `"done"`):
  `%{uuid => [reason]}`, only the rows that are stopped — read a row's own
  with `Map.get(refusals, uuid, [])`. A row that is not moving forward is
  never stopped.

  `closing_together:` — the rows closed by the same write: for the order
  they count as done.
  """
  @spec refusals(map(), [row()], String.t(), keyword()) :: %{binary() => [reason()]}
  def refusals(ctx, rows, to, opts \\ [])
  def refusals(%{active?: false}, _rows, _to, _opts), do: %{}

  def refusals(ctx, rows, to, opts) do
    ctx = %{ctx | closing: MapSet.new(Keyword.get(opts, :closing_together, []))}
    rows = Enum.filter(rows, &forward?(&1, to))
    blockers = Order.blockers(judged_for_order(ctx, rows), ctx)

    for row <- rows,
        reasons = checks_reasons(ctx, row, to) ++ order_reasons(blockers, row),
        reasons != [],
        into: %{},
        do: {row.uuid, reasons}
  end

  @doc """
  What the strict order alone holds each of `rows` back for, answered as
  `refusals/4` does (`closing_together:` too); empty where it does not act.

  This is what a release (waiting → can be started) is judged on, when a person
  or a key asks for it: the conditions are the start's. The writes do not judge
  one; the hand-off's own is judged where it is made (`Handoffs.due?/2`).
  """
  @spec order_refusals(binary(), [row()], keyword()) :: %{binary() => [reason()]}
  def order_refusals(project_uuid, rows, opts \\ []) do
    closing = MapSet.new(Keyword.get(opts, :closing_together, []))
    blockers = Order.blockers(rows, %{context(project_uuid) | closing: closing})
    Map.new(rows, &{&1.uuid, order_reasons(blockers, &1)}) |> Map.reject(&(elem(&1, 1) == []))
  end

  @doc false
  # Whether `to` is a move forward for the row — the only moves judged.
  @spec forward?(map(), String.t()) :: boolean()
  def forward?(%{status: status}, "in_progress"), do: status in ["waiting", "todo"]
  def forward?(%{status: status}, "done"), do: status != "done"
  def forward?(_row, _to), do: false

  @doc false
  # The phases of the conditions a move to `to` judges.
  @spec phases(String.t()) :: [String.t()]
  def phases(to), do: Map.get(@phases, to, [])

  # A sub-project's row is a person's to move only when the parent's switch
  # lets the status be set by hand.
  defp judged_for_order(%{order: nil}, _rows), do: []

  defp judged_for_order(ctx, rows) do
    {links, tasks} = Enum.split_with(rows, &link?/1)

    if links != [] and subproject_auto?(ctx), do: tasks, else: rows
  end

  # Read when asked, unless the caller judging many rows has put the answer in
  # the context (`subproject_auto:`): one read for the page, not one per call.
  defp subproject_auto?(%{subproject_auto: on?}) when is_boolean(on?), do: on?

  defp subproject_auto?(ctx),
    do: PhoenixKitProjects.Features.on?(ctx.project_uuid, "subproject_auto")

  defp link?(%{child_project_uuid: uuid}), do: is_binary(uuid)
  defp link?(_row), do: false

  defp checks_reasons(ctx, row, to) do
    phases = Map.fetch!(@phases, to)

    for check <- Map.get(ctx.checks, row.uuid, []), check.phase in phases do
      %{
        kind: :check,
        uuid: check.uuid,
        title: check.title,
        phase: check.phase,
        assignment_uuid: check.assignment_uuid,
        mode: check.mode,
        check_key: check.check_key,
        params: check.params,
        hint_code: check.system_hint,
        check_state: check_state(check)
      }
    end
  end

  defp check_state(%{mode: "manual"}), do: nil
  defp check_state(%{check_key: key}), do: PhoenixKitProjects.CheckCatalog.state(key)

  defp order_reasons(blockers, row) do
    for blocker <- Map.get(blockers, row.uuid, []) do
      %{
        kind: :order,
        uuid: blocker.uuid,
        label: blocker.label,
        project_uuid: blocker.project_uuid,
        child_project_uuid: blocker.child_project_uuid
      }
    end
  end

  @doc """
  The reasons with `empty: true` on each open row to close first that is a
  sub-project without a task. Such a block is never done by itself, so what a
  person has to know is not only its name. One read, none without a reason of
  the order; a pending submission is not a task of the block yet.
  """
  @spec mark_empty([map()]) :: [map()]
  def mark_empty(reasons) when is_list(reasons) do
    case for %{kind: :order, uuid: uuid} <- reasons, uniq: true, do: uuid do
      [] ->
        reasons

      uuids ->
        empty = empty_blocks(uuids)

        Enum.map(reasons, fn reason ->
          if reason.kind == :order and Map.get(reason, :uuid) in empty,
            do: Map.put(reason, :empty, true),
            else: reason
        end)
    end
  end

  defp empty_blocks(uuids) do
    from(link in Assignment,
      left_join: a in Assignment,
      on: a.project_uuid == link.child_project_uuid and a.review_status == "accepted",
      where: link.uuid in ^uuids and not is_nil(link.child_project_uuid) and is_nil(a.uuid),
      select: link.uuid
    )
    |> repo().all()
  rescue
    # Only a word of the caption: the refusal is said without it.
    error ->
      Logger.warning("[Projects.Gate] empty blocks unknown: #{inspect(error.__struct__)}")
      []
  end

  # ── One row ─────────────────────────────────────────────────────────

  @doc """
  What stops one row going to `to`, the tasks closed with it counted: a
  task closed takes the open tasks under it (`Outline.would_tick_below/1`),
  so they are judged together, and a refusal of any of them is the row's.
  `[]` when nothing stops it. Builds its own context — for one write, not
  for a page.
  """
  @spec transition_refusals(binary(), row(), String.t()) :: [reason()]
  def transition_refusals(project_uuid, row, to) when is_binary(project_uuid) do
    with true <- forward?(row, to),
         %{active?: true} = ctx <- context(project_uuid) do
      below =
        if to == "done" and not link?(row),
          do: Outline.would_tick_below(Map.put(row, :project_uuid, project_uuid)),
          else: []

      ctx
      |> refusals([row | below], to, closing_together: Enum.map([row | below], & &1.uuid))
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()
    else
      _ -> []
    end
  end
end
