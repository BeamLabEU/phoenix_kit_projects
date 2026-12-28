defmodule PhoenixKitProjects.Web.CheckDraft do
  @moduledoc """
  The list of conditions a form holds while it is open: what the task has,
  what was added, taken away or reordered since, and nothing written until the
  form is saved.

  An entry is `%{key, uuid, phase, title, checked_at, checked_by_uuid,
  checked_by_key_uuid}`: `uuid` is the stored condition's (nil for a new one),
  `key` names the entry in the form (the uuid, or `"n<number>"`), the three
  `checked_*` fields are what the stored one shows.

  What the system answers (V33) rides on the entry: `mode`, `check_key`,
  `params` (what the form holds), `stored_mode` (the mode it was opened
  with, nil for a new one), `checked_by_system` and `system_hint` (what the
  stored one shows). The three events that change them — `"check_mode"`,
  `"check_pick"`, `"check_param"` — are a right of their own: the form that
  takes them asks `Authz.settings?/1` first, and the write asks again
  (`Checks`), so a forged event changes the held list at most.

  The functions are pure; the forms keep the list in the `:check_draft`
  assign and answer the events through `handle/3`, so the assignment form and
  the library task's form edit conditions the same way.
  """

  alias PhoenixKitProjects.{CheckCatalog, Checks}
  alias PhoenixKitProjects.Schemas.AssignmentCheck

  @system_events ~w(check_add_system check_mode check_pick check_param)

  @type entry :: %{
          optional(:manual_title) => String.t(),
          key: String.t(),
          uuid: binary() | nil,
          phase: String.t(),
          title: String.t(),
          checked_at: DateTime.t() | nil,
          checked_by_uuid: binary() | nil,
          checked_by_key_uuid: binary() | nil,
          mode: String.t(),
          stored_mode: String.t() | nil,
          check_key: String.t() | nil,
          params: map(),
          checked_by_system: boolean(),
          system_hint: String.t() | nil
        }

  @doc """
  The checks a person may pick for a condition: the ones the site has switched
  on, `[%{key, name}]` by name.
  """
  @spec pickable() :: [%{key: String.t(), name: String.t()}]
  def pickable do
    on = MapSet.new(CheckCatalog.enabled_keys())
    for c <- CheckCatalog.list(), c.key in on, do: %{key: c.key, name: c.name}
  end

  @doc "The entries of a task's stored conditions."
  @spec from_checks([AssignmentCheck.t()]) :: [entry()]
  def from_checks(checks) do
    for c <- checks do
      %{
        key: c.uuid,
        uuid: c.uuid,
        phase: c.phase,
        title: c.title,
        checked_at: c.checked_at,
        checked_by_uuid: c.checked_by_uuid,
        checked_by_key_uuid: c.checked_by_key_uuid,
        mode: c.mode,
        stored_mode: c.mode,
        check_key: c.check_key,
        params: c.params,
        checked_by_system: c.checked_by_system,
        system_hint: c.system_hint
      }
    end
  end

  @doc """
  The entries of a library task's defaults (a list of `%{"phase", "title"}`
  maps): all new, none ticked.
  """
  @spec from_defaults(term()) :: [entry()]
  def from_defaults(defaults) when is_list(defaults) do
    for {%{} = d, n} <- Enum.with_index(defaults) do
      "d#{n}"
      |> then(&new_entry(d["phase"] || d[:phase], d["title"] || d[:title], &1))
      |> Map.merge(%{
        mode: d["mode"] || d[:mode] || "manual",
        check_key: d["check_key"] || d[:check_key],
        params: d["params"] || d[:params] || %{}
      })
    end
  end

  def from_defaults(_defaults), do: []

  @doc "The uuids of the stored conditions among `entries`: what the form saw."
  @spec known([entry()]) :: [binary()]
  def known(entries), do: for(%{uuid: uuid} <- entries, is_binary(uuid), do: uuid)

  @doc "The list as `Checks.replace/3` and the saves take it, `start` before `finish`."
  @spec items([entry()]) :: [%{String.t() => term()}]
  def items(entries) do
    for phase <- AssignmentCheck.phases(), e <- entries, e.phase == phase do
      %{"phase" => e.phase, "title" => e.title}
      |> put_uuid(e)
      |> put_system(e)
    end
  end

  defp put_uuid(item, %{uuid: uuid}) when is_binary(uuid), do: Map.put(item, "uuid", uuid)
  defp put_uuid(item, _entry), do: item

  # What the system answers goes with the item when the condition is or was
  # that: a manual one stays the two-key map it always was, and a stored one
  # moved to manual says so (it would otherwise be "not told": left as it is).
  defp put_system(item, %{mode: mode, stored_mode: stored} = e)
       when mode != "manual" or stored not in [nil, "manual"] do
    Map.merge(item, %{"mode" => mode, "check_key" => e.check_key, "params" => e.params})
  end

  defp put_system(item, _entry), do: item

  @doc "The entries of one phase, in the order shown."
  @spec in_phase([entry()], String.t()) :: [entry()]
  def in_phase(entries, phase), do: Enum.filter(entries, &(&1.phase == phase))

  @doc """
  Answers a form's condition event: `{:ok, entries}` or `{:error, message}`.

    * `"check_add"` — `%{"phase", "title"}`: at the end of the phase; a blank
      text is nothing to add.
    * `"check_titles"` — `%{"titles" => %{key => text}}`: what the boxes hold.
    * `"check_remove"` — `%{"key"}`.
    * `"check_move"` — `%{"key", "to"}`: `"up"` / `"down"` in its phase.

  An event that says what the list has already answers the very same entries,
  so a form can tell that nothing changed.
  """
  @spec handle(String.t(), map(), [entry()]) :: {:ok, [entry()]} | {:error, String.t()}
  def handle(event, params, entries)

  def handle("check_add", %{"phase" => phase} = params, entries) do
    title = Map.get(params, "title", "")

    cond do
      not is_binary(title) or phase not in AssignmentCheck.phases() -> {:ok, entries}
      String.trim(title) == "" -> {:ok, entries}
      length(entries) >= Checks.limit() -> {:error, Checks.error_message(:limit)}
      true -> {:ok, entries ++ [new_entry(phase, String.trim(title), next_key(entries))]}
    end
  end

  def handle("check_titles", %{"titles" => %{} = titles}, entries) do
    {:ok,
     Enum.map(entries, fn e ->
       case Map.fetch(titles, e.key) do
         # The text of a condition the system answers is built from its check.
         {:ok, title} when is_binary(title) and e.mode == "manual" -> %{e | title: title}
         _ -> e
       end
     end)}
  end

  def handle("check_remove", %{"key" => key}, entries),
    do: {:ok, Enum.reject(entries, &(&1.key == key))}

  def handle("check_move", %{"key" => key, "to" => to}, entries) when to in ~w(up down),
    do: {:ok, shift(entries, key, if(to == "up", do: -1, else: 1))}

  # A new condition the system answers (the editor's "+ Add a system check"):
  # at the end of the phase, the check's own text and default params, the mode
  # that leaves the answer to the system. Whether the check is one to pick is
  # the write's to judge (`Checks`: switched on, declared).
  def handle("check_add_system", %{"phase" => phase, "check_key" => check_key}, entries)
      when is_binary(check_key) do
    cond do
      phase not in AssignmentCheck.phases() or String.trim(check_key) == "" ->
        {:ok, entries}

      length(entries) >= Checks.limit() ->
        {:error, Checks.error_message(:limit)}

      true ->
        entry =
          phase
          |> new_entry("", next_key(entries))
          |> Map.merge(%{mode: "system", check_key: String.trim(check_key), params: %{}})
          |> with_defaults()

        {:ok, entries ++ [entry]}
    end
  end

  def handle("check_mode", %{"key" => key, "mode" => mode}, entries)
      when mode in ["manual", "system", "system_or_manual"] do
    {:ok, update(entries, key, &put_mode(&1, mode))}
  end

  def handle("check_pick", %{"key" => key, "check_key" => check_key}, entries)
      when is_binary(check_key) do
    check_key = String.trim(check_key)

    {:ok,
     update(entries, key, fn e ->
       # The check it has already: its params stay as they are.
       if e.mode == "manual" or e.check_key == check_key,
         do: e,
         else: with_defaults(%{e | check_key: check_key, params: %{}})
     end)}
  end

  def handle("check_param", %{"key" => key, "param" => param, "value" => value}, entries)
      when is_binary(param) and is_binary(value) do
    {:ok,
     update(entries, key, fn e ->
       if e.mode == "manual" or same_value?(e.params[param], value),
         do: e,
         else: retitle(%{e | params: Map.put(e.params, param, value)})
     end)}
  end

  def handle(_event, _params, entries), do: {:ok, entries}

  @doc """
  `handle/3` for a person who may or may not change what the system answers:
  without the right the events that make or change one (`check_add_system`,
  `check_mode`, `check_pick`, `check_param`) are refused, and a condition the
  system answers is not removed or moved (`{:error, :system_rights}`), as the
  save would refuse it anyway.
  """
  @spec handle(String.t(), map(), [entry()], boolean()) ::
          {:ok, [entry()]} | {:error, String.t() | :system_rights}
  def handle(event, _params, _entries, false) when event in @system_events,
    do: {:error, :system_rights}

  def handle(event, %{"key" => key} = params, entries, false)
      when event in ["check_remove", "check_move"] do
    case Enum.find(entries, &(&1.key == key)) do
      %{mode: mode} when mode != "manual" -> {:error, :system_rights}
      _ -> handle(event, params, entries)
    end
  end

  def handle(event, params, entries, _rights?), do: handle(event, params, entries)

  # A stored number and the text its box sends.
  defp same_value?(held, value) when is_integer(held), do: Integer.to_string(held) == value
  defp same_value?(held, value), do: held == value

  defp update(entries, key, fun),
    do: Enum.map(entries, fn e -> if e.key == key, do: fun.(e), else: e end)

  # A condition made manual has no check (its text stays, to be edited); made
  # the system's it keeps the check it had, or takes the first one switched on
  # (the save drops the tick of a condition whose mode changes).
  # The text typed for a manual condition is kept while it is the system's, and
  # comes back when it is made manual again.
  defp put_mode(%{mode: "manual"} = e, "manual"), do: e

  defp put_mode(e, "manual") do
    {typed, e} = Map.pop(e, :manual_title)
    %{e | mode: "manual", check_key: nil, params: %{}, title: typed || e.title}
  end

  defp put_mode(%{check_key: nil} = e, mode) do
    case pickable() do
      [%{key: key} | _] ->
        with_defaults(%{
          Map.put(e, :manual_title, e.title)
          | mode: mode,
            check_key: key,
            params: %{}
        })

      [] ->
        %{e | mode: mode}
    end
  end

  defp put_mode(e, mode), do: %{e | mode: mode}

  # The check's params at their defaults, and the text as they make it.
  defp with_defaults(%{check_key: key} = e) do
    retitle(%{e | params: Map.merge(Checks.default_params(key), e.params)})
  end

  # The text a condition of a check shows is the check's, with its params: shown
  # as assembled while the form is open, made again by the save.
  defp retitle(%{check_key: key, params: params} = e) do
    case Checks.preview_title(key, params) do
      nil -> if e.title in [nil, ""], do: %{e | title: key}, else: e
      title -> %{e | title: title}
    end
  end

  # One place up or down among the entries of its own phase.
  defp shift(entries, key, step) do
    case Enum.find(entries, &(&1.key == key)) do
      nil ->
        entries

      %{phase: phase} ->
        same = Enum.filter(entries, &(&1.phase == phase))
        from = Enum.find_index(same, &(&1.key == key))
        to = from + step

        if to < 0 or to >= length(same) do
          entries
        else
          swapped =
            same
            |> List.replace_at(from, Enum.at(same, to))
            |> List.replace_at(to, Enum.at(same, from))

          {merged, _} = Enum.map_reduce(entries, swapped, &put_back(&1, &2, phase))
          merged
        end
    end
  end

  defp put_back(%{phase: phase}, [next | rest], phase), do: {next, rest}
  defp put_back(e, rest, _phase), do: {e, rest}

  defp new_entry(phase, title, key) do
    %{
      key: key,
      uuid: nil,
      phase: phase,
      title: title,
      checked_at: nil,
      checked_by_uuid: nil,
      checked_by_key_uuid: nil,
      mode: "manual",
      stored_mode: nil,
      check_key: nil,
      params: %{},
      checked_by_system: false,
      system_hint: nil
    }
  end

  defp next_key(entries) do
    n = entries |> Enum.count(&is_nil(&1.uuid)) |> Kernel.+(1)
    taken = MapSet.new(entries, & &1.key)
    Stream.iterate(n, &(&1 + 1)) |> Enum.find_value(&("n#{&1}" not in taken && "n#{&1}"))
  end
end
