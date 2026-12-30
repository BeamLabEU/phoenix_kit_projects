defmodule PhoenixKitProjects.Web.Api.Json do
  @moduledoc """
  What every API controller shares: the error envelope, the checks a call
  passes before it does anything (scope, role floor, feature gate), the
  idempotency wrapper, and the JSON shapes of a task and a project.

  Errors are one shape, `{"error": {"code", "message", "details"?}}`, with
  a stable machine code and an English message (the API is locale-free; the
  codes are the contract, the messages are display text).
  """

  import Plug.Conn
  import Phoenix.Controller, only: [json: 2]

  alias PhoenixKit.API.Canonical
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope

  alias PhoenixKitProjects.{
    ApiKeys,
    AssigneeSet,
    Authz,
    Checks,
    Extensions,
    Features,
    Gate,
    InlineImages,
    Labels,
    Ledger,
    Projects,
    Statuses,
    TaskNotes
  }

  alias PhoenixKitProjects.Outline.Api, as: OutlineApi
  alias PhoenixKitProjects.Schemas.{ApiKey, Assignment, Project, Task}
  alias PhoenixKitProjects.Web.Api.{Assignee, Docs}

  # `waiting` (the default) is idle; `todo` ("can be started") is released.
  @lifecycle ~w(waiting todo in_progress done)
  @transitions %{
    "waiting" => ~w(todo in_progress done),
    "todo" => ~w(waiting in_progress done),
    "in_progress" => ~w(done todo),
    "done" => ~w(todo)
  }

  @doc "The lifecycle states a task can be in, and the moves allowed from each."
  @spec lifecycle() :: [String.t()]
  def lifecycle, do: @lifecycle

  @spec transitions() :: %{String.t() => [String.t()]}
  def transitions, do: @transitions

  @doc "Sends the error envelope with `status` and halts nothing — the caller returns the conn."
  @spec error(Plug.Conn.t(), atom() | integer(), String.t(), String.t(), map() | nil) ::
          Plug.Conn.t()
  def error(conn, status, code, message, details \\ nil) do
    body = %{code: code, message: message}
    body = if details, do: Map.put(body, :details, details), else: body

    conn
    |> put_status(status)
    |> json(%{error: body})
  end

  @doc "The key must carry `scope`, else 403 `scope_missing`."
  @spec require_scope(Plug.Conn.t(), String.t()) :: {:ok, Plug.Conn.t()} | {:halt, Plug.Conn.t()}
  def require_scope(conn, scope) do
    # Remembered: a request that moves to another project afterwards
    # (`rescope/2`) is checked again against THAT project's access.
    conn = assign(conn, :pk_required, Enum.uniq([scope | conn.assigns[:pk_required] || []]))

    cond do
      ApiKey.scope?(conn.assigns.pk_api_key, scope) ->
        {:ok, conn}

      reason = conn.assigns[:pk_home_refused] ->
        {:halt, home_refused(conn, reason)}

      true ->
        {:halt,
         error(
           conn,
           :forbidden,
           "scope_missing",
           "This key does not carry the #{scope} scope.",
           %{
             scope: scope
           }
         )}
    end
  end

  # A request that stays at a home the key can no longer use (`Auth`).
  defp home_refused(conn, :membership_ended),
    do:
      error(
        conn,
        :forbidden,
        "membership_ended",
        "This key acts for a person who is no longer a member of its home project. Name another project with project=<key>, or change the home on the API keys page."
      )

  defp home_refused(conn, _no_access),
    do:
      error(
        conn,
        :forbidden,
        "no_access",
        "This key has no access to its home project. Name another project with project=<key>, or set its access on the API keys page (Projects → API keys)."
      )

  @doc """
  Whether the key reaches a project at all: the nearest grant up the
  project's tree gives it some access there (`ApiKeys.access_for/2`, V24).
  """
  @spec within_reach?(ApiKey.t(), String.t()) :: boolean()
  def within_reach?(%ApiKey{} = key, project_uuid) when is_binary(project_uuid),
    do: match?({:ok, _}, ApiKeys.access_for(key, project_uuid))

  def within_reach?(_key, _), do: false

  @doc """
  Points the request at `params["project"]` (a key or uuid) when the key
  reaches that project (else 404 `not_found`), re-resolving the key's
  rights for it and re-checking every scope already required; without the
  param the request stays on the key's home project. Project-level calls take it;
  task-level calls find their project through the task (`rescope/2`).
  """
  @spec scope_project(Plug.Conn.t(), map()) :: {:ok, Plug.Conn.t()} | {:halt, Plug.Conn.t()}
  def scope_project(conn, params) do
    case Map.get(params, "project") do
      ref when is_binary(ref) and ref != "" ->
        # A uuid or a key (`ACME`): resolved first, then held to the key's
        # reach, so a key that names somebody else's project answers the
        # same 404 as one that names nothing.
        case Projects.get_project(ref) do
          %Project{uuid: uuid} when uuid == conn.assigns.pk_project.uuid ->
            {:ok, conn}

          %Project{uuid: uuid} = project ->
            if within_reach?(conn.assigns.pk_api_key, uuid),
              do: conn |> rescope(project) |> still_allowed(),
              else: {:halt, no_such_project(conn)}

          _ ->
            {:halt, no_such_project(conn)}
        end

      nil ->
        {:ok, conn}

      "" ->
        {:ok, conn}

      # Anything else (a number, a map) names no project: refused rather
      # than quietly acting at home.
      _ ->
        {:halt, no_such_project(conn)}
    end
  end

  @doc "The request now acts on `project`: the key's role and scopes become that project's grant's, and its feature gates apply."
  @spec rescope(Plug.Conn.t(), Project.t()) :: Plug.Conn.t()
  def rescope(conn, %Project{} = project) do
    key = conn.assigns.pk_api_key

    # The key as it acts HERE (V24): its role and scopes are this
    # project's grant's, never the home project's.
    view =
      case ApiKeys.view(key, project) do
        {:ok, view} -> view
        _ -> %{key | role: nil, scopes: []}
      end

    conn
    |> assign(:pk_api_key, view)
    |> assign(:pk_home_refused, nil)
    |> assign(:pk_project, project)
    |> assign(:pk_fx, Features.gates(project))
  end

  @doc """
  After a move to another project (`rescope/2`): every scope the request
  already required must hold there too, else 403 `scope_missing`.
  """
  @spec still_allowed(Plug.Conn.t()) :: {:ok, Plug.Conn.t()} | {:halt, Plug.Conn.t()}
  def still_allowed(conn) do
    key = conn.assigns.pk_api_key

    case Enum.reject(conn.assigns[:pk_required] || [], &ApiKey.scope?(key, &1)) do
      [] ->
        put_view(key)
        {:ok, conn}

      [scope | _] ->
        {:halt,
         error(
           conn,
           :forbidden,
           "scope_missing",
           "This key does not carry the #{scope} scope in project #{conn.assigns.pk_project.key || conn.assigns.pk_project.uuid}.",
           %{scope: scope, project: conn.assigns.pk_project.key}
         )}
    end
  end

  defp no_such_project(conn) do
    error(
      conn,
      :not_found,
      "not_found",
      "No such project within this key's reach. GET /me lists every project the key reaches."
    )
  end

  @doc "The key's role must meet `action`'s floor on this project, else `refused_action/3`."
  @spec require_action(Plug.Conn.t(), atom()) :: {:ok, Plug.Conn.t()} | {:halt, Plug.Conn.t()}
  def require_action(conn, action) do
    %{pk_api_key: key, pk_project: project} = conn.assigns

    if Authz.can_role?(project, key.role, action) do
      {:ok, conn}
    else
      {status, body} = refused_action(project, key, action)
      {:halt, conn |> put_status(status) |> json(body)}
    end
  end

  @doc """
  The 403 of a key that may not do `action` on `project`, as `error_body/4`:
  `project_archived` where only the archive refuses it, else `forbidden` (the
  key could not do it on the restored project either).
  """
  @spec refused_action(Project.t(), ApiKey.t(), atom()) :: {integer(), map()}
  def refused_action(project, key, action) do
    if Authz.archived_read_only?(project, action) and
         Authz.can_role?(%{project | archived_at: nil}, key.role, action),
       do:
         error_body(
           403,
           "project_archived",
           "This project is archived: its tasks are read-only until a person unarchives it. Time, comments and notes are still taken.",
           %{action: action}
         ),
       else:
         error_body(
           403,
           "forbidden",
           "A #{key.role} key may not #{action} on this project.",
           %{action: action, role: key.role}
         )
  end

  @doc "The project's `feature` (a gate of `Features.gates/1`) must be on, else 403 `feature_disabled`."
  @spec require_feature(Plug.Conn.t(), atom()) :: {:ok, Plug.Conn.t()} | {:halt, Plug.Conn.t()}
  def require_feature(conn, feature) do
    if Map.get(conn.assigns.pk_fx, feature, false),
      do: {:ok, conn},
      else:
        {:halt,
         error(
           conn,
           :forbidden,
           "feature_disabled",
           "The #{feature} feature is turned off for this project.",
           %{feature: feature}
         )}
  end

  @doc """
  Runs `fun` (returning `{status, body}`) once per `Idempotency-Key`
  header; a replay answers the stored response. `required: true` refuses a
  POST without the header (422 `idempotency_key_required`).
  """
  @spec idempotent(Plug.Conn.t(), keyword(), (-> {integer(), map()})) :: Plug.Conn.t()
  def idempotent(conn, opts, fun) do
    key = conn.assigns.pk_api_key

    case idempotency_key(conn) do
      :invalid ->
        # Sent, but not one we can keep: refused rather than run without
        # one — the caller believes it is protected, and a retry of a call
        # that ran unkeyed would do the work twice.
        error(
          conn,
          :unprocessable_entity,
          "idempotency_key_invalid",
          "The Idempotency-Key header must be sent once, 1 to 128 bytes."
        )

      header ->
        run_idempotent(conn, key, header, opts, fun)
    end
  end

  defp run_idempotent(conn, key, header, opts, fun) do
    if is_nil(header) and Keyword.get(opts, :required, false) do
      error(
        conn,
        :unprocessable_entity,
        "idempotency_key_required",
        "Send an Idempotency-Key header: one key per write, the same on every retry of it, so a retry cannot record this twice."
      )
    else
      # The same header on another project is another request (V24: one
      # key, many projects) — never a replay of the first one's answer.
      case ApiKeys.idempotent(key, scoped_header(header, conn), fun, request_hash(conn)) do
        {:ok, status, body} ->
          conn |> put_status(status) |> json(body)

        {:replay, status, body} ->
          conn
          |> put_resp_header("idempotent-replayed", "true")
          |> put_status(status)
          |> json(body)
      end
    end
  end

  @doc """
  What request an `Idempotency-Key` is bound to (V32): the SHA-256 of the
  method and path with the canonical JSON of the query and body parameters
  (`PhoenixKit.API.Canonical`: object keys sorted, so key order and
  whitespace do not count; a different value, type or list order does).
  The project is already in the stored key (`idempotency_scope/2`). Nil
  when the parameters cannot be put in that form (never for a JSON body):
  such a request is not compared.
  """
  @spec request_hash(Plug.Conn.t()) :: String.t() | nil
  def request_hash(conn) do
    Canonical.hash(conn.method <> " " <> conn.request_path, %{
      "body" => plain_params(conn.body_params),
      "query" => plain_params(conn.query_params)
    })
  rescue
    _ -> nil
  end

  defp plain_params(params) when is_map(params) and not is_struct(params), do: params
  defp plain_params(_), do: %{}

  defp scoped_header(nil, _conn), do: nil

  defp scoped_header(header, conn) do
    case conn.assigns[:pk_project] do
      %{uuid: uuid} -> idempotency_scope(header, uuid)
      _ -> header
    end
  end

  @doc """
  What an `Idempotency-Key` header is stored under for a project: the same
  header on another project is another request (V24).
  """
  @spec idempotency_scope(String.t(), String.t()) :: String.t()
  def idempotency_scope(header, project_uuid),
    do: :crypto.hash(:sha256, project_uuid <> ":" <> header) |> Base.encode16(case: :lower)

  # nil when absent; `:invalid` when sent but not keepable (empty, over 128
  # bytes, or sent twice).
  defp idempotency_key(conn) do
    case get_req_header(conn, "idempotency-key") do
      [] -> nil
      [v] when byte_size(v) in 1..128 -> v
      _ -> :invalid
    end
  end

  @doc """
  The key as the request acts with it, for the serializers below: set by
  `Auth` and again whenever the request settles in another project
  (`still_allowed/1`). A field from an area the key cannot read there is
  left empty (`may?/1`) — a task read with `tasks:read` alone carries no
  time, usage, notes or interactions. Side lookups that only `rescope/2`
  (a link checked on a parent) do not move it.
  """
  @spec put_view(ApiKey.t()) :: :ok
  def put_view(%ApiKey{} = key) do
    Process.put(:pk_api_view, key)
    # A rescope keeps what this request already read; only a NEW request
    # (the auth plug) starts the access cache afresh.
    # what was read for the key's person (`viewer/0`, `prefetch_images/1`)
    # is read again: rights are never carried from one request to the next
    Process.delete(:pk_api_viewer)
    Process.delete(:pk_api_images)
    Process.delete(:pk_api_subprojects)
    :ok
  end

  @doc "Whether the request's key may read or write `scope` where it acts (true outside the API)."
  @spec may?(String.t()) :: boolean()
  def may?(scope) do
    case Process.get(:pk_api_view) do
      %ApiKey{} = key -> ApiKey.scope?(key, scope)
      _ -> true
    end
  end

  @doc """
  Whether the request's key may read client interactions where it acts:
  the provider's read scope. With no provider there is no scope to hold,
  so nothing about interactions is shown.
  """
  @spec may_read_interactions?() :: boolean()
  def may_read_interactions? do
    case Extensions.api_provider("interactions") do
      %{module: provider} -> may?(provider.scopes().read)
      _ -> false
    end
  end

  @doc "A note as JSON (`TaskNotes.to_json/1`); its `usage` only with `usage:read`."
  @spec note(map()) :: map()
  def note(n) do
    json = TaskNotes.to_json(n)
    if may?("usage:read"), do: json, else: %{json | usage: nil}
  end

  @doc "The error envelope for a changeset, as a `{422, body}` pair for `idempotent/3`."
  @spec changeset_error(Ecto.Changeset.t()) :: {422, map()}
  def changeset_error(%Ecto.Changeset{} = cs) do
    details =
      Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
        Enum.reduce(opts, msg, fn {k, v}, acc ->
          String.replace(acc, "%{#{k}}", to_string(v))
        end)
      end)

    {422,
     %{error: %{code: "validation_failed", message: "Some fields are invalid.", details: details}}}
  end

  @doc """
  The reasons of a refusal as `key` may be told them: an open row is named
  only where the key could read it over this API. That takes `tasks:read` in
  the row's project (some other access there is not enough), and, for a
  sub-project's row, a reach into the sub-project (`visible_row?/1` hides
  the row otherwise). Each project is asked once.
  """
  @spec mask_refusals(ApiKey.t(), [Gate.reason()]) :: [map()]
  def mask_refusals(%ApiKey{} = key, reasons) when is_list(reasons) do
    order = Enum.filter(reasons, &(&1.kind == :order))
    projects = order |> Enum.map(& &1.project_uuid) |> Enum.uniq()
    readable = Map.new(projects, &{&1, ApiKeys.allows?(key, &1, "tasks:read")})

    children = order |> Enum.map(& &1.child_project_uuid) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    reached = Map.new(children, &{&1, within_reach?(key, &1)})

    Enum.map(reasons, fn
      %{kind: :order, project_uuid: project, child_project_uuid: child} = reason ->
        if readable[project] and Map.get(reached, child, true),
          do: reason,
          else: %{kind: :order, project_uuid: project, hidden: true}

      reason ->
        reason
    end)
  end

  @doc """
  What stopped a move (`Gate.reason/0`) as JSON: a condition still to tick
  (`kind: "check"`, its `uuid`, `title`, `phase`, the task's
  `assignment_uuid`, who ticks it — `mode` — and `hint_code`, the code of why
  the system said no, or null: never a text) or an open row to close first (`kind: "order"`, its
  `uuid`, `label` and `project_uuid`). An open row the caller may not read
  (`mask_refusals/2`) is only `kind` and
  `project_uuid`: neither its title nor its uuid is told.
  """
  @spec refusal_reasons([map()]) :: [map()]
  def refusal_reasons(reasons) when is_list(reasons) do
    Enum.map(reasons, fn
      %{kind: :check} = r ->
        %{
          kind: "check",
          uuid: r.uuid,
          title: r.title,
          phase: r.phase,
          assignment_uuid: r.assignment_uuid,
          mode: r.mode,
          hint_code: r.hint_code
        }

      %{kind: :order, hidden: true} = r ->
        %{kind: "order", project_uuid: r.project_uuid}

      %{kind: :order} = r ->
        %{kind: "order", uuid: r.uuid, label: r.label, project_uuid: r.project_uuid}
    end)
  end

  @doc "A `{status, body}` error pair for `idempotent/3`."
  @spec error_body(integer(), String.t(), String.t(), map() | nil) :: {integer(), map()}
  def error_body(status, code, message, details \\ nil) do
    body = %{code: code, message: message}
    body = if details, do: Map.put(body, :details, details), else: body
    {status, %{error: body}}
  end

  @doc """
  The JSON shape of a task (an assignment with its task or sub-project
  preloaded). `totals` — minutes, tokens and cents logged on it — comes
  from `Ledger.totals_for_assignments/1`: pass the batch for a list, or
  nothing for one task. `outline` is the project's shape
  (`Outline.Api.info/1`), read once for a list; one task reads its own.
  `checks` — the task's conditions (`Checks.list_many/1`'s list for it, `[]`
  when it has none): pass it for every row of a list; one task reads its
  own. A sub-project's row has none and reads nothing.
  """
  @spec task(
          Assignment.t(),
          map() | nil,
          [map()] | nil,
          [String.t()] | nil,
          map() | nil,
          [map()] | nil
        ) :: map()
  def task(
        %Assignment{} = a,
        totals \\ nil,
        labels \\ nil,
        interactions \\ nil,
        outline \\ nil,
        checks \\ nil
      ) do
    totals =
      (totals || Map.get(Ledger.totals_for_assignments([a.uuid]), a.uuid))
      |> whole_totals()
      |> visible_totals()

    labels = labels || Map.get(Labels.labels_for_assignments([a.uuid]), a.uuid, [])
    place = OutlineApi.place(outline || OutlineApi.info(a.project_uuid), a)

    %{
      totals: totals,
      uuid: a.uuid,
      # the short name: `ACME-42` for a task; for a sub-project row the
      # CHILD's key (work goes to the child — `parent_ref` is the row's
      # own place in this list). Accepted wherever a task uuid is.
      ref: Assignment.ref(a),
      number: a.number,
      parent_ref: if(a.child_project_uuid, do: Assignment.row_ref(a)),
      # the task this one sits under (`ACME-40`), null at the top level;
      # how deep it sits; and, for a task with tasks under it, how many of
      # the ones at the bottom of its branch are done
      parent_task: place.parent_task,
      depth: place.depth,
      subtasks: place.subtasks,
      kind: if(a.child_project_uuid, do: "subproject", else: "task"),
      # a nested project's own answers — a caught-up ongoing child reads
      # as in_progress at 100% on its row, this says why
      subproject: subproject_state(a),
      title: Assignment.label(a),
      description: description(a),
      status: a.status,
      allowed_transitions: Map.get(@transitions, a.status, []),
      priority: a.priority,
      progress_pct: a.progress_pct,
      # may be closed as not needed; and was: `done`, but no work was done
      optional: a.optional,
      skipped: a.skipped,
      estimated_duration: a.estimated_duration,
      estimated_duration_unit: a.estimated_duration_unit,
      position: a.position,
      task_uuid: a.task_uuid,
      child_project_uuid: a.child_project_uuid,
      waiting_on: a.waiting_on,
      origin: a.origin,
      start_date: a.start_date,
      end_date: a.end_date,
      start_time: a.start_time,
      end_time: a.end_time,
      deadline: a.deadline,
      overdue: Assignment.overdue?(a),
      labels: Enum.map(labels, & &1.name),
      # who it is FOR (a person, a team or a department), apart from who
      # made it and who started it
      assignee: Assignee.to_json(a),
      assignees: Assignee.list_json(a),
      created_by: %{person: a.created_by_uuid, key: a.created_by_key_uuid},
      started_by: %{person: a.started_by_uuid, key: a.started_by_key_uuid},
      words_by: if(a.words_by_key_uuid, do: %{key: a.words_by_key_uuid}, else: %{person: true}),
      interactions:
        if(may_read_interactions?(), do: interactions || interaction_uuids(a), else: []),
      library_task: library_task?(a),
      checks: checks_json(a, checks),
      started_at: a.started_at,
      completed_at: a.completed_at,
      inserted_at: a.inserted_at,
      updated_at: a.updated_at
    }
  end

  # The conditions of a task as the API tells them: who ticked is a person's
  # uuid or a key's, or the system's mark, never two of them, and null while
  # it is not ticked.
  defp checks_json(%Assignment{child_project_uuid: uuid}, _checks) when is_binary(uuid), do: []

  defp checks_json(%Assignment{uuid: uuid}, nil), do: checks_json(Checks.list(uuid))
  defp checks_json(_a, checks), do: checks_json(checks)

  defp checks_json(checks) do
    for c <- checks do
      %{
        uuid: c.uuid,
        phase: c.phase,
        title: c.title,
        checked_at: c.checked_at,
        checked_by: c.checked_by_uuid,
        checked_by_key: c.checked_by_key_uuid,
        mode: c.mode,
        check_key: c.check_key,
        params: c.params,
        checked_by_system: c.checked_by_system,
        hint_code: c.system_hint
      }
    end
  end

  @doc """
  What `GET /tasks/:id` adds for the worker picking the task up: the
  direction now (the latest `redirect` a person wrote), the last agent
  note's outcome, the one line to read (`display_summary`: the person's
  description, else the direction, else the latest agent summary marked
  as such), where the whole notes thread is, and the tasks directly under
  it (`subtask_refs`, in order).
  """
  @spec task_detail(Assignment.t()) :: map()
  def task_detail(%Assignment{} = a) do
    latest =
      if may?("notes:read"), do: TaskNotes.latest(a.uuid), else: %{redirect: nil, agent: nil}

    display = TaskNotes.display_summary(description(a), latest)

    %{
      subtask_refs: OutlineApi.subtask_refs(OutlineApi.info(a.project_uuid), a.uuid),
      direction: latest.redirect && note(latest.redirect),
      last_outcome: latest.agent && latest.agent.metadata["outcome"],
      latest_agent_note: latest.agent && note(latest.agent),
      display_summary: display,
      notes_url: Docs.url("/tasks/#{a.uuid}/notes")
    }
  end

  # The description as the caller may read it: its pictures (`pkfile:`
  # references, `InlineImages`) turned into addresses the key's person may
  # open — a private library's a time-window one. One they may not open
  # keeps its reference, as the editor's text does: an agent writes the
  # description back, and the picture must survive that (`to_refs/1` turns
  # the addresses back into references on save).
  defp description(a) do
    a
    |> raw_description()
    |> InlineImages.resolve(viewer(), urls: images(), keep_missing: true, holder: a)
  end

  defp raw_description(%Assignment{description: d}) when is_binary(d) and d != "", do: d
  defp raw_description(%Assignment{task: %Task{description: d}}), do: d
  defp raw_description(_), do: nil

  @doc """
  Reads the pictures of every description in `assignments` in one go, for
  the `task/6` calls of a list that follow (a read per row otherwise).
  """
  @spec prefetch_images([Assignment.t()]) :: :ok
  def prefetch_images(assignments) when is_list(assignments) do
    # Per project: whose pictures a description shows is its project's
    # (`InlineImages`' holder rule).
    urls =
      assignments
      |> Enum.group_by(& &1.project_uuid)
      |> Enum.reduce(%{}, fn {_project, rows}, acc ->
        texts = Enum.map(rows, &raw_description/1)
        Map.merge(acc, InlineImages.urls_for(texts, viewer(), holder: hd(rows)))
      end)

    Process.put(:pk_api_images, urls)
    :ok
  end

  defp images, do: Process.get(:pk_api_images, %{})

  # The person the request's key acts as, as a scope the storage checks
  # read (`ApiKey.user_uuid`; never narrowed to a session's active role — a
  # key has no session). Read once per request. A shared key acts for
  # nobody: it is not handed its minter's storage rights (an admin's would
  # sign any file on the site for whoever holds the token) — it sees the
  # pictures its project holds (`InlineImages`' holder rule) and public ones.
  defp viewer do
    case Process.get(:pk_api_view) do
      %ApiKey{user_uuid: uuid} when is_binary(uuid) -> person_scope(uuid)
      _ -> nil
    end
  end

  defp person_scope(uuid) do
    case Process.get(:pk_api_viewer) do
      {^uuid, scope} ->
        scope

      _ ->
        scope = uuid |> Auth.get_user() |> then(&(&1 && Scope.for_user(&1, narrow: false)))
        Process.put(:pk_api_viewer, {uuid, scope})
        scope
    end
  end

  defp library_task?(%Assignment{task: %Task{ad_hoc: ad_hoc}}), do: not ad_hoc
  defp library_task?(_), do: false

  @doc """
  A ledger entry as JSON: what it holds, who recorded it, the task it is on,
  the note it came with, and whether the figure was an estimate.
  """
  @spec entry(map()) :: map()
  def entry(e) do
    m = e.metadata || %{}

    %{
      uuid: e.uuid,
      kind: e.kind,
      amount: number(e.amount),
      task_uuid: e.assignment_uuid,
      actor: %{kind: e.actor_kind, uuid: e.actor_uuid},
      billable: e.billable == true,
      note: e.note,
      note_uuid: m["note_uuid"],
      model: m["model"],
      estimated: m["estimated"] == true,
      occurred_at: e.ended_at,
      recorded_at: e.inserted_at
    }
  end

  @doc "The interactions a task is linked to (the join table, V20), oldest link first."
  @spec interaction_uuids(Assignment.t()) :: [String.t()]
  def interaction_uuids(%Assignment{} = a), do: Projects.interactions_of(a)

  @doc "A ledger amount as JSON: whole numbers stay integers (`12`, not `12.0`); a fraction stays a float."
  @spec number(Decimal.t() | number() | nil) :: number() | nil
  def number(nil), do: nil
  def number(%Decimal{} = d), do: d |> Decimal.to_float() |> number()
  def number(f) when is_float(f), do: if(f == Float.round(f), do: trunc(f), else: f)
  def number(n), do: n

  # Minutes are the time area's, tokens and cost the usage area's.
  defp visible_totals(nil), do: nil

  defp visible_totals(totals) do
    hidden =
      if(may?("time:read"), do: [], else: [:minutes]) ++
        if may?("usage:read"), do: [], else: [:tokens, :cost_cents]

    drop_totals(totals, hidden)
  end

  defp drop_totals(totals, []), do: totals

  defp drop_totals(%{} = totals, hidden) do
    totals
    |> Map.drop(hidden)
    |> Map.new(fn
      {k, %{} = own} -> {k, drop_totals(own, hidden)}
      pair -> pair
    end)
  end

  defp whole_totals(nil), do: nil
  defp whole_totals(totals), do: Map.new(totals, fn {k, v} -> {k, number(v)} end)

  @doc "The JSON shape of the key's project."
  @spec project(Project.t()) :: map()
  def project(%Project{} = p) do
    # `assignee` and `assignees` below both read the set: load it once.
    p = AssigneeSet.preload_named(p)

    statuses =
      p
      |> Statuses.statuses_for()
      |> Enum.map(&%{slug: &1.slug, name: Map.get(&1, :name) || Map.get(&1, :title)})

    %{
      uuid: p.uuid,
      key: p.key,
      name: p.name,
      description: p.description,
      start_mode: p.start_mode,
      started_at: p.started_at,
      completed_at: p.completed_at,
      archived_at: p.archived_at,
      workflow_status: p.current_status_slug,
      available_workflow_statuses: statuses,
      completion: Project.completion(p),
      # Who the project is for (V30): the whole list, and `assignee` for an
      # old client — the one, or null for none and for several.
      assignee: Assignee.to_json(p),
      assignees: Assignee.list_json(p),
      caught_up: Projects.caught_up?(p),
      caught_up_since: Projects.caught_up_since(p),
      agent_policy: Project.agent_policy(p),
      parent_uuid: parent_uuid(p),
      subprojects:
        p.uuid
        |> Projects.child_projects()
        |> Enum.filter(&reachable?/1)
        |> Enum.map(&subproject/1)
    }
  rescue
    _ -> %{uuid: p.uuid, key: p.key, name: p.name}
  end

  defp parent_uuid(%Project{uuid: uuid}) do
    case Projects.parent_chain(uuid) do
      [] -> nil
      chain -> List.last(chain).uuid
    end
  end

  @doc """
  Reads, for a list of task rows, what showing their sub-project rows needs
  — the key's access to each sub-project (`ApiKeys.access_map/2`) and each
  one's progress (`Projects.caught_up_states/1`) — in a fixed number of
  reads, so `visible_row?/1` and the row's `subproject` read nothing more
  per row. Returns the rows.
  """
  @spec prime_rows([Assignment.t()]) :: [Assignment.t()]
  def prime_rows(rows) when is_list(rows) do
    uuids =
      rows
      |> Enum.map(fn
        %Assignment{child_project_uuid: uuid} -> uuid
        _ -> nil
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if uuids != [] do
      with %ApiKey{} = key <- Process.get(:pk_api_view), do: ApiKeys.access_map(key, uuids)

      Process.put(
        :pk_api_subprojects,
        Map.merge(Process.get(:pk_api_subprojects) || %{}, Projects.caught_up_states(uuids))
      )
    end

    rows
  end

  @doc """
  Whether a row of a task list may be shown to the request's key: every
  task, and a sub-project's row only when the key reaches that sub-project
  (a grant can stop there — its name and progress are then not shown).
  """
  @spec visible_row?(Assignment.t()) :: boolean()
  def visible_row?(%Assignment{child_project_uuid: nil}), do: true

  def visible_row?(%Assignment{child_project_uuid: uuid}) do
    case Process.get(:pk_api_view) do
      %ApiKey{} = key -> within_reach?(key, uuid)
      _ -> true
    end
  end

  # A child the request's key reaches (a grant can stop at its project).
  defp reachable?(%Project{uuid: uuid}) do
    case Process.get(:pk_api_view) do
      %ApiKey{} = key -> within_reach?(key, uuid)
      _ -> true
    end
  end

  # A nested project as its parent lists it: enough to pick one and pass
  # it as `project`; `GET /project?project=<uuid>` has the rest.
  defp subproject(%Project{} = p) do
    %{
      uuid: p.uuid,
      key: p.key,
      name: p.name,
      description: p.description,
      workflow_status: p.current_status_slug,
      completion: Project.completion(p),
      caught_up: Projects.caught_up?(p),
      completed_at: p.completed_at,
      archived_at: p.archived_at
    }
  end

  defp subproject_state(%Assignment{child_project_uuid: nil}), do: nil

  defp subproject_state(%Assignment{child_project_uuid: uuid}) do
    case (Process.get(:pk_api_subprojects) || %{})[uuid] do
      %{project: child, caught_up: caught_up, caught_up_since: since} ->
        %{
          completion: Project.completion(child),
          caught_up: caught_up,
          caught_up_since: since,
          completed_at: child.completed_at
        }

      _ ->
        read_subproject_state(uuid)
    end
  end

  defp read_subproject_state(uuid) do
    case Projects.get_project(uuid) do
      nil ->
        nil

      child ->
        %{
          completion: Project.completion(child),
          caught_up: Projects.caught_up?(child),
          caught_up_since: Projects.caught_up_since(child),
          completed_at: child.completed_at
        }
    end
  end

  @doc "Whether the key may change this task's words: they are its own (it wrote them last), or the project allows it."
  def may_edit_text?(%ApiKey{uuid: key_uuid}, %Assignment{} = a, project) do
    a.words_by_key_uuid == key_uuid or
      Project.agent_policy(project)["edit_foreign_text"] == true
  end

  @doc "Whether the key may delete this task under the project's `delete_tasks` policy."
  @spec may_delete?(ApiKey.t(), Assignment.t(), map()) :: boolean()
  def may_delete?(%ApiKey{uuid: key_uuid}, %Assignment{} = a, project) do
    case Project.agent_policy(project)["delete_tasks"] do
      "any" -> true
      "own" -> a.created_by_key_uuid == key_uuid
      _ -> false
    end
  end

  @doc "Whether the key may start a task someone else has started (a claim)."
  @spec may_take?(ApiKey.t(), Assignment.t(), map()) :: boolean()
  def may_take?(%ApiKey{uuid: key_uuid}, %Assignment{} = a, project) do
    (is_nil(a.started_by_uuid) and is_nil(a.started_by_key_uuid)) or
      a.started_by_key_uuid == key_uuid or
      Project.agent_policy(project)["take_started_task"] == true
  end
end
