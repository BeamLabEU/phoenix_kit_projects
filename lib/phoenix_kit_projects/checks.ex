defmodule PhoenixKitProjects.Checks do
  @moduledoc """
  The conditions of a task: lines ticked "before it starts" (`"start"`) and
  "before it is closed" (`"finish"`), with who and when. Only task rows have
  them, at most `limit/0` each.

  This module owns the state rules and the writes; **who may** is the
  caller's (the LiveViews check roles). A list of a template's row can be
  edited but not ticked; a `done` row, or one under a `done` task, neither.
  Unticking changes no status: what holds a task back is the transition's rule.

  Every writer locks the project, then the row, then the condition, and reads
  again under the locks. History lines are written after the commit
  (`replace/3` hands its changes back for `log_changes/2`).

  A condition's `mode` is `"manual"` (a person ticks it), `"system"` (only the
  system does) or `"system_or_manual"`. Making, changing or removing one the
  system answers needs `system_rights?: true` (`Authz.settings?/1`) on every
  path that writes a list; a copy of the library's defaults is let through.
  `tick/2` and `untick/2` refuse what is the system's (`:system_only`);
  `apply_system/2` is the system's write, `clear_system_tick/2` the one way a
  person with the right takes a system tick back.
  """

  use Gettext, backend: PhoenixKitProjects.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitProjects.Activity
  alias PhoenixKitProjects.AssigneeAccess
  alias PhoenixKitProjects.CheckCatalog
  alias PhoenixKitProjects.Features
  alias PhoenixKitProjects.PubSub, as: ProjectsPubSub
  alias PhoenixKitProjects.Schemas.{Assignment, AssignmentCheck, Project, Task}

  @limit 20
  @max_ancestor_hops 100
  # What `params` may weigh, as JSON, when no description bounds them.
  @params_max 4096
  @hint_format ~r/\A[a-z0-9_]+\z/

  @type reason :: :not_found | :stale | :template | :closed | :system_only | :system_rights
  @type change :: %{required(String.t()) => term()}

  @typedoc "A condition as `normalize/2` hands it back."
  @type entry :: %{
          uuid: binary() | nil,
          phase: String.t(),
          title: String.t(),
          mode: String.t() | nil,
          check_key: String.t() | nil,
          params: map()
        }

  defp repo, do: RepoHelper.repo()

  @doc "The most conditions one task holds."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @typedoc "What `replace/3`, `tick/2` and `untick/2` refuse a person with."
  @type refusal ::
          :limit
          | :invalid
          | :closed
          | :template
          | :not_a_task
          | :stale
          | :not_found
          | :system_rights
          | :system_only
          | :check_disabled
          | :changed

  @doc """
  What a person is told when a write of conditions is refused: a list
  (`:limit`, `:invalid`), the task's state (`:closed`, `:template`,
  `:not_a_task`) or a screen that is old (`:stale`, `:not_found`).
  """
  @spec error_message(refusal()) :: String.t()
  def error_message(:limit),
    do: gettext("at most %{count} conditions are allowed", count: @limit)

  def error_message(:invalid),
    do:
      gettext("every condition needs a phase and a text of 1 to %{count} characters",
        count: AssignmentCheck.title_max()
      )

  def error_message(:closed),
    do: gettext("The task is done: its conditions can no longer be changed. Reopen it first.")

  def error_message(:template),
    do: gettext("The conditions of a template are not ticked: they are ticked in a project.")

  def error_message(:not_a_task),
    do: gettext("A sub-project has no conditions of its own.")

  def error_message(reason) when reason in [:stale, :not_found],
    do: gettext("The task has changed since this page was opened. Reload it and try again.")

  def error_message(:system_rights),
    do:
      gettext(
        "Only someone who may change the module's settings can add, change or remove a condition that the system checks."
      )

  def error_message(:system_only),
    do: gettext("The system ticks this condition: a person cannot tick it or take the tick back.")

  def error_message(:check_disabled),
    do: gettext("That check is switched off or is not offered by the application.")

  def error_message(:changed),
    do: gettext("The list of conditions has changed — open the task again.")

  # ── Reads ───────────────────────────────────────────────────────────

  # `start` before `finish`, then the place in the phase. The two phase
  # names sort the other way round alphabetically, and the column holds
  # nothing else (a CHECK), so a descending sort is "start" first.
  @doc "A task's conditions: before it starts first, then before it is closed, each in its order."
  @spec list(binary()) :: [AssignmentCheck.t()]
  def list(assignment_uuid) when is_binary(assignment_uuid) do
    AssignmentCheck
    |> where([c], c.assignment_uuid == ^assignment_uuid)
    |> ordered()
    |> repo().all()
  end

  @doc """
  The conditions of several tasks in one read: `%{assignment_uuid => [condition]}`,
  each list in `list/1`'s order. A task with none is not a key.
  """
  @spec list_many([binary()]) :: %{binary() => [AssignmentCheck.t()]}
  def list_many([]), do: %{}

  def list_many(assignment_uuids) when is_list(assignment_uuids) do
    AssignmentCheck
    |> where([c], c.assignment_uuid in ^assignment_uuids)
    |> ordered()
    |> repo().all()
    |> Enum.group_by(& &1.assignment_uuid)
  end

  @doc "Whether the task has any condition."
  @spec any?(binary()) :: boolean()
  def any?(assignment_uuid) when is_binary(assignment_uuid) do
    repo().exists?(from(c in AssignmentCheck, where: c.assignment_uuid == ^assignment_uuid))
  end

  @doc "Whether any task of the project has a condition that is not ticked."
  @spec pending?(binary()) :: boolean()
  def pending?(project_uuid) when is_binary(project_uuid) do
    repo().exists?(
      from(c in AssignmentCheck,
        join: a in Assignment,
        on: a.uuid == c.assignment_uuid,
        where: a.project_uuid == ^project_uuid and is_nil(c.checked_at)
      )
    )
  end

  @doc """
  The conditions not ticked yet of every task of the project, in one read:
  `%{assignment_uuid => [condition]}`, each list in `list/1`'s order.
  """
  @spec pending(binary()) :: %{binary() => [AssignmentCheck.t()]}
  def pending(project_uuid) when is_binary(project_uuid) do
    from(c in AssignmentCheck,
      join: a in Assignment,
      on: a.uuid == c.assignment_uuid,
      where: a.project_uuid == ^project_uuid and is_nil(c.checked_at)
    )
    |> ordered()
    |> repo().all()
    |> Enum.group_by(& &1.assignment_uuid)
  end

  @doc """
  Who ticked, as a person's name: `%{user_uuid => name}` for the people
  behind the ticks of `checks`, in one read. A person who is gone, and an
  API key, are not keys: the caller says "someone".
  """
  @spec names([AssignmentCheck.t()]) :: %{binary() => String.t()}
  def names(checks) when is_list(checks) do
    case for(c <- checks, is_binary(c.checked_by_uuid), uniq: true, do: c.checked_by_uuid) do
      [] ->
        %{}

      uuids ->
        uuids
        |> Auth.get_users_by_uuids()
        |> Map.new(&{&1.uuid, User.display_name(&1)})
    end
  end

  defp ordered(query),
    do: order_by(query, [c], desc: c.phase, asc: c.position, asc: c.inserted_at, asc: c.uuid)

  # ── The list a person edits ─────────────────────────────────────────

  @doc """
  What a list of `%{uuid?, phase, title, mode?, check_key?, params?}` says,
  checked: `{:ok, [%{uuid, phase, title, mode, check_key, params}]}` with the
  titles trimmed and an unknown or repeated `uuid` made `nil` (a new
  condition), or `{:error, :limit}` (over `limit/0`) / `{:error, :invalid}` (a
  phase that is neither `"start"` nor `"finish"`, a text outside 1–200
  characters, a mode that does not exist, a condition the system answers with
  no key or with params that are not an object, anything that is not a map)
  / `{:error, :system_rights}` / `{:error, :check_disabled}`.

  A condition the system answers is a right of its own (see the moduledoc):
  `opts`

    * `:system_rights?` — whether the caller has it; **without it, `false`**;
    * `:stored` — the conditions the task has now (structs or maps with
      `uuid`, `phase`, `mode`, `check_key`, `params`, `title`). An element
      with the `uuid` of one of them is that condition: with no `mode` it is
      left as it is (the form never saw the mode), and without the right it
      may not be changed (phase, mode, key or params), made manual or
      removed. An element with no known `uuid` is new, and with no `mode`
      manual;
    * `:library` — the defaults of the library task the row is made from: a
      new condition the system answers, that the library has too (as many
      times as it has it), is taken from the library and is no making.

  A new or changed condition the system answers takes its text and its params
  from the check's description (`PhoenixKitProjects.CheckCatalog`) where
  there is one: params that do not fit it are `:invalid`, and a check that is
  not switched on is `:check_disabled` for a new condition or a changed key.
  """
  @spec normalize(term(), keyword()) :: {:ok, [entry()]} | {:error, atom()}
  def normalize(items, opts \\ [])
  def normalize(items, _opts) when is_list(items) and length(items) > @limit, do: {:error, :limit}

  def normalize(items, opts) when is_list(items) do
    with {:ok, entries} <- parse_all(items), do: settle(entries, opts)
  end

  def normalize(_items, _opts), do: {:error, :invalid}

  defp parse_all(items) do
    items
    |> Enum.reduce_while({[], MapSet.new()}, fn item, {acc, seen} ->
      case one(item, seen) do
        {:ok, entry, seen} -> {:cont, {[entry | acc], seen}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> {:error, :invalid}
      {acc, _seen} -> {:ok, Enum.reverse(acc)}
    end
  end

  defp one(item, seen) when is_map(item) do
    phase = field(item, :phase)
    title = field(item, :title)

    with true <-
           phase in AssignmentCheck.phases() and is_binary(title) and
             title_length(String.trim(title)) in 1..AssignmentCheck.title_max(),
         {:ok, mode} <- parse_mode(field(item, :mode)),
         {:ok, key, params} <- parse_check(mode, item) do
      {uuid, seen} = take_uuid(field(item, :uuid), seen)

      {:ok,
       %{
         uuid: uuid,
         phase: phase,
         title: String.trim(title),
         mode: mode,
         check_key: key,
         params: params
       }, seen}
    else
      _ -> :error
    end
  end

  defp one(_item, _seen), do: :error

  defp parse_mode(nil), do: {:ok, nil}

  defp parse_mode(mode) when is_binary(mode),
    do: if(mode in AssignmentCheck.modes(), do: {:ok, mode}, else: :error)

  defp parse_mode(_mode), do: :error

  # A condition the system answers names its check and takes params that
  # are a JSON object; for the rest the two are nothing.
  defp parse_check(mode, _item) when mode in [nil, "manual"], do: {:ok, nil, %{}}

  defp parse_check(_mode, item) do
    key = item |> field(:check_key) |> trim_key()

    with true <- is_binary(key) and title_length(key) in 1..AssignmentCheck.key_max(),
         {:ok, params} <- json_object(raw_field(item, :params)) do
      {:ok, key, params}
    else
      _ -> :error
    end
  end

  defp trim_key(key) when is_binary(key), do: String.trim(key)
  defp trim_key(key), do: key

  defp json_object(nil), do: {:ok, %{}}

  defp json_object(%{} = value) when not is_struct(value) do
    json = JSON.encode!(value)

    with true <- byte_size(json) <= @params_max,
         {:ok, %{} = object} <- JSON.decode(json) do
      {:ok, object}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp json_object(_value), do: :error

  defp raw_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> stringify(value)
      :error -> stringify(Map.get(map, Atom.to_string(key)))
    end
  end

  defp stringify(value) when is_atom(value) and not is_nil(value) and not is_boolean(value),
    do: Atom.to_string(value)

  defp stringify(value), do: value

  # The database counts characters, not grapheme clusters.
  defp title_length(title), do: title |> String.codepoints() |> length()

  defp take_uuid(value, seen) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        if MapSet.member?(seen, uuid), do: {nil, seen}, else: {uuid, MapSet.put(seen, uuid)}

      :error ->
        {nil, seen}
    end
  end

  defp take_uuid(_value, seen), do: {nil, seen}

  # ── Who may make what: the rights and the fields settled ────────────

  # Each element is the stored condition it names, or a new one. The right
  # is asked only where something that is the system's changes; the list
  # of the library is spent as it covers new elements.
  defp settle(entries, opts) do
    rights? = Keyword.get(opts, :system_rights?, false) == true
    stored = opts |> Keyword.get(:stored, []) |> Map.new(&{&1.uuid, &1})

    library =
      opts
      |> Keyword.get(:library, [])
      |> library_entries()
      |> Enum.reject(&(&1.mode == "manual"))

    entries
    |> Enum.reduce_while({[], library}, fn e, {acc, library} ->
      case settle_one(e, Map.get(stored, e.uuid), rights?, library) do
        {:ok, entry, library} -> {:cont, {[entry | acc], library}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:error, reason} -> {:error, reason}
      {acc, _library} -> {:ok, Enum.reverse(acc)}
    end
  end

  # A condition the task has.
  defp settle_one(e, %{} = old, rights?, library) do
    case settle_known(e, old, old_mode(old), rights?) do
      {:ok, entry} -> {:ok, entry, library}
      {:error, reason} -> {:error, reason}
    end
  end

  # A new condition.
  defp settle_one(%{mode: mode} = e, nil, _rights?, library) when mode in [nil, "manual"],
    do: {:ok, %{e | mode: "manual"}, library}

  # One the library task has is a copy, for anyone: it is the library's, text
  # and all (a switched-off check does not get in the way of copying). Any
  # other is made, by someone with the right.
  defp settle_one(e, nil, rights?, library) do
    case take_from_library(library, e) do
      {:ok, match, library} ->
        {:ok, %{e | title: match.title}, library}

      :error when rights? ->
        with {:ok, entry} <- made(e, true), do: {:ok, entry, library}

      :error ->
        {:error, :system_rights}
    end
  end

  defp moved_system?(e, old, old_mode), do: old_mode != "manual" and e.phase != old.phase

  defp changed_system?(e, old),
    do: e.mode == "manual" or not same_definition?(e, old) or e.phase != old.phase

  defp settle_known(e, old, old_mode, rights?) do
    cond do
      # Not told: the form never saw it. It stays as it is — and so does its
      # place: moving what the system answers is the settings right's.
      is_nil(e.mode) ->
        if not rights? and moved_system?(e, old, old_mode),
          do: {:error, :system_rights},
          else: {:ok, kept(e, old)}

      e.mode == "manual" and old_mode == "manual" ->
        {:ok, e}

      not rights? and changed_system?(e, old) ->
        {:error, :system_rights}

      e.mode == "manual" ->
        {:ok, e}

      same_definition?(e, old) ->
        {:ok, %{e | title: old.title}}

      true ->
        made(e, old_mode == "manual" or e.check_key != old.check_key)
    end
  end

  defp old_mode(old), do: Map.get(old, :mode) || "manual"

  # The stored condition with the place and the text the form sent.
  defp kept(e, old) do
    mode = old_mode(old)

    %{
      e
      | mode: mode,
        check_key: Map.get(old, :check_key),
        params: Map.get(old, :params) || %{},
        title: if(mode == "manual", do: e.title, else: old.title)
    }
  end

  defp same_definition?(e, old),
    do:
      {e.mode, e.check_key, e.params} ==
        {old_mode(old), Map.get(old, :check_key), Map.get(old, :params) || %{}}

  # A condition made or changed by someone with the right: its params fit
  # the check's description, its text is built from it, and a new check is
  # one that is switched on.
  defp made(e, new_check?) do
    with :ok <- if(new_check?, do: ensure_enabled(e.check_key), else: :ok), do: derive(e)
  end

  defp ensure_enabled(key),
    do: if(CheckCatalog.state(key) == :enabled, do: :ok, else: {:error, :check_disabled})

  defp derive(e) do
    case CheckCatalog.describe(e.check_key) do
      :error ->
        {:ok, e}

      {:ok, %{title: template, params: declared}} ->
        with {:ok, params} <- cast_params(declared, e.params),
             title = fill(template, params),
             true <- title_length(title) in 1..AssignmentCheck.title_max() do
          {:ok, %{e | params: params, title: title}}
        else
          _ -> {:error, :invalid}
        end
    end
  end

  # Every param the check declares, of the type it declares; none it does not.
  defp cast_params(declared, params) do
    keys = for d <- declared, do: to_string(d.key)

    if Enum.all?(Map.keys(params), &(&1 in keys)) do
      Enum.reduce_while(declared, {:ok, %{}}, fn d, {:ok, acc} ->
        key = to_string(d.key)
        value = Map.get(params, key, Map.get(d, :default))

        case cast_param(d, value) do
          {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
          :error -> {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  defp cast_param(%{type: :integer} = d, value) do
    with {:ok, n} <- to_integer(value),
         true <- n >= Map.get(d, :min, n) and n <= Map.get(d, :max, n) do
      {:ok, n}
    else
      _ -> :error
    end
  end

  defp cast_param(_declared, _value), do: :error

  defp to_integer(n) when is_integer(n), do: {:ok, n}

  defp to_integer(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp to_integer(_value), do: :error

  defp fill(template, params) do
    Enum.reduce(params, template, fn {k, v}, acc ->
      String.replace(acc, "%{#{k}}", to_string(v))
    end)
  end

  defp definition(e), do: {e.phase, e.mode, e.check_key, e.params}

  # The library's element that covers `e`, and what is left of the library.
  defp take_from_library(library, e) do
    case Enum.find(library, &(definition(&1) == definition(e))) do
      nil -> :error
      match -> {:ok, match, List.delete(library, match)}
    end
  end

  @doc """
  What a task made in the project takes of its library task's conditions
  (`Task.checks`): all of them where the project's `conditions` switch is on,
  there or above it, else none. Only for a copy from the library: a row copied
  from a template or another project keeps the conditions it has.
  """
  @spec from_library(Task.t(), binary() | nil) :: [map()]
  def from_library(%Task{checks: checks}, project_uuid) when checks == [] or is_nil(project_uuid),
    do: []

  def from_library(%Task{checks: checks}, project_uuid) do
    if Features.on?(project_uuid, "conditions") or
         AssigneeAccess.acting(project_uuid, "conditions") == :on,
       do: checks,
       else: []
  end

  @doc """
  The defaults a library task keeps (`Task.checks`): `%{"phase", "title"}`
  maps — a condition the system answers adds `"mode"`, `"check_key"` and
  `"params"` — no uuids, checked like `normalize/2`.

  Without `:system_rights?` the list is allowed only if the conditions the
  system answers in it are, as a multiset by `{phase, mode, check_key,
  params}`, the ones in `:stored` (the defaults the task has now; none for a
  task that is being made); their texts are the stored ones. With the right,
  a condition that is not in `:stored` gets its params and text from the
  check's description as in `normalize/2`.
  """
  @spec normalize_defaults(term(), keyword()) ::
          {:ok, [%{String.t() => term()}]} | {:error, atom()}
  def normalize_defaults(items, opts \\ []) do
    rights? = Keyword.get(opts, :system_rights?, false) == true

    with {:ok, entries} <- normalize_shape(items),
         {:ok, entries} <- settle_defaults(entries, Keyword.get(opts, :stored, []), rights?) do
      {:ok, Enum.map(entries, &default_map/1)}
    end
  end

  defp normalize_shape(items) when is_list(items) and length(items) > @limit,
    do: {:error, :limit}

  defp normalize_shape(items) when is_list(items), do: parse_all(items)
  defp normalize_shape(_items), do: {:error, :invalid}

  defp settle_defaults(entries, stored, rights?) do
    held = stored |> library_entries() |> Enum.filter(&(&1.mode != "manual"))

    entries
    |> Enum.map(&%{&1 | uuid: nil, mode: &1.mode || "manual"})
    |> Enum.reduce_while({:ok, [], held}, fn e, {:ok, acc, held} ->
      case default_entry(e, held, rights?) do
        {:ok, entry, held} -> {:cont, {:ok, [entry | acc], held}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      # Left over: a default the system answers was taken out.
      {:ok, _acc, [_ | _]} when not rights? -> {:error, :system_rights}
      {:ok, acc, _held} -> {:ok, Enum.reverse(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  # A default is one of the stored ones (and then it is that one, text and
  # all), or — for someone with the right — a new one.
  defp default_entry(%{mode: "manual"} = e, held, _rights?), do: {:ok, e, held}

  defp default_entry(e, held, rights?) do
    case Enum.find(held, &(definition(&1) == definition(e))) do
      %{} = match ->
        {:ok, %{e | title: match.title}, List.delete(held, match)}

      nil when rights? ->
        with {:ok, entry} <- derive(e), do: {:ok, entry, held}

      nil ->
        {:error, :system_rights}
    end
  end

  defp library_entries(defaults) do
    with list when is_list(list) <- defaults,
         {:ok, entries} <- parse_all(Enum.filter(list, &is_map/1)) do
      Enum.map(entries, &%{&1 | mode: &1.mode || "manual"})
    else
      _ -> []
    end
  end

  defp default_map(%{mode: mode} = e) when mode in [nil, "manual"],
    do: %{"phase" => e.phase, "title" => e.title}

  defp default_map(e) do
    %{
      "phase" => e.phase,
      "title" => e.title,
      "mode" => e.mode,
      "check_key" => e.check_key,
      "params" => e.params
    }
  end

  @doc """
  Whether `items` is, as it stands, the task's list: the same conditions
  (uuid, phase, text, mode, check and params) in the same order. A list that
  is not valid, or that the caller may not make (`:system_rights?`), is
  never "the same". Read without a lock — it decides only whether a save
  needs the locks at all.
  """
  @spec unchanged?(binary(), term(), keyword()) :: boolean()
  def unchanged?(assignment_uuid, items, opts \\ []) do
    current = list(assignment_uuid)

    case items |> without_deleted(current, opts) |> normalize(norm_opts(opts, current)) do
      {:ok, wanted} -> same?(current, target(current, wanted, Keyword.get(opts, :known)))
      {:error, _} -> false
    end
  end

  defp norm_opts(opts, current),
    do: [system_rights?: Keyword.get(opts, :system_rights?, false), stored: current]

  # A condition the form saw and the task no longer has was deleted by somebody
  # since: the form's copy does not bring it back. Before `normalize/2`, which
  # would judge it as a new one (a system's needs a right).
  defp without_deleted(items, current, opts) when is_list(items) do
    seen = opts |> Keyword.get(:known) |> List.wrap() |> Enum.flat_map(&uuid_list/1)
    deleted = seen -- Enum.map(current, & &1.uuid)

    if deleted == [],
      do: items,
      else:
        Enum.reject(
          items,
          &(is_map(&1) and Enum.any?(uuid_list(field(&1, :uuid)), fn u -> u in deleted end))
        )
  end

  defp without_deleted(items, _current, _opts), do: items

  # What the list is to become: the one sent, and — when the form says what
  # it saw (`known`) — the conditions it did not see, marked `unseen`, at the
  # end of their phase. Without `known` the list sent is the whole list.
  defp target(_current, wanted, nil), do: wanted

  defp target(current, wanted, known) do
    seen = known |> List.wrap() |> Enum.flat_map(&uuid_list/1) |> MapSet.new()
    listed = for e <- wanted, e.uuid, into: MapSet.new(), do: e.uuid

    wanted ++
      for c <- current,
          not MapSet.member?(seen, c.uuid),
          not MapSet.member?(listed, c.uuid),
          do: as_entry(c)
  end

  defp as_entry(%AssignmentCheck{} = c) do
    %{
      uuid: c.uuid,
      phase: c.phase,
      title: c.title,
      mode: c.mode,
      check_key: c.check_key,
      params: c.params,
      unseen: true
    }
  end

  defp uuid_list(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> [uuid]
      :error -> []
    end
  end

  # Whether the save changes nothing: the unseen conditions are not the
  # form's to move, so they are left out of the comparison.
  defp same?(current, wanted) do
    unseen = for %{unseen: true, uuid: uuid} <- wanted, into: MapSet.new(), do: uuid
    listed = for {e, _} <- positioned(wanted), do: e

    [was, now] =
      for list <- [current, listed],
          do: for(c <- list, not MapSet.member?(unseen, c.uuid), do: fingerprint(c))

    was == now
  end

  defp fingerprint(c), do: {c.uuid, c.phase, c.title, c.mode, c.check_key, c.params}

  # Each condition with its place in its phase, `start` first and then
  # `finish`; the order inside a phase is the list's.
  defp positioned(wanted) do
    for phase <- AssignmentCheck.phases(),
        entries = Enum.filter(wanted, &(&1.phase == phase)),
        {entry, index} <- Enum.with_index(entries),
        do: {entry, index}
  end

  @doc """
  Sets the task's whole list to `items` (`[%{uuid?, phase, title, mode?,
  check_key?, params?}]`, in the order shown), **inside the caller's
  transaction**, with the caller's locks held (`Projects.update_assignment_form/3`
  takes them: the project, then the row). A condition named by `uuid` keeps
  its tick through a rename and a move; one left out is deleted; one with no
  (or an unknown) `uuid` is new. Every write is scoped to this task, so a
  `uuid` of another task's condition is just a new one.

  Answers `{:ok, changes}` — what to write to the history after the outer
  commit (`log_changes/2`); `[]` when the list is the one the task has, which
  is `:ok` whatever the task's state — or the reason it was refused:
  `:limit`, `:invalid`, `:closed` (the task is done, or under one that is),
  `:not_a_task` (the row is a sub-project's and `items` is not empty),
  `:not_found` (the row is gone), `:system_rights` (the list adds, changes
  or removes a condition the system answers and `:system_rights?` is not
  true), `:check_disabled`. The caller rolls back on an error.

  A condition moved to the other phase, or given another mode, check or
  params, loses its tick: "before it starts" and "before it is closed" are
  different confirmations, and so are the answers of two checks. A rename or
  a move inside the phase keeps it. No screen moves a condition to the other
  phase; a caller of the context API can, and no history line says it moved.

  `opts`: `:system_rights?` (see `normalize/2`); `:known` — the uuids of
  the conditions the form saw. With it only a condition in `known` and
  missing from `items` is deleted, and one in `known` that somebody else has
  deleted since stays deleted; one it did not see (added since) is never
  lost: a save that changes the list puts it at the end of its phase, and it
  does not count when the order is compared. Without it `items` is the whole
  list.
  """
  @spec replace(Assignment.t(), term(), keyword()) :: {:ok, [change()]} | {:error, refusal()}
  def replace(%Assignment{} = assignment, items, opts \\ []) do
    current = list(assignment.uuid)

    with {:ok, wanted} <-
           items |> without_deleted(current, opts) |> normalize(norm_opts(opts, current)) do
      wanted = target(current, wanted, Keyword.get(opts, :known))

      cond do
        length(wanted) > @limit ->
          {:error, :limit}

        same?(current, wanted) ->
          {:ok, []}

        true ->
          with :ok <- keeps_the_systems(current, wanted, opts),
               :ok <- writable(assignment, wanted),
               do: {:ok, write(assignment, current, wanted)}
      end
    end
  end

  # A condition the system answers is not removed by someone without the right.
  defp keeps_the_systems(current, wanted, opts) do
    kept = for e <- wanted, e.uuid, into: MapSet.new(), do: e.uuid

    if Keyword.get(opts, :system_rights?, false) == true or
         Enum.all?(current, &(&1.mode == "manual" or MapSet.member?(kept, &1.uuid))),
       do: :ok,
       else: {:error, :system_rights}
  end

  # The row as it stands under the caller's lock, not the caller's struct.
  defp writable(%Assignment{uuid: uuid}, wanted) do
    case repo().one(from(a in Assignment, where: a.uuid == ^uuid)) do
      nil ->
        {:error, :not_found}

      %Assignment{child_project_uuid: child} when is_binary(child) and wanted != [] ->
        {:error, :not_a_task}

      %Assignment{} = row ->
        if closed?(row), do: {:error, :closed}, else: :ok
    end
  end

  defp write(%Assignment{uuid: assignment_uuid}, current, wanted) do
    now = now()
    by_uuid = Map.new(current, &{&1.uuid, &1})
    lock_rows(assignment_uuid)

    {kept, fresh} =
      wanted
      |> positioned()
      |> Enum.split_with(fn {e, _} -> e.uuid && Map.has_key?(by_uuid, e.uuid) end)

    kept_uuids = MapSet.new(kept, fn {e, _} -> e.uuid end)
    gone = Enum.reject(current, &MapSet.member?(kept_uuids, &1.uuid))

    delete_rows(assignment_uuid, gone)
    update_rows(assignment_uuid, kept, by_uuid, now)
    insert_rows(assignment_uuid, fresh, now)

    changes(gone, kept, fresh, by_uuid, current)
  end

  # By uuid, as `SystemChecks` locks the conditions it asks about: written one
  # by one in the list's order, a save and a page's question could wait for
  # each other.
  defp lock_rows(assignment_uuid) do
    repo().all(
      from(c in AssignmentCheck,
        where: c.assignment_uuid == ^assignment_uuid,
        order_by: c.uuid,
        lock: "FOR UPDATE",
        select: c.uuid
      )
    )
  end

  defp delete_rows(_assignment_uuid, []), do: :ok

  defp delete_rows(assignment_uuid, gone) do
    uuids = Enum.map(gone, & &1.uuid)

    repo().delete_all(
      from(c in AssignmentCheck,
        where: c.assignment_uuid == ^assignment_uuid and c.uuid in ^uuids
      )
    )
  end

  defp update_rows(assignment_uuid, kept, by_uuid, now) do
    for {entry, index} <- kept,
        old = Map.fetch!(by_uuid, entry.uuid),
        {old.phase, old.title, old.position, old.mode, old.check_key, old.params} !=
          {entry.phase, entry.title, index, entry.mode, entry.check_key, entry.params} do
      repo().update_all(
        from(c in AssignmentCheck,
          where: c.assignment_uuid == ^assignment_uuid and c.uuid == ^entry.uuid
        ),
        set: update_set(old, entry, index, now)
      )
    end

    :ok
  end

  # A move to the other phase, or another mode, check or params, is another
  # confirmation: the tick is dropped — the system's too — and the answer
  # the system gave to the old question with it.
  defp update_set(old, entry, index, now) do
    base = [
      phase: entry.phase,
      title: entry.title,
      position: index,
      mode: entry.mode,
      check_key: entry.check_key,
      params: entry.params,
      updated_at: now
    ]

    if old.phase == entry.phase and
         {old.mode, old.check_key, old.params} == {entry.mode, entry.check_key, entry.params},
       do: base,
       else: base ++ unset_tick_attrs() ++ [system_hint: nil, system_asked_at: nil]
  end

  @doc """
  What takes a tick back, as the attributes of a write: no time, no person,
  no key, not the system's. Every writer that unticks goes through it, so a
  system's tick is never left half there (the table holds `checked_by_system`
  only with a time).
  """
  @spec unset_tick_attrs() :: keyword()
  def unset_tick_attrs,
    do: [
      checked_at: nil,
      checked_by_uuid: nil,
      checked_by_key_uuid: nil,
      checked_by_system: false
    ]

  @doc """
  Takes off the ticks people (or API keys) gave to the "before it is closed"
  conditions of the tasks `uuids`: a done task reopened asks them again.
  Those of "before it starts" and the system's own stay. Call it inside the
  transaction that reopens. No history line: it is part of the reopen.
  """
  @spec untick_reopened([binary()]) :: :ok
  def untick_reopened(uuids) do
    repo().update_all(
      from(c in AssignmentCheck,
        where:
          c.assignment_uuid in ^uuids and c.phase == "finish" and not is_nil(c.checked_at) and
            not c.checked_by_system
      ),
      set: unset_tick_attrs() ++ [updated_at: now()]
    )

    :ok
  end

  defp changes(gone, kept, fresh, by_uuid, current) do
    removed = for c <- gone, do: %{"op" => "removed", "phase" => c.phase, "title" => c.title}
    added = for {e, _} <- fresh, do: %{"op" => "added", "phase" => e.phase, "title" => e.title}
    edited = Enum.flat_map(kept, fn {e, _} -> edits(Map.fetch!(by_uuid, e.uuid), e) end)

    removed ++ added ++ edited ++ reordered(current, kept, by_uuid)
  end

  defp edits(old, e) do
    renamed =
      if old.title != e.title,
        do: [%{"op" => "renamed", "phase" => e.phase, "from" => old.title, "title" => e.title}],
        else: []

    mode_set =
      if {old.mode, old.check_key, old.params} != {e.mode, e.check_key, e.params},
        do: [
          %{
            "op" => "mode_set",
            "title" => e.title,
            "from_mode" => old.mode,
            "to_mode" => e.mode,
            "check_key" => e.check_key,
            "params" => e.params
          }
        ],
        else: []

    renamed ++ mode_set
  end

  # Only the conditions that stayed in their phase are compared: a removal
  # shifts the rest's numbers without changing who comes before whom.
  defp reordered(current, kept, by_uuid) do
    stayed =
      for {e, _} <- kept,
          not Map.get(e, :unseen, false),
          Map.fetch!(by_uuid, e.uuid).phase == e.phase,
          into: MapSet.new(),
          do: e.uuid

    was = for c <- current, MapSet.member?(stayed, c.uuid), do: c.uuid
    now = for {e, _} <- kept, MapSet.member?(stayed, e.uuid), do: e.uuid

    if was == now, do: [], else: [%{"op" => "reordered"}]
  end

  # ── Ticks ───────────────────────────────────────────────────────────

  @doc """
  Ticks a condition: who (`:actor_uuid`, a person, or `:key_uuid`, an API
  key) and when are written with it. `opts` **must** carry `:assignment_uuid`,
  the task the caller sees the condition on. Already ticked: the tick as it
  was, nothing written, nothing logged.

  Errors: `:not_found` (no such condition, or a uuid that is none),
  `:stale` (the condition is gone, is not this task's, or its task now sits
  in another project — the screen the caller acted on is old), `:template`,
  `:closed`, `:system_only` (the system ticks this condition: a `system`
  one while its check is on or cannot be told, the tick of the system in a
  `system_or_manual` one), or the changeset of a write the database refused.
  A person's tick is never the system's (`checked_by_system` false). Once the
  tick has committed the pages of the project are told (`:assignment_updated`).
  """
  @spec tick(term(), keyword()) ::
          {:ok, AssignmentCheck.t()} | {:error, reason() | Ecto.Changeset.t()}
  def tick(check_uuid, opts), do: set_tick(check_uuid, opts, :tick)

  @doc "Unticks a condition. Same rules and errors as `tick/2`; not ticked: nothing written."
  @spec untick(term(), keyword()) ::
          {:ok, AssignmentCheck.t()} | {:error, reason() | Ecto.Changeset.t()}
  def untick(check_uuid, opts), do: set_tick(check_uuid, opts, :untick)

  @doc """
  Takes the system's tick back — the one way a person does: for a condition
  whose check is switched off or no longer declared, which the system will
  not tick again (a "yes" that was wrong, a payment that was reversed). `opts`
  as for `untick/2`, and **`:system_rights?` must be true** (`{:error,
  :system_rights}` without it). The tick must be the system's (`:stale`
  otherwise) and the check not switched on (`:system_only`: it would be put
  again). Written to the history as `via: "manual_override"`.
  """
  @spec clear_system_tick(term(), keyword()) ::
          {:ok, AssignmentCheck.t()} | {:error, reason() | Ecto.Changeset.t()}
  def clear_system_tick(check_uuid, opts) do
    if Keyword.get(opts, :system_rights?, false) == true,
      do: set_tick(check_uuid, opts, :clear_system),
      else: {:error, :system_rights}
  end

  defp set_tick(check_uuid, opts, mode) do
    assignment_uuid = Keyword.fetch!(opts, :assignment_uuid)

    with {:ok, check_uuid} <- cast_uuid(check_uuid),
         {:ok, assignment_uuid} <- cast_uuid(assignment_uuid),
         {:ok, project_uuid} <- seen_project(check_uuid) do
      tick_seen(check_uuid, assignment_uuid, project_uuid, mode, opts)
    end
  end

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  # Read with no lock: the condition, its row, the row's project — which
  # project to lock. Everything is read again under the locks.
  defp seen_project(check_uuid) do
    from(c in AssignmentCheck,
      join: a in Assignment,
      on: a.uuid == c.assignment_uuid,
      where: c.uuid == ^check_uuid,
      select: a.project_uuid
    )
    |> repo().one()
    |> case do
      nil -> {:error, :not_found}
      project_uuid -> {:ok, project_uuid}
    end
  end

  @doc false
  # The locked half of `tick/2` / `untick/2`, for the project the caller read
  # the condition's row in. Public so a test can say the row has moved since.
  @spec tick_seen(binary(), binary(), binary(), :tick | :untick | :clear_system, keyword()) ::
          {:ok, AssignmentCheck.t()} | {:error, reason() | Ecto.Changeset.t()}
  def tick_seen(check_uuid, assignment_uuid, seen_project_uuid, mode, opts) do
    repo().transaction(fn ->
      locked_tick(check_uuid, assignment_uuid, seen_project_uuid, mode, opts)
    end)
    |> case do
      {:ok, {check, changed?, meta}} ->
        if changed? do
          log_tick(mode, check, meta, opts)
          broadcast(check.assignment_uuid, meta.project_uuid)
        end

        {:ok, check}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Project, then the row, then the condition: the order of every writer of
  # the list, and of a status change.
  defp locked_tick(check_uuid, assignment_uuid, seen_project_uuid, mode, opts) do
    template? =
      repo().one(
        from(p in Project,
          where: p.uuid == ^seen_project_uuid,
          select: p.is_template,
          lock: "FOR NO KEY UPDATE"
        )
      )

    row =
      repo().one(
        from(a in Assignment, where: a.uuid == ^assignment_uuid, lock: "FOR NO KEY UPDATE")
      )

    check =
      row &&
        repo().one(
          from(c in AssignmentCheck,
            where: c.uuid == ^check_uuid and c.assignment_uuid == ^row.uuid,
            lock: "FOR NO KEY UPDATE"
          )
        )

    cond do
      is_nil(template?) or is_nil(row) or is_nil(check) -> repo().rollback(:stale)
      row.project_uuid != seen_project_uuid -> repo().rollback(:stale)
      template? -> repo().rollback(:template)
      closed?(row) -> repo().rollback(:closed)
      true -> apply_tick(mode, check, row, opts)
    end
  end

  defp apply_tick(:tick, %AssignmentCheck{checked_at: at} = check, row, _opts)
       when not is_nil(at),
       do: {check, false, meta(row)}

  defp apply_tick(:untick, %AssignmentCheck{checked_at: nil} = check, row, _opts),
    do: {check, false, meta(row)}

  defp apply_tick(:clear_system, %AssignmentCheck{checked_by_system: false}, _row, _opts),
    do: repo().rollback(:stale)

  defp apply_tick(mode, check, row, opts) do
    if may_person?(mode, check, nil),
      do: write_tick(mode, check, row, opts),
      else: repo().rollback(:system_only)
  end

  # What a person may do with a condition: where the system answers, only
  # what the system does not (the table in the module's design). A `system`
  # condition whose check is off or no longer declared is `system_or_manual`.
  defp may_person?(:clear_system, check, _state),
    do: check.mode != "manual" and CheckCatalog.state(check.check_key) in [:disabled, :undeclared]

  defp may_person?(_mode, %{mode: "manual"}, _state), do: true

  defp may_person?(mode, check, state) do
    case {mode, open_mode(check, state)} do
      {:tick, "system"} -> false
      {:untick, "system"} -> false
      {:tick, "system_or_manual"} -> true
      {:untick, "system_or_manual"} -> not check.checked_by_system
    end
  end

  @doc """
  Whether a person may press the tick of `check` (`:tick` / `:untick`) as it
  stands — the rule the write applies (`apply_tick`), for the screens to draw
  the box pressable or not. A condition of a check that is off or no longer
  declared is the person's as if `system_or_manual`. `state` is where the check
  stands when the caller has already asked the catalog (else it is asked).
  """
  @spec person_may?(:tick | :untick, map(), CheckCatalog.state() | nil) :: boolean()
  def person_may?(action, check, state \\ nil)

  def person_may?(action, %{mode: mode} = check, state) when action in [:tick, :untick] do
    mode in [nil, "manual"] or may_person?(action, check, state)
  end

  def person_may?(_action, _check, _state), do: true

  @doc """
  The text of a condition for `check_key` with `params` as the editor shows it
  before the save: the check's title with the params filled in (a param left
  out is its default). `nil` when the check is not described.
  """
  @spec preview_title(String.t() | nil, map()) :: String.t() | nil
  def preview_title(check_key, params) when is_binary(check_key) and is_map(params) do
    case CheckCatalog.describe(check_key) do
      {:ok, %{title: template, params: _declared}} ->
        template
        |> fill(Map.merge(default_params(check_key), params))
        |> String.slice(0, AssignmentCheck.title_max())

      :error ->
        nil
    end
  end

  def preview_title(_check_key, _params), do: nil

  @doc """
  The title a reader is shown: of a condition the system answers, made from
  its check and `params` in the reader's language (the stored words are in
  whoever added it's); of any other, and when the check is not declared or
  cannot say, the stored title.
  """
  @spec shown_title(map()) :: String.t() | nil
  def shown_title(%{title: stored} = check) do
    with mode when mode not in [nil, "manual"] <- Map.get(check, :mode),
         key when is_binary(key) <- Map.get(check, :check_key),
         {:ok, template} <- CheckCatalog.title_template(key) do
      template
      |> fill(Map.merge(default_params(key), Map.get(check, :params) || %{}))
      |> String.slice(0, AssignmentCheck.title_max())
    else
      _ -> stored
    end
  rescue
    _ -> stored
  catch
    _kind, _reason -> stored
  end

  @doc """
  The params a new condition of `check_key` starts with: each declared param
  at its default, or at its lowest value where it declares none.
  """
  @spec default_params(String.t()) :: map()
  def default_params(check_key) when is_binary(check_key) do
    case CheckCatalog.describe(check_key) do
      {:ok, %{params: declared}} ->
        Map.new(declared, fn d ->
          {to_string(d.key), Map.get(d, :default, Map.get(d, :min, 0))}
        end)

      :error ->
        %{}
    end
  end

  # Where the check stands may be given (a screen asked once for its list).
  defp open_mode(%{mode: "system", check_key: key}, state),
    do:
      if((state || CheckCatalog.state(key)) in [:disabled, :undeclared],
        do: "system_or_manual",
        else: "system"
      )

  defp open_mode(%{mode: mode}, _state), do: mode

  defp write_tick(mode, check, row, opts) do
    set =
      case mode do
        :tick ->
          [
            checked_at: now(),
            checked_by_uuid: Keyword.get(opts, :actor_uuid),
            checked_by_key_uuid: Keyword.get(opts, :key_uuid),
            checked_by_system: false
          ]

        _untick ->
          unset_tick_attrs()
      end

    case check
         |> Ecto.Changeset.change(Keyword.put(set, :updated_at, now()))
         |> repo().update() do
      {:ok, updated} -> {updated, true, meta(row)}
      {:error, changeset} -> repo().rollback(changeset)
    end
  end

  defp meta(%Assignment{} = row) do
    %{project_uuid: row.project_uuid, task: row |> repo().preload(:task) |> Assignment.label()}
  end

  # What a history line needs to title a system condition for its reader.
  defp check_meta(%{check_key: key} = check) when is_binary(key),
    do: %{"check_key" => key, "params" => check.params}

  defp check_meta(_check), do: %{}

  defp log_tick(mode, check, meta, opts) do
    action = if mode == :tick, do: "projects.check_ticked", else: "projects.check_unticked"
    via = if mode == :clear_system, do: "manual_override"

    Activity.log(action,
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "assignment",
      resource_uuid: check.assignment_uuid,
      tell: false,
      metadata:
        %{
          "task" => meta.task,
          "project_uuid" => meta.project_uuid,
          "check_uuid" => check.uuid,
          "phase" => check.phase,
          "title" => check.title
        }
        |> Map.merge(check_meta(check))
        |> via(via, Keyword.get(opts, :key_uuid))
    )

    :ok
  end

  defp via(meta, nil, nil), do: meta
  defp via(meta, nil, key_uuid), do: Map.merge(meta, %{"via" => "api", "api_key" => key_uuid})
  defp via(meta, via, _key_uuid), do: Map.put(meta, "via", via)

  @doc """
  Writes the history line of a `replace/3` — once, after the transaction it
  ran in has committed, and tells the pages of the project (`:assignment_updated`;
  `broadcast: false` when the caller does, as `update_assignment_form/3`
  does for its own save). `opts`: `:assignment` (the task), `:actor_uuid`.
  No changes, no line, no event.
  """
  @spec log_changes([change()], keyword()) :: :ok
  def log_changes([], _opts), do: :ok

  def log_changes(changes, opts) when is_list(changes) do
    %Assignment{} = assignment = Keyword.fetch!(opts, :assignment)

    Activity.log("projects.checks_changed",
      actor_uuid: Keyword.get(opts, :actor_uuid),
      resource_type: "assignment",
      resource_uuid: assignment.uuid,
      tell: false,
      metadata: %{
        "task" => assignment |> repo().preload(:task) |> Assignment.label(),
        "project_uuid" => assignment.project_uuid,
        "checks" => changes
      }
    )

    if Keyword.get(opts, :broadcast, true),
      do: broadcast(assignment.uuid, assignment.project_uuid)

    :ok
  end

  defp broadcast(assignment_uuid, project_uuid) do
    ProjectsPubSub.broadcast_assignment(:assignment_updated, %{
      uuid: assignment_uuid,
      project_uuid: project_uuid
    })
  end

  # ── States ──────────────────────────────────────────────────────────

  @doc """
  Whether the task is closed to its conditions: it is done, or a task above
  it is (`{:error, :closed}`). Read as it is stored now.
  """
  @spec closed?(Assignment.t()) :: boolean()
  def closed?(%Assignment{status: "done"}), do: true
  def closed?(%Assignment{parent_uuid: nil}), do: false
  def closed?(%Assignment{parent_uuid: parent}), do: ancestor_done?(parent, @max_ancestor_hops)

  @doc """
  The uuids of the rows that are closed to their conditions among `rows`
  (done, or under a done row of the same list), for a page that draws many
  rows without a read for each.
  """
  @spec closed_uuids([Assignment.t()]) :: MapSet.t(binary())
  def closed_uuids(rows) when is_list(rows) do
    by_uuid = Map.new(rows, &{&1.uuid, &1})

    for row <- rows,
        closed_in?(row, by_uuid, @max_ancestor_hops),
        into: MapSet.new(),
        do: row.uuid
  end

  defp closed_in?(_row, _by_uuid, 0), do: false
  defp closed_in?(%{status: "done"}, _by_uuid, _hops), do: true
  defp closed_in?(%{parent_uuid: nil}, _by_uuid, _hops), do: false

  defp closed_in?(%{parent_uuid: parent}, by_uuid, hops) do
    case Map.fetch(by_uuid, parent) do
      {:ok, above} -> closed_in?(above, by_uuid, hops - 1)
      :error -> false
    end
  end

  defp ancestor_done?(_uuid, 0), do: false

  defp ancestor_done?(uuid, hops) do
    case repo().one(
           from(a in Assignment, where: a.uuid == ^uuid, select: {a.status, a.parent_uuid})
         ) do
      nil -> false
      {"done", _parent} -> true
      {_status, nil} -> false
      {_status, parent} -> ancestor_done?(parent, hops - 1)
    end
  end

  # ── Copies: rows with no ticks, inside the caller's transaction ─────

  @doc """
  Copies the conditions of the task `from_uuid` onto the task `to_uuid`,
  with no ticks and nothing the system said (no mark, no hint, no question),
  but with what makes the condition the system's: its mode, check and
  params. Inside the caller's transaction; the target is a new row, so no
  state is judged.
  """
  @spec copy_rows(binary(), binary()) :: :ok
  def copy_rows(from_uuid, to_uuid) when is_binary(from_uuid) and is_binary(to_uuid) do
    repo().insert_all(
      AssignmentCheck,
      from(c in AssignmentCheck,
        where: c.assignment_uuid == ^from_uuid,
        select: %{
          assignment_uuid: type(^to_uuid, UUIDv7),
          phase: c.phase,
          title: c.title,
          position: c.position,
          mode: c.mode,
          check_key: c.check_key,
          params: c.params
        }
      )
    )

    :ok
  end

  @doc """
  Gives the task `to_uuid` the conditions of a library task (`%Task{}`, its
  `checks`) or of a list of `%{"phase", "title"}` (what a form sends), with
  no ticks. Inside the caller's transaction. `{:error, :limit | :invalid |
  :system_rights | :check_disabled}` when the list is not valid or not the
  caller's to make; the caller rolls back.

  A library task's own defaults are taken as they are (they are a copy). A
  list that is not the library's needs `:system_rights?` for what the system
  answers in it, except what the `:library` defaults (the list of the task
  the row is made from) hold: see `normalize/2`.
  """
  @spec insert_defaults(Task.t() | term(), binary(), keyword()) ::
          :ok | {:error, :limit | :invalid | :system_rights | :check_disabled}
  def insert_defaults(items, to_uuid, opts \\ [])

  def insert_defaults(%Task{checks: checks}, to_uuid, opts),
    do: insert_defaults(checks, to_uuid, Keyword.put(opts, :library, checks))

  def insert_defaults(items, to_uuid, opts) when is_binary(to_uuid) do
    with {:ok, wanted} <-
           normalize(items,
             system_rights?: Keyword.get(opts, :system_rights?, false),
             library: Keyword.get(opts, :library, [])
           ) do
      insert_rows(to_uuid, positioned(wanted), now())
    end
  end

  defp insert_rows(_assignment_uuid, [], _now), do: :ok

  defp insert_rows(assignment_uuid, rows, now) do
    repo().insert_all(
      AssignmentCheck,
      for(
        {e, position} <- rows,
        do: %{
          uuid: UUIDv7.generate(),
          assignment_uuid: assignment_uuid,
          phase: e.phase,
          title: e.title,
          position: position,
          mode: e.mode || "manual",
          check_key: e.check_key,
          params: e.params,
          inserted_at: now,
          updated_at: now
        }
      )
    )

    :ok
  end

  # ── What the system answers ─────────────────────────────────────────

  @doc """
  Writes what the application answered about conditions, under each project's
  locks; never calls the application. Call it **outside a transaction**: each
  project is its own, and what it commits is then told to the pages.

  `answers` — one per condition asked (`asked_at` is a `%DateTime{}`):

      %{check_uuid: uuid, assignment_uuid: uuid, project_uuid: uuid, asked_at: at,
        snapshot: %{mode:, check_key:, params:, phase:},
        outcome: {:ok, true} | {:ok, false, hint_code} | :no_answer}

  Anything else, and a `hint_code` that is not up to 64 characters of
  `[a-z0-9_]`, counts as `:no_answer`. `announce: true` tells the pages about
  a changed hint too (a changed tick is always told).

  A condition is skipped when it is no longer what was asked, when a later
  question took it, when its task is closed or its project is a template.
  `true` ticks it for the system (over a person's tick only in `system` mode);
  `false` takes the system's tick back (and a person's in `system` mode);
  no answer leaves the tick and notes that the application was not heard.

  Returns `{:ok, %{ticks: [assignment_uuid], hints: [assignment_uuid],
  failed: [project_uuid]}}`.
  """
  @spec apply_system([map()], keyword()) ::
          {:ok, %{ticks: [binary()], hints: [binary()], failed: [binary()]}}
  def apply_system(answers, opts \\ []) when is_list(answers) do
    answers = Enum.map(answers, &answer/1)
    checks = answers |> Enum.map(& &1.check_uuid) |> fetch_checks()

    # One project at a time: what one commits is written and told before the
    # next starts, and what one raises does not take the others with it.
    results =
      answers
      |> Enum.filter(&changes?(&1, Map.get(checks, &1.check_uuid)))
      |> Enum.group_by(& &1.project_uuid)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {project_uuid, answers} -> apply_project(project_uuid, answers, opts) end)

    {:ok,
     %{
       ticks: results |> Enum.flat_map(& &1.ticks) |> Enum.uniq(),
       hints: results |> Enum.flat_map(& &1.hints) |> Enum.uniq(),
       failed: Enum.flat_map(results, & &1.failed)
     }}
  end

  # A project's answers, written under its locks. Only the write can fail the
  # project: once it has committed it counts in `ticks`, and the history and
  # the pages' news, each guarded on its own, can only be lost, not undo it.
  defp apply_project(project_uuid, answers, opts) do
    case write_project(project_uuid, answers) do
      {:ok, done} ->
        ticks = for {kind, _, _, row} <- done, kind in [:tick, :untick], do: row
        hints = for {:hint, _, _, row} <- done, do: row

        guarded("history", fn -> log_system(done) end)
        told = ticks ++ if(Keyword.get(opts, :announce, false), do: hints, else: [])
        guarded("pages' news", fn -> tell(told) end)
        guarded("condition notice", fn -> tell_met(done) end)

        %{ticks: uuids(ticks), hints: uuids(hints), failed: []}

      :error ->
        %{ticks: [], hints: [], failed: [project_uuid]}
    end
  end

  defp write_project(project_uuid, answers) do
    case repo().transaction(fn -> locked_system(project_uuid, answers) end) do
      {:ok, done} -> {:ok, done}
      {:error, _} -> :error
    end
  rescue
    error ->
      Logger.warning(
        "[projects] system answers for project #{inspect(project_uuid)} not written: #{String.slice(Exception.message(error), 0, 300)}"
      )

      :error
  end

  defp guarded(what, fun) do
    fun.()
  rescue
    error ->
      Logger.warning(
        "[projects] system answers written, but the #{what} failed: #{String.slice(Exception.message(error), 0, 300)}"
      )

      :error
  end

  defp uuids(rows), do: rows |> Enum.map(& &1.uuid) |> Enum.uniq()

  defp tell(rows) do
    for row <- Enum.uniq_by(rows, & &1.uuid), do: broadcast(row.uuid, row.project_uuid)
    :ok
  end

  # The conditions the application had answered "no" to and now has met:
  # one notice per task, however many the answer met.
  defp tell_met(done) do
    for({:tick, check, _, row} <- done, said_no?(check), do: {row, check})
    |> Enum.group_by(&elem(&1, 0).uuid)
    |> Enum.each(fn {_, [{row, _} | _] = met} ->
      PhoenixKitProjects.Handoffs.condition_met(row, Enum.map(met, &met_map(elem(&1, 1))))
    end)
  end

  # The check as it was before the tick: asked, and not met. A question that
  # failed since the "no" counts too; only one never asked does not.
  defp said_no?(%{system_hint: hint}), do: hint != nil

  # What the notice's line needs to title the condition for its reader.
  defp met_map(check),
    do: %{
      "title" => check.title,
      "phase" => check.phase,
      "mode" => check.mode,
      "check_key" => check.check_key,
      "params" => check.params
    }

  defp answer(%{outcome: outcome} = a), do: %{a | outcome: outcome(outcome)}

  defp outcome({:ok, true}), do: true

  defp outcome({:ok, false, code}) when is_binary(code),
    do: if(valid_hint?(code), do: {false, code}, else: :no_answer)

  defp outcome(_other), do: :no_answer

  defp valid_hint?(code),
    do: String.length(code) <= AssignmentCheck.hint_max() and Regex.match?(@hint_format, code)

  defp fetch_checks([]), do: %{}

  defp fetch_checks(uuids),
    do: repo().all(from(c in AssignmentCheck, where: c.uuid in ^uuids)) |> Map.new(&{&1.uuid, &1})

  # Whether the condition still is what was asked, and not taken for a later
  # question.
  defp current?(check, %{snapshot: snapshot, asked_at: asked_at}) do
    {check.mode, check.check_key, check.params, check.phase} ==
      {snapshot.mode, snapshot.check_key, snapshot.params, snapshot.phase} and
      (is_nil(check.system_asked_at) or
         DateTime.compare(check.system_asked_at, asked_at) != :gt)
  end

  # What an answer does to a condition as it stands: nothing, a change of the
  # tick (with the hint), or a change of the hint alone. A person's tick is
  # theirs where the check was switched off since the question, as in
  # `may_person?/3`: the answer says nothing of who may tick now.
  defp plan(check, %{outcome: outcome}) do
    case {outcome, tick_state(check)} do
      {true, :open} ->
        {:tick, tick_attrs()}

      {true, :system} ->
        hint_plan(check, nil)

      {true, :person} ->
        if open_mode(check, nil) == "system", do: {:tick, tick_attrs()}, else: :skip

      {{false, code}, :system} ->
        {:untick, unset_tick_attrs() ++ [system_hint: code]}

      {{false, code}, :person} ->
        if open_mode(check, nil) == "system",
          do: {:untick, unset_tick_attrs() ++ [system_hint: code]},
          else: :skip

      {{false, code}, :open} ->
        hint_plan(check, code)

      {:no_answer, _} ->
        hint_plan(check, AssignmentCheck.host_unavailable())
    end
  end

  defp tick_state(%AssignmentCheck{checked_at: nil}), do: :open
  defp tick_state(%AssignmentCheck{checked_by_system: true}), do: :system
  defp tick_state(%AssignmentCheck{}), do: :person

  defp tick_attrs do
    [
      checked_at: now(),
      checked_by_uuid: nil,
      checked_by_key_uuid: nil,
      checked_by_system: true,
      system_hint: nil
    ]
  end

  defp hint_plan(%AssignmentCheck{system_hint: hint}, hint), do: :skip
  defp hint_plan(_check, hint), do: {:hint, [system_hint: hint]}

  # Read without a lock, to leave a project with nothing to write unlocked;
  # judged again under the locks.
  defp changes?(_a, nil), do: false
  defp changes?(a, check), do: current?(check, a) and plan(check, a) != :skip

  # Project, then the rows, then the conditions: the order of every writer.
  # Nothing is written in a template, nor in a project archived since the
  # question: its tasks are read-only.
  defp locked_system(project_uuid, answers) do
    open? =
      repo().one(
        from(p in Project,
          where: p.uuid == ^project_uuid,
          select: not p.is_template and is_nil(p.archived_at),
          lock: "FOR NO KEY UPDATE"
        )
      )

    if open? != true do
      []
    else
      row_uuids = answers |> Enum.map(& &1.assignment_uuid) |> Enum.uniq() |> Enum.sort()

      rows =
        from(a in Assignment,
          where:
            a.uuid in ^row_uuids and a.project_uuid == ^project_uuid and
              is_nil(a.child_project_uuid),
          order_by: a.uuid,
          lock: "FOR NO KEY UPDATE"
        )
        |> repo().all()
        |> Map.new(&{&1.uuid, &1})

      checks =
        from(c in AssignmentCheck,
          where: c.uuid in ^Enum.map(answers, & &1.check_uuid),
          order_by: c.uuid,
          lock: "FOR NO KEY UPDATE"
        )
        |> repo().all()
        |> Map.new(&{&1.uuid, &1})

      for a <- answers,
          check = Map.get(checks, a.check_uuid),
          row = Map.get(rows, check && check.assignment_uuid),
          check.assignment_uuid == a.assignment_uuid,
          current?(check, a),
          not closed?(row),
          result = write_answer(a, check, row),
          do: result
    end
  end

  defp write_answer(a, check, row) do
    case plan(check, a) do
      :skip ->
        nil

      {kind, set} ->
        updated =
          repo().update!(Ecto.Changeset.change(check, Keyword.put(set, :updated_at, now())))

        {kind, check, updated, row}
    end
  end

  @doc """
  The uuids among `rows` that are closed to their conditions — done, or under
  a done row — with the rows above them read level by level (a row's parent
  need not be in the list).
  """
  @spec closed_among([Assignment.t()]) :: MapSet.t(binary())
  def closed_among(rows) when is_list(rows), do: rows |> with_ancestors() |> closed_uuids()

  defp with_ancestors(rows),
    do: load_ancestors(Map.new(rows, &{&1.uuid, &1}), rows, @max_ancestor_hops)

  defp load_ancestors(known, _frontier, 0), do: Map.values(known)

  defp load_ancestors(known, frontier, hops) do
    missing =
      frontier
      |> Enum.map(& &1.parent_uuid)
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(known, &1)))
      |> Enum.uniq()

    if missing == [] do
      Map.values(known)
    else
      parents = repo().all(from(a in Assignment, where: a.uuid in ^missing))
      load_ancestors(Map.merge(known, Map.new(parents, &{&1.uuid, &1})), parents, hops - 1)
    end
  end

  defp log_system(done) do
    ticked = for {kind, _, _, _} = d <- done, kind in [:tick, :untick], do: d

    rows =
      ticked
      |> Enum.map(&elem(&1, 3))
      |> Enum.uniq_by(& &1.uuid)
      |> repo().preload(:task)
      |> Map.new(&{&1.uuid, &1})

    for {kind, check, updated, row} <- ticked do
      Activity.log(
        if(kind == :tick, do: "projects.check_ticked", else: "projects.check_unticked"),
        actor_uuid: nil,
        resource_type: "assignment",
        resource_uuid: updated.assignment_uuid,
        tell: false,
        metadata:
          %{
            "task" => Assignment.label(Map.fetch!(rows, row.uuid)),
            "project_uuid" => row.project_uuid,
            "check_uuid" => check.uuid,
            "phase" => check.phase,
            "title" => check.title,
            "via" => "system"
          }
          |> Map.merge(check_meta(check))
      )
    end

    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
