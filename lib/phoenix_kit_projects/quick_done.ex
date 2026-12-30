defmodule PhoenixKitProjects.QuickDone do
  @moduledoc """
  Holds a Done for a few seconds before it is written, so it can be taken
  back (the `quick_done` flag).

  A page that would have asked in the Done dialog calls `hold/3` instead and
  shows "Done · Undo". Nothing is written and nobody is told until the time is
  up; `undo/2` drops it as if it had never been pressed. Then the write runs
  here, whether the page that asked is still open or not: it is one process of
  the application, not the page, that holds it, so a closed tab or a lost
  connection loses nothing. There is no second path that writes.

  What is written is the caller's (`write`, a module, function and
  arguments): it is run in a process of its own and must judge the step again,
  since rights, conditions and the status may have changed meanwhile. Its
  answer is announced on `PubSub.topic_done/1` of the person who pressed, for
  the pages of theirs that show the task:

      {:projects, :quick_done, %{uuid: task, event: :held | :undone}}
      {:projects, :quick_done, %{uuid: task, event: :written, outcome: term}}

  The outcome is what `write` returned, or `:failed` when it crashed.

  A task is held once: a second press, by the same person or another, changes
  nothing (`{:held_by, user_uuid}`).

  What is held lives in memory only. An application that stops in order, as for
  an update, has it written first, whatever is left of the seconds. One that is
  killed, or a crash here, loses it: the task stays open, the person sees it
  open and presses again (a crash is logged with how many were lost). On several
  nodes each holds its own; two people pressing on two nodes are told apart by
  the write, which finds the task done.
  """

  # The time the supervisor gives it to write what is held when it stops.
  @shutdown 10_000

  use GenServer, shutdown: @shutdown

  require Logger

  alias PhoenixKitProjects.PubSub

  @window 6_000
  @writers PhoenixKitProjects.DoneSupervisor

  @type write :: {module(), atom(), [term()]}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Whether a Done can be held: false in an application started without this module's `children/0`."
  @spec running?() :: boolean()
  def running?, do: is_pid(Process.whereis(__MODULE__))

  @doc """
  Holds the Done of task `uuid` pressed by `user_uuid`; `write` runs when the
  time is up. `:unavailable` when there is nothing here to hold it: the caller
  asks in its dialog, as without the flag.
  """
  @spec hold(binary(), binary(), write()) :: :held | {:held_by, binary()} | :unavailable
  def hold(uuid, user_uuid, {_m, _f, _a} = write) when is_binary(uuid) and is_binary(user_uuid),
    do: call({:hold, uuid, user_uuid, write}, :unavailable)

  @doc "Drops the held Done of `uuid`; only for the person who pressed, and only before it is being written."
  @spec undo(binary(), binary()) :: :ok | :too_late
  def undo(uuid, user_uuid), do: call({:undo, uuid, user_uuid}, :too_late)

  @doc "The tasks whose Done by `user_uuid` is held now."
  @spec held_for(binary() | nil) :: MapSet.t(binary())
  def held_for(user_uuid) when is_binary(user_uuid),
    do: call({:held_for, user_uuid}, MapSet.new())

  def held_for(_user_uuid), do: MapSet.new()

  @doc """
  Monitors what holds `held`: its `:DOWN` means they are gone, written by nobody
  and announced by nobody. `nil` when there is nothing to watch over.
  """
  @spec watch(MapSet.t(binary())) :: reference() | nil
  def watch(held), do: if(MapSet.size(held) > 0, do: Process.monitor(__MODULE__))

  @doc false
  # For the tests: writes what is held for `uuid` now, and returns when it is written.
  def write_now(uuid), do: GenServer.call(__MODULE__, {:write_now, uuid}, 30_000)

  @doc false
  # For the tests: forgets everything held.
  def reset, do: GenServer.call(__MODULE__, :reset)

  defp call(message, fallback) do
    if running?(), do: GenServer.call(__MODULE__, message), else: fallback
  catch
    :exit, _ -> fallback
  end

  # ── Server ──────────────────────────────────────────────────────────

  @impl true
  def init(_) do
    # For `terminate/2` to be called when the application stops.
    Process.flag(:trap_exit, true)
    {:ok, %{}}
  end

  # Each entry: who pressed, what to write, the timer's token, the task that
  # writes (nil while it is only held) and who waits for it (`write_now/1`).
  @impl true
  def handle_call({:hold, uuid, user_uuid, write}, _from, held) do
    case held do
      %{^uuid => %{user_uuid: by}} ->
        {:reply, {:held_by, by}, held}

      _ ->
        token = make_ref()
        timer = Process.send_after(self(), {:due, uuid, token}, window())

        entry = %{
          user_uuid: user_uuid,
          write: write,
          token: token,
          timer: timer,
          task: nil,
          waiting: []
        }

        announce(user_uuid, %{uuid: uuid, event: :held})
        {:reply, :held, Map.put(held, uuid, entry)}
    end
  end

  def handle_call({:undo, uuid, user_uuid}, _from, held) do
    case held do
      %{^uuid => %{user_uuid: ^user_uuid, task: nil} = entry} ->
        Process.cancel_timer(entry.timer)
        announce(user_uuid, %{uuid: uuid, event: :undone})
        {:reply, :ok, Map.delete(held, uuid)}

      _ ->
        {:reply, :too_late, held}
    end
  end

  def handle_call({:held_for, user_uuid}, _from, held) do
    {:reply, for({uuid, %{user_uuid: ^user_uuid}} <- held, into: MapSet.new(), do: uuid), held}
  end

  def handle_call({:write_now, uuid}, from, held) do
    case held do
      %{^uuid => entry} ->
        entry = start_write(%{entry | waiting: [from | entry.waiting]})
        {:noreply, Map.put(held, uuid, entry)}

      _ ->
        {:reply, :not_held, held}
    end
  end

  def handle_call(:reset, _from, held) do
    Enum.each(held, fn {_uuid, entry} -> Process.cancel_timer(entry.timer) end)
    {:reply, :ok, %{}}
  end

  # The token: a timer that fired just as its Done was taken back must not
  # write the next one early.
  @impl true
  def handle_info({:due, uuid, token}, held) do
    case held do
      %{^uuid => %{token: ^token} = entry} -> {:noreply, Map.put(held, uuid, start_write(entry))}
      _ -> {:noreply, held}
    end
  end

  def handle_info({ref, outcome}, held) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(held, ref, outcome)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, held) do
    Logger.warning("[Projects.QuickDone] writing a held Done failed: #{inspect(reason)}")
    {:noreply, finish(held, ref, :failed)}
  end

  def handle_info(_message, held), do: {:noreply, held}

  @impl true
  def terminate(reason, held) when reason in [:normal, :shutdown], do: write_all(held)
  def terminate({:shutdown, _}, held), do: write_all(held)

  # After a crash what is in memory is not trusted.
  def terminate(_crash, held) do
    case Enum.count(held, fn {_uuid, entry} -> is_nil(entry.task) end) do
      0 ->
        :ok

      n ->
        Logger.warning("[Projects.QuickDone] crashed: #{n} held Done lost, the tasks stay open")
    end
  end

  # What runs the writes is started before this process and stops after it
  # (`PhoenixKitProjects.children/0`). A second is left to say how it went.
  defp write_all(held) do
    held = Map.new(held, fn {uuid, entry} -> {uuid, start_write(entry)} end)
    tasks = for {_uuid, %{task: %Task{} = task}} <- held, do: task

    outcomes =
      for {task, result} <- Task.yield_many(tasks, @shutdown - 1_000), into: %{} do
        case result do
          {:ok, outcome} -> {task.ref, outcome}
          _ -> {task.ref, :failed}
        end
      end

    Enum.reduce(held, held, fn {uuid, %{task: %{ref: ref}}}, left ->
      outcome = Map.get(outcomes, ref, :failed)

      if outcome == :failed,
        do: Logger.warning("[Projects.QuickDone] writing a held Done failed: task #{uuid}")

      finish(left, ref, outcome)
    end)
  end

  defp start_write(%{task: nil, write: {m, f, a}} = entry) do
    Process.cancel_timer(entry.timer)
    # In a process of its own: a slow write holds up no other Done, and one
    # that crashes takes none with it.
    %{entry | task: Task.Supervisor.async_nolink(@writers, m, f, a)}
  catch
    # No one to run it, as while the task supervisor restarts: this Done fails,
    # by the same way back, and the others stay held.
    :exit, _call ->
      Logger.warning("[Projects.QuickDone] writing a held Done failed: its task did not start")
      ref = make_ref()
      send(self(), {ref, :failed})
      %{entry | task: %{ref: ref}}
  end

  defp start_write(entry), do: entry

  defp finish(held, ref, outcome) do
    case Enum.find(held, fn {_uuid, entry} -> match?(%{task: %{ref: ^ref}}, entry) end) do
      {uuid, entry} ->
        log_unwritten(uuid, outcome)
        announce(entry.user_uuid, %{uuid: uuid, event: :written, outcome: outcome})
        Enum.each(entry.waiting, &GenServer.reply(&1, {:ok, outcome}))
        Map.delete(held, uuid)

      nil ->
        held
    end
  end

  # The person may have no page open to be told. No text of the refusal here: it
  # can name people and tasks.
  defp log_unwritten(uuid, {:refused, _message}), do: log_unwritten(uuid, :refused)

  defp log_unwritten(uuid, why) when why in [:refused, :changed],
    do: Logger.warning("[Projects.QuickDone] the held Done of task #{uuid} not written: #{why}")

  defp log_unwritten(_uuid, _outcome), do: :ok

  defp announce(user_uuid, payload), do: PubSub.broadcast_done(user_uuid, payload)

  @doc "How long a Done is held before it is written, in milliseconds."
  @spec window_ms() :: pos_integer()
  def window_ms, do: window()

  # Configurable for the tests, which do not wait six seconds.
  defp window, do: Application.get_env(:phoenix_kit_projects, :quick_done_window_ms, @window)
end
