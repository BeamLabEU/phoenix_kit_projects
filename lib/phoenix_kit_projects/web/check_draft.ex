defmodule PhoenixKitProjects.Web.CheckDraft do
  @moduledoc """
  The list of conditions a form holds while it is open: what the task has,
  what was added, taken away or moved since, and nothing written until the
  form is saved (a tick is the one thing that is written at once).

  An entry is `%{key, uuid, phase, title, checked_at, checked_by_uuid,
  checked_by_key_uuid}`: `uuid` is the stored condition's (nil for a new one),
  `key` names the entry in the form (the uuid, or `"n<number>"`), the three
  `checked_*` fields are what the stored one shows, `stored_phase` the list it
  is stored in (nil for a new one): while `phase` differs, the form holds a
  move that is not saved, and a tick would land on the stored condition;
  `stored_tick` is the tick the stored one has, shown again when the entry is
  moved back.

  The functions are pure; the forms keep the list in the `:check_draft`
  assign and answer the events through `handle/3`, so the assignment form and
  the library task's form edit conditions the same way.
  """

  alias PhoenixKitProjects.Checks
  alias PhoenixKitProjects.Schemas.AssignmentCheck

  @type entry :: %{
          key: String.t(),
          uuid: binary() | nil,
          stored_phase: String.t() | nil,
          stored_tick: {DateTime.t() | nil, binary() | nil, binary() | nil} | nil,
          phase: String.t(),
          title: String.t(),
          checked_at: DateTime.t() | nil,
          checked_by_uuid: binary() | nil,
          checked_by_key_uuid: binary() | nil
        }

  @doc "The entries of a task's stored conditions."
  @spec from_checks([AssignmentCheck.t()]) :: [entry()]
  def from_checks(checks) do
    for c <- checks do
      %{
        key: c.uuid,
        uuid: c.uuid,
        stored_phase: c.phase,
        stored_tick: {c.checked_at, c.checked_by_uuid, c.checked_by_key_uuid},
        phase: c.phase,
        title: c.title,
        checked_at: c.checked_at,
        checked_by_uuid: c.checked_by_uuid,
        checked_by_key_uuid: c.checked_by_key_uuid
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
      new_entry(d["phase"] || d[:phase], d["title"] || d[:title], "d#{n}")
    end
  end

  def from_defaults(_defaults), do: []

  @doc "The uuids of the stored conditions among `entries`: what the form saw."
  @spec known([entry()]) :: [binary()]
  def known(entries), do: for(%{uuid: uuid} <- entries, is_binary(uuid), do: uuid)

  @doc "The list as `Checks.replace/3` and the saves take it, `start` before `finish`."
  @spec items([entry()]) :: [%{String.t() => String.t()}]
  def items(entries) do
    for phase <- AssignmentCheck.phases(), e <- entries, e.phase == phase do
      base = %{"phase" => e.phase, "title" => e.title}
      if e.uuid, do: Map.put(base, "uuid", e.uuid), else: base
    end
  end

  @doc "The entries of one phase, in the order shown."
  @spec in_phase([entry()], String.t()) :: [entry()]
  def in_phase(entries, phase), do: Enum.filter(entries, &(&1.phase == phase))

  @doc "Whether the entry is a stored condition in the list it is stored in: the one a tick may be put on."
  @spec tickable?(entry()) :: boolean()
  def tickable?(%{uuid: uuid, phase: phase, stored_phase: phase}) when is_binary(uuid), do: true
  def tickable?(_entry), do: false

  @doc "Merges what the form shows for a stored condition's tick (after a tick written at once)."
  @spec put_tick([entry()], AssignmentCheck.t()) :: [entry()]
  def put_tick(entries, %AssignmentCheck{} = c) do
    Enum.map(entries, fn
      %{uuid: uuid} = e when uuid == c.uuid ->
        %{
          e
          | checked_at: c.checked_at,
            checked_by_uuid: c.checked_by_uuid,
            checked_by_key_uuid: c.checked_by_key_uuid,
            stored_tick: {c.checked_at, c.checked_by_uuid, c.checked_by_key_uuid}
        }

      e ->
        e
    end)
  end

  @doc """
  Answers a form's condition event: `{:ok, entries}` or `{:error, message}`.

    * `"check_add"` — `%{"phase", "title"}`: at the end of the phase; a blank
      text is nothing to add.
    * `"check_titles"` — `%{"titles" => %{key => text}}`: what the boxes hold.
    * `"check_remove"` — `%{"key"}`.
    * `"check_move"` — `%{"key", "to"}`: `"up"` / `"down"` in its phase, or
      `"start"` / `"finish"` — the other list (a stored one loses its tick
      when it is saved there).
  """
  @spec handle(String.t(), map(), [entry()]) :: {:ok, [entry()]} | {:error, String.t()}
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
         {:ok, title} when is_binary(title) -> %{e | title: title}
         _ -> e
       end
     end)}
  end

  def handle("check_remove", %{"key" => key}, entries),
    do: {:ok, Enum.reject(entries, &(&1.key == key))}

  def handle("check_move", %{"key" => key, "to" => to}, entries) when to in ~w(up down),
    do: {:ok, shift(entries, key, if(to == "up", do: -1, else: 1))}

  def handle("check_move", %{"key" => key, "to" => phase}, entries)
      when phase in ["start", "finish"] do
    case Enum.find(entries, &(&1.key == key)) do
      %{phase: ^phase} ->
        {:ok, entries}

      %{} = e ->
        {:ok, Enum.reject(entries, &(&1.key == key)) ++ [moved(e, phase)]}

      nil ->
        {:ok, entries}
    end
  end

  def handle(_event, _params, entries), do: {:ok, entries}

  # A condition in the other list is a different confirmation: it comes
  # unticked, as the store will have it — and with its tick again when it is
  # moved back to the list it is stored in.
  defp moved(%{stored_phase: phase, stored_tick: {at, by, key}} = e, phase),
    do: %{e | phase: phase, checked_at: at, checked_by_uuid: by, checked_by_key_uuid: key}

  defp moved(e, phase),
    do: %{e | phase: phase, checked_at: nil, checked_by_uuid: nil, checked_by_key_uuid: nil}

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
      stored_phase: nil,
      stored_tick: nil,
      phase: phase,
      title: title,
      checked_at: nil,
      checked_by_uuid: nil,
      checked_by_key_uuid: nil
    }
  end

  defp next_key(entries) do
    n = entries |> Enum.count(&is_nil(&1.uuid)) |> Kernel.+(1)
    taken = MapSet.new(entries, & &1.key)
    Stream.iterate(n, &(&1 + 1)) |> Enum.find_value(&("n#{&1}" not in taken && "n#{&1}"))
  end
end
