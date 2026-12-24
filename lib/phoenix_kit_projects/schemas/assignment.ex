defmodule PhoenixKitProjects.Schemas.Assignment do
  @moduledoc """
  A task instance within a project. Copies description and duration from
  the task template at creation time — editable independently.

  Tracks who completed the task via `completed_by_uuid` + `completed_at`.
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Changeset

  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitProjects.L10n

  alias PhoenixKitProjects.Schemas.{
    AssignmentAssignee,
    Dependency,
    Project,
    Task
  }

  # SHADOW schemas (staff-optional seam): projects' own read-only
  # mappings over the core-owned staff tables — see PhoenixKitProjects.People.
  alias PhoenixKitProjects.People.{Department, Person, Team}

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  # `waiting` (the default): idle — nobody is asked to do it yet. `todo` is
  # shown as "can be started": released, its people told (`Handoffs`).
  @statuses ~w(waiting todo in_progress done)
  @duration_units ~w(minutes hours days weeks fortnights months years)
  @translatable_fields ~w(description)

  @typedoc """
  JSONB map of secondary-language overrides. Same shape as
  `Project.translations_map`/`Task.translations_map`.
  """
  @type translations_map :: %{optional(String.t()) => %{optional(String.t()) => String.t()}}

  @type t :: %__MODULE__{
          uuid: UUIDv7.t() | nil,
          project_uuid: UUIDv7.t() | nil,
          project: Project.t() | Ecto.Association.NotLoaded.t() | nil,
          task_uuid: UUIDv7.t() | nil,
          task: Task.t() | Ecto.Association.NotLoaded.t() | nil,
          child_project_uuid: UUIDv7.t() | nil,
          child_project: Project.t() | Ecto.Association.NotLoaded.t() | nil,
          status: String.t() | nil,
          position: integer() | nil,
          description: String.t() | nil,
          estimated_duration: integer() | nil,
          estimated_duration_unit: String.t() | nil,
          counts_weekends: boolean() | nil,
          progress_pct: integer() | nil,
          track_progress: boolean() | nil,
          assigned_team_uuid: UUIDv7.t() | nil,
          assigned_team: Team.t() | Ecto.Association.NotLoaded.t() | nil,
          assigned_department_uuid: UUIDv7.t() | nil,
          assigned_department: Department.t() | Ecto.Association.NotLoaded.t() | nil,
          assigned_person_uuid: UUIDv7.t() | nil,
          assigned_person: Person.t() | Ecto.Association.NotLoaded.t() | nil,
          completed_by_uuid: UUIDv7.t() | nil,
          completed_by: User.t() | Ecto.Association.NotLoaded.t() | nil,
          completed_at: DateTime.t() | nil,
          started_at: DateTime.t() | nil,
          deadline: DateTime.t() | nil,
          repeat_rule: map() | nil,
          optional: boolean(),
          skipped: boolean(),
          start_time: Time.t() | nil,
          end_time: Time.t() | nil,
          parent_uuid: UUIDv7.t() | nil,
          translations: translations_map(),
          assignee_links: [AssignmentAssignee.t()] | Ecto.Association.NotLoaded.t(),
          assignee_keys: [{String.t(), String.t()}] | nil,
          dependencies: [Dependency.t()] | Ecto.Association.NotLoaded.t(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "phoenix_kit_project_assignments" do
    field(:status, :string, default: "waiting")
    field(:priority, :string, default: "normal")
    field(:position, :integer, default: 0)
    field(:description, :string)
    field(:estimated_duration, :integer)
    field(:estimated_duration_unit, :string)
    field(:counts_weekends, :boolean)
    field(:progress_pct, :integer, default: 0)
    field(:track_progress, :boolean, default: false)
    field(:completed_at, :utc_datetime)
    field(:translations, :map, default: %{})

    # Portal (chain V10): `public` opts an assignment into the project's
    # public portal list (default false — nothing leaks by existing);
    # `source` marks provenance ("internal" | "portal") so triage can
    # tell anonymous submissions apart. Both are SERVER-SET only —
    # never cast from form params (`public` flips via the dedicated
    # `set_public/2` context path, gated :edit_tasks).
    field(:public, :boolean, default: false)
    # On the PUBLIC board, or not. Deliberately separate from `public`:
    # that flag has meant "visible to whoever holds the secret link" since
    # the portal shipped, and reusing it for "visible to the open web"
    # would retroactively publish everything staff ever flagged under the
    # older, narrower promise. Nil = not on a public board.
    field(:board_published_at, :utc_datetime)
    field(:source, :string, default: "internal")
    # Whether staff have accepted this into the project. "pending" is a
    # request from a stranger that nobody has agreed to yet — it is NOT
    # work, so it stays out of the plan, the counts and every view until
    # somebody decides. Distinct from `status`, which describes work that
    # has already been accepted.
    field(:review_status, :string, default: "accepted")

    # V19 — what an agent needs on a task. Provenance: the person and/or
    # the API key that created and (last) started it. `waiting_on`: whom
    # the task waits for, nil when it does not — a badge beside the three
    # statuses, not a fourth. `origin`: where a relayed item came from
    # ("client", "boss").
    field(:created_by_uuid, UUIDv7)
    field(:created_by_key_uuid, UUIDv7)
    field(:started_by_uuid, UUIDv7)
    field(:started_by_key_uuid, UUIDv7)
    # Whose words the title and description are: the API key that wrote
    # them last, nil for a person's (V20). The wording policy's test.
    field(:words_by_key_uuid, UUIDv7)
    field(:waiting_on, :string)
    field(:origin, :string)
    # The task's own dates (V21): optional calendar days, either alone.
    # The task's number in its project (`ACME-42` is number 42 of the
    # project keyed `ACME`; chain V22). The database hands it out on insert
    # and never reuses one — never cast.
    field(:number, :integer, read_after_writes: true)
    field(:start_date, :date)
    field(:end_date, :date)
    # V26 — an optional wall-clock time on each planned day (zone-free,
    # like the dates); by when it has to be done (a moment, and the only
    # thing that makes a task overdue); when work really began (Start —
    # `completed_at` is when it really ended). The real times can be
    # corrected afterwards (`times_changeset/2`).
    field(:start_time, :time)
    field(:end_time, :time)
    field(:deadline, :utc_datetime)
    field(:started_at, :utc_datetime)
    # How the task comes back once done (V28, `PhoenixKitProjects.Repeats`):
    # `%{"every" => n, "unit" => "day" | "week" | "month"}`, nil: it does not.
    field(:repeat_rule, :map)
    # V33 — `optional`: the step may not be needed; `skipped`: it was closed
    # as not needed (its status is `done`). Server-set, never cast from a form.
    field(:optional, :boolean, default: false)
    field(:skipped, :boolean, default: false)

    belongs_to(:project, Project, foreign_key: :project_uuid, references: :uuid)
    belongs_to(:task, Task, foreign_key: :task_uuid, references: :uuid)

    # The task this one sits under (chain V23), nil at the top level. Same
    # project, never its own ancestor — a database trigger holds both. A
    # subtask is a whole task; `position` stays one depth-first order for
    # the project, so a parent is followed by everything under it
    # (`PhoenixKitProjects.Outline`). Never cast: a place in the list is
    # written only through `Outline.move/3` / `Outline.write_order/2`, which
    # keep that order and settle the ticks around it.
    belongs_to(:parent, __MODULE__, foreign_key: :parent_uuid, references: :uuid)

    # When set, this assignment IS a sub-project: instead of a reusable task
    # template it points at a child Project embedded in the parent's timeline.
    # Exactly one of `task_uuid` / `child_project_uuid` is set (DB XOR check +
    # `validate_task_xor_child/1`). The child is the source of truth; this
    # assignment's status/progress/duration are denormalized rollup values
    # synced by the context via `subproject_changeset/2`.
    belongs_to(:child_project, Project, foreign_key: :child_project_uuid, references: :uuid)

    belongs_to(:assigned_team, Team, foreign_key: :assigned_team_uuid, references: :uuid)

    belongs_to(:assigned_department, Department,
      foreign_key: :assigned_department_uuid,
      references: :uuid
    )

    belongs_to(:assigned_person, Person, foreign_key: :assigned_person_uuid, references: :uuid)

    belongs_to(:completed_by, User, foreign_key: :completed_by_uuid, references: :uuid)

    # The task's assignees (V29): any number of people, teams and
    # departments, all equal. The three `assigned_*` columns above mirror
    # them while there is exactly one. Read through `AssigneeSet.keys/1`.
    has_many(:assignee_links, AssignmentAssignee,
      foreign_key: :assignment_uuid,
      preload_order: [asc: :position, asc: :inserted_at]
    )

    # The set a changeset writes (`"assignees"`), as `[{kind, uuid}]`.
    field(:assignee_keys, :any, virtual: true)

    has_many(:dependencies, Dependency, foreign_key: :assignment_uuid)
    has_many(:dependents, Dependency, foreign_key: :depends_on_uuid)

    timestamps(type: :utc_datetime)
  end

  # `task_uuid` is no longer unconditionally required (V127): a sub-project
  # assignment carries `child_project_uuid` instead. The XOR is enforced by
  # `validate_task_xor_child/1` + the DB check constraint.
  @required ~w(project_uuid status)a
  @optional ~w(task_uuid child_project_uuid position description estimated_duration
               estimated_duration_unit counts_weekends progress_pct track_progress priority
               translations assigned_team_uuid assigned_department_uuid assigned_person_uuid
               waiting_on origin start_date end_date start_time end_time deadline
               repeat_rule optional)a

  # Server-only fields: set by trusted server code (completion tracking,
  # provenance), never cast from untrusted form params. Use `status_changeset/2`.
  @server_only ~w(completed_by_uuid completed_at created_by_uuid created_by_key_uuid
                  started_by_uuid started_by_key_uuid words_by_key_uuid started_at skipped)a

  @doc """
  Form-facing changeset. Does NOT allow setting `completed_by_uuid` or
  `completed_at` — those are server-owned fields (use `status_changeset/2`).
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(assignment, attrs) do
    assignment
    |> cast(attrs, @required ++ @optional)
    |> put_assignees(attrs)
    |> validate()
  end

  @doc """
  Server-trusted changeset that also allows setting completion fields.
  Use from context functions that own the completion transition, e.g.
  progress updates, explicit `complete_assignment/2`, or `reopen_assignment/1`.
  """
  @spec status_changeset(t(), map()) :: Ecto.Changeset.t()
  def status_changeset(assignment, attrs) do
    assignment
    |> cast(attrs, @required ++ @optional ++ @server_only)
    |> put_assignees(attrs)
    |> validate()
  end

  defp validate(changeset) do
    changeset
    |> mark_skipped()
    |> stamp_started()
    |> validate_required(@required)
    |> inline_image_refs()
    |> PhoenixKitProjects.RefText.expand_on_write([:description])
    |> validate_inclusion(:priority, ~w(urgent high normal low))
    |> validate_task_xor_child()
    |> validate_inclusion(:status, @statuses)
    |> validate_number(:estimated_duration, greater_than: 0, less_than: 2_147_483_648)
    |> validate_inclusion(:estimated_duration_unit, @duration_units)
    |> validate_number(:progress_pct, greater_than_or_equal_to: 0, less_than_or_equal_to: 100)
    |> validate_translations_shape()
    |> validate_length(:waiting_on, max: 200)
    |> validate_length(:origin, max: 40)
    |> validate_dates()
    |> validate_repeat_rule()
    |> check_constraint(:end_date,
      name: :phoenix_kit_project_assignments_dates_check,
      message: dates_message()
    )
    |> assoc_constraint(:project)
    |> assoc_constraint(:task)
    |> assoc_constraint(:child_project)
    |> assoc_constraint(:parent)
    |> check_constraint(:parent_uuid,
      name: :phoenix_kit_project_assignments_parent_project,
      message: gettext("the parent task is in another project")
    )
    |> check_constraint(:parent_uuid,
      name: :phoenix_kit_project_assignments_parent_cycle,
      message: gettext("a task cannot sit under itself")
    )
    |> validate_single_assignee()
    |> write_assignees()
    |> check_constraint(:assigned_team_uuid,
      name: :phoenix_kit_project_assignments_single_assignee,
      message: single_assignee_message()
    )
    |> task_xor_child_constraints()
  end

  # "Not needed" is a way of closing an optional row, set in the write that
  # closes it. Every other change of status takes the mark off; forced, so
  # it is written over a row marked since the caller read it.
  defp mark_skipped(changeset) do
    cond do
      get_change(changeset, :skipped) == true ->
        if get_change(changeset, :status) == "done" and get_field(changeset, :optional),
          do: changeset,
          else: add_error(changeset, :skipped, not_skippable_message())

      get_change(changeset, :status) ->
        force_change(changeset, :skipped, false)

      true ->
        changeset
    end
  end

  @doc false
  def not_skippable_message,
    do: gettext("only an optional task that is still open can be marked as not needed")

  defp validate_dates(changeset) do
    with %Date{} = from <- get_field(changeset, :start_date),
         %Date{} = to <- get_field(changeset, :end_date),
         order when order in [:lt, :eq] <- Date.compare(to, from),
         true <- order == :lt or times_reversed?(changeset) do
      add_error(changeset, :end_date, dates_message())
    else
      _ -> changeset
    end
  end

  # Work really began when the task first went in progress, by whatever
  # path (Start, the board, the form, the API); a reopened task keeps the
  # first start. Set here so no path can forget it.
  defp stamp_started(changeset) do
    if get_change(changeset, :status) == "in_progress" and
         is_nil(get_field(changeset, :started_at)) do
      put_change(changeset, :started_at, DateTime.utc_now() |> DateTime.truncate(:second))
    else
      changeset
    end
  end

  # Same planned day, the end's time before the start's.
  defp times_reversed?(changeset) do
    case {get_field(changeset, :start_time), get_field(changeset, :end_time)} do
      {%Time{} = from, %Time{} = to} -> Time.compare(to, from) == :lt
      _ -> false
    end
  end

  @doc """
  Corrects when the work really began and ended (`started_at`,
  `completed_at`): a late "Done" moved back to when it happened. Only the
  two times; who did it and the status are untouched. Neither may lie in
  the future, and the end is not before the start. A time is only set
  where the status has that moment: a finish on a done task, a start on
  one under way or done (a waiting task never began).
  """
  @spec times_changeset(t(), map()) :: Ecto.Changeset.t()
  def times_changeset(assignment, attrs) do
    now = DateTime.utc_now() |> DateTime.add(60, :second)

    assignment
    |> cast(attrs, [:started_at, :completed_at])
    |> validate_change(:started_at, &not_future(&1, &2, now))
    |> validate_change(:completed_at, &not_future(&1, &2, now))
    |> keep_when_it_happened(assignment)
    |> only_when_it_happened(assignment)
    |> then(fn cs ->
      with %DateTime{} = from <- get_field(cs, :started_at),
           %DateTime{} = to <- get_field(cs, :completed_at),
           :lt <- DateTime.compare(to, from) do
        add_error(cs, :completed_at, gettext("must not be before it was started"))
      else
        _ -> cs
      end
    end)
  end

  # A correction moves a time; it never erases one the status still
  # depends on: a done task keeps when it was finished, a started one when
  # it was started (`validate_change` is not called for a nil change).
  defp keep_when_it_happened(changeset, %{status: status}) do
    changeset
    |> refuse_clearing(:completed_at, status == "done")
    |> refuse_clearing(:started_at, status in ["in_progress", "done"])
  end

  defp refuse_clearing(changeset, field, true) do
    if Map.has_key?(changeset.changes, field) and is_nil(get_change(changeset, field)) and
         not is_nil(Map.get(changeset.data, field)),
       do: add_error(changeset, field, gettext("can be moved, not removed")),
       else: changeset
  end

  defp refuse_clearing(changeset, _field, false), do: changeset

  # The other way round: a NEW time where the status has no such moment —
  # a finish on a task not done, a start on one that never began — would
  # put on the record something that did not happen. Clearing one stays
  # the keep-rule's business above.
  defp only_when_it_happened(changeset, %{status: status}) do
    changeset
    |> validate_change(:completed_at, fn field, _at ->
      if status == "done", do: [], else: [{field, gettext("the task is not done")}]
    end)
    |> validate_change(:started_at, fn field, _at ->
      if status in ["in_progress", "done"],
        do: [],
        else: [{field, gettext("the task has not started")}]
    end)
  end

  defp not_future(field, %DateTime{} = at, now) do
    if DateTime.compare(at, now) == :gt,
      do: [{field, gettext("cannot be in the future")}],
      else: []
  end

  defp not_future(_field, _at, _now), do: []

  defp dates_message, do: gettext("must not be before the start date")

  @doc """
  True when the task's deadline has passed and it is not done (V26). The
  planned days never make a task overdue: they are a plan, the deadline is
  the promise. `now` defaults to the current moment.
  """
  @spec overdue?(t(), DateTime.t()) :: boolean()
  def overdue?(assignment, now \\ DateTime.utc_now())

  def overdue?(%__MODULE__{deadline: %DateTime{} = d, status: status}, %DateTime{} = now),
    do: status != "done" and DateTime.compare(d, now) == :lt

  def overdue?(_, _), do: false

  @doc """
  Where a task stands against its deadline: `:overdue` (passed, not done),
  `:soon` (due within the next two hours), `:set` (further off, or done)
  or `nil` (no deadline).
  """
  @spec deadline_state(t(), DateTime.t()) :: :overdue | :soon | :set | nil
  def deadline_state(assignment, now \\ DateTime.utc_now())

  def deadline_state(%__MODULE__{deadline: %DateTime{} = d, status: status} = a, now) do
    cond do
      status == "done" -> :set
      overdue?(a, now) -> :overdue
      DateTime.diff(d, now) <= 2 * 3600 -> :soon
      true -> :set
    end
  end

  def deadline_state(_, _), do: nil

  @doc """
  What this row is called: a task's ref (`ACME-42` — its project's key and
  its number there), and for a sub-project row the CHILD's own key, since
  work is logged against the child and not against the row that embeds it.
  `nil` until the project (or child) is loaded or keyed.
  """
  @spec ref(t()) :: String.t() | nil
  def ref(%__MODULE__{child_project_uuid: child, child_project: %{key: key}})
      when is_binary(child) and is_binary(key),
      do: key

  def ref(%__MODULE__{child_project_uuid: nil} = a), do: row_ref(a)
  def ref(_), do: nil

  @doc """
  The row's own `KEY-number` in the project that lists it — for a task the
  same as `ref/1`; for a sub-project row, its place in the parent's list.
  """
  @spec row_ref(t()) :: String.t() | nil
  def row_ref(%__MODULE__{number: number, project: %{key: key}}),
    do: PhoenixKitProjects.Refs.task_ref(key, number)

  def row_ref(_), do: nil

  @doc """
  Changeset for the parent-side linking assignment of a **sub-project**.

  Used both to create the linking row (`create_subproject/2`) and to sync the
  denormalized rollup fields whenever the child project changes
  (`Projects.recompute_project_completion/1`, which climbs the rollup to
  the parent). Unlike `changeset/2` it:

    * casts `child_project_uuid` and the server-owned rollup fields
      (`status` / `progress_pct` / `estimated_duration` / `completed_at` /
      `completed_by_uuid`) but never `task_uuid` — so a sub-project row can't
      be flipped into a task-backed one via this path;
    * does NOT require `estimated_duration > 0` — a child with no tasks rolls
      up to 0 planned hours, which is legitimate.
  """
  @spec subproject_changeset(t(), map()) :: Ecto.Changeset.t()
  def subproject_changeset(assignment, attrs) do
    assignment
    |> cast(attrs, [
      :project_uuid,
      :child_project_uuid,
      :position,
      :status,
      :progress_pct,
      :estimated_duration,
      :estimated_duration_unit,
      :track_progress,
      :completed_at,
      :completed_by_uuid
    ])
    |> validate_required([:project_uuid, :child_project_uuid, :status])
    |> validate_task_xor_child()
    |> validate_inclusion(:status, @statuses)
    |> validate_number(:estimated_duration, greater_than_or_equal_to: 0)
    |> validate_number(:progress_pct, greater_than_or_equal_to: 0, less_than_or_equal_to: 100)
    |> assoc_constraint(:project)
    |> assoc_constraint(:child_project)
    |> unique_constraint(:child_project_uuid,
      name: :phoenix_kit_project_assignments_child_project_unique,
      message: gettext("project is already a sub-project of another project")
    )
    |> task_xor_child_constraints()
  end

  # Exactly one of task_uuid / child_project_uuid must be present. Mirrors the
  # DB CHECK so changesets fail fast with a friendly message.
  defp validate_task_xor_child(changeset) do
    task = get_field(changeset, :task_uuid)
    child = get_field(changeset, :child_project_uuid)

    case {task, child} do
      {nil, nil} ->
        add_error(changeset, :task_uuid, gettext("a task or a sub-project is required"))

      {t, c} when not is_nil(t) and not is_nil(c) ->
        add_error(
          changeset,
          :child_project_uuid,
          gettext("an assignment cannot be both a task and a sub-project")
        )

      _ ->
        changeset
    end
  end

  defp task_xor_child_constraints(changeset) do
    check_constraint(changeset, :child_project_uuid,
      name: :phoenix_kit_project_assignments_task_xor_child,
      message: gettext("an assignment must be exactly one of a task or a sub-project")
    )
  end

  # An image the editor wrote by its address is kept by its file
  # (`InlineImages.put_refs/1`).
  defp inline_image_refs(changeset), do: PhoenixKitProjects.InlineImages.put_refs(changeset)

  # Shape guard for the `translations` JSONB. See `Project` for the
  # rationale; the contract lives on `L10n.valid_translations_shape?/1`.
  defp validate_translations_shape(changeset) do
    case get_change(changeset, :translations) do
      nil ->
        changeset

      val ->
        if L10n.valid_translations_shape?(val) do
          changeset
        else
          add_error(changeset, :translations, "is not a valid translations map")
        end
    end
  end

  # Mirrors the DB-level CHECK constraint on the assignee triple so
  # changesets fail fast with a friendly message instead of a raw
  # Postgrex error on concurrent inserts. Both the validator and the
  # check_constraint surface the same translated message — single
  # source kept here so the wording can't drift.
  defp validate_single_assignee(changeset) do
    set =
      Enum.count(
        [:assigned_team_uuid, :assigned_department_uuid, :assigned_person_uuid],
        &(get_field(changeset, &1) != nil)
      )

    if set > 1 do
      add_error(changeset, :assigned_team_uuid, single_assignee_message())
    else
      changeset
    end
  end

  # Several assignees (V29). The set comes from `"assignees"` (a list of
  # `{kind, uuid}`, `%{"kind", "uuid"}` or `"kind:uuid"`), or — the old
  # single-assignee forms and API — from the three `assigned_*` fields,
  # which then name the whole set (one, or none). Either way the three
  # columns end up as the mirror: the one assignee, or all empty when there
  # are none or several. The rows themselves are written in the save's own
  # transaction (`write_assignees/1`).
  @legacy_fields [:assigned_person_uuid, :assigned_team_uuid, :assigned_department_uuid]

  defp put_assignees(changeset, attrs) when is_map(attrs) do
    case PhoenixKitProjects.AssigneeSet.fetch_param(attrs) do
      {:ok, keys} ->
        # The same list again (a form posts it with every change): nothing
        # to write — unless the single fields beside it changed it.
        if keys == PhoenixKitProjects.AssigneeSet.keys(changeset.data) do
          legacy_assignees(changeset)
        else
          mirror = PhoenixKitProjects.AssigneeSet.mirror(keys)

          changeset
          |> then(&Enum.reduce(@legacy_fields, &1, fn f, cs -> put_change(cs, f, mirror[f]) end))
          |> put_change(:assignee_keys, keys)
        end

      :error ->
        add_error(changeset, :assigned_person_uuid, gettext("is not a list of assignees"))

      :none ->
        legacy_assignees(changeset)
    end
  end

  defp put_assignees(changeset, _attrs), do: changeset

  defp legacy_assignees(changeset) do
    if Enum.any?(@legacy_fields, &Map.has_key?(changeset.changes, &1)) do
      keys =
        PhoenixKitProjects.AssigneeSet.legacy_keys(%{
          assigned_person_uuid: get_field(changeset, :assigned_person_uuid),
          assigned_team_uuid: get_field(changeset, :assigned_team_uuid),
          assigned_department_uuid: get_field(changeset, :assigned_department_uuid)
        })

      put_change(changeset, :assignee_keys, keys)
    else
      changeset
    end
  end

  # A new task gets its uuid here, so its assignee rows can be written just
  # before it in the same transaction (their task reference is deferred).
  defp write_assignees(%Ecto.Changeset{valid?: true} = changeset) do
    case get_change(changeset, :assignee_keys) do
      keys when is_list(keys) ->
        changeset =
          if is_nil(changeset.data.uuid) and is_nil(get_change(changeset, :uuid)),
            do: put_change(changeset, :uuid, UUIDv7.generate()),
            else: changeset

        prepare_changes(changeset, fn cs ->
          PhoenixKitProjects.AssigneeSet.write_rows(cs.repo, get_field(cs, :uuid), keys)
          cs
        end)

      _ ->
        changeset
    end
  end

  defp write_assignees(changeset), do: changeset

  # A rule `Repeats` can read, or none: a rule it could not is refused
  # rather than stored to be ignored.
  defp validate_repeat_rule(changeset) do
    case get_change(changeset, :repeat_rule) do
      nil ->
        changeset

      rule ->
        case PhoenixKitProjects.Repeats.normalize(rule) do
          nil ->
            add_error(changeset, :repeat_rule, gettext("is not a way a task can repeat"))

          normal ->
            put_change(
              changeset,
              :repeat_rule,
              PhoenixKitProjects.Repeats.keep_day(normal, changeset.data.repeat_rule)
            )
        end
    end
  end

  defp single_assignee_message,
    do: gettext("only one of team, department, or person can be assigned")

  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "True when this assignment embeds a child project (a sub-project row)."
  @spec subproject?(t()) :: boolean()
  def subproject?(%__MODULE__{child_project_uuid: nil}), do: false
  def subproject?(%__MODULE__{child_project_uuid: _}), do: true

  @doc """
  The display label for this assignment, locale-aware: the child project's
  name for a sub-project, otherwise the task template's title. Requires the
  relevant association (`:child_project` or `:task`) to be preloaded — both are
  in `Projects`' `@assignment_preloads`. `lang` may be `nil` (primary value).

  Single source of truth so every render site (timeline title, comment header,
  dependency badge, remove-confirm, activity metadata) handles the sub-project
  case identically instead of dereferencing a `nil` task.
  """
  @spec label(t(), String.t() | nil) :: String.t() | nil
  def label(assignment, lang \\ nil)

  def label(%__MODULE__{child_project_uuid: nil} = a, lang),
    do: Task.localized_title(a.task, lang)

  def label(%__MODULE__{child_project: %Project{} = cp}, lang),
    do: Project.localized_name(cp, lang)

  def label(%__MODULE__{}, _lang), do: nil

  @doc """
  `label/2` with the task it sits under in front — "Kitchen / Order tiles" —
  for a place that shows a subtask away from its parent (a person's plate,
  a picker). Reads `:parent` when it is preloaded (with its `:task`), or the
  parent row passed as `parent`; a top-level task is just its label.
  """
  @spec label_under(t(), String.t() | nil, t() | nil) :: String.t() | nil
  def label_under(assignment, lang \\ nil, parent \\ nil)

  def label_under(%__MODULE__{parent_uuid: nil} = a, lang, _parent), do: label(a, lang)

  def label_under(%__MODULE__{} = a, lang, parent) do
    parent =
      case parent || a.parent do
        %__MODULE__{} = p -> p
        _ -> nil
      end

    case {parent && label(parent, lang), label(a, lang)} do
      {up, own} when is_binary(up) and is_binary(own) -> up <> " / " <> own
      {_, own} -> own
    end
  end

  @doc "DB-column field names that participate in the `translations` JSONB."
  @spec translatable_fields() :: [String.t()]
  def translatable_fields, do: @translatable_fields

  @doc """
  Returns the assignment's description in the requested language, with
  primary-fallback semantics: empty/missing override → the primary
  `description` column, which itself may be `nil` (in which case the
  caller's typical pattern is to fall further back to the parent task's
  `localized_description/2`). The double-fallback chain keeps existing
  call sites like `a.description || a.task.description` working
  locale-aware: `Assignment.localized_description(a, lang) ||
  Task.localized_description(a.task, lang)`.
  """
  @spec localized_description(t(), String.t() | nil) :: String.t() | nil
  def localized_description(%__MODULE__{} = a, lang) do
    case lookup_translation(a.translations, lang, "description") do
      nil -> a.description
      "" -> a.description
      val -> val
    end
  end

  defp lookup_translation(translations, lang, field)
       when is_map(translations) and is_binary(lang) do
    case L10n.language_entry(translations, lang) do
      %{} = lang_map -> Map.get(lang_map, field)
      _ -> nil
    end
  end

  defp lookup_translation(_translations, _lang, _field), do: nil
end
