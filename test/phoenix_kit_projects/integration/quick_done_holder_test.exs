defmodule PhoenixKitProjects.Integration.QuickDoneHolderTest do
  @moduledoc """
  `QuickDone` by itself: what it holds, for whom, and what it says when the
  write is over or has crashed. The page's side is `Web.QuickDoneTest`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitProjects.{PubSub, QuickDone}

  setup do
    :ok = QuickDone.reset()
    on_exit(&QuickDone.reset/0)
    [me, other, task] = for _ <- 1..3, do: Ecto.UUID.generate()
    PubSub.subscribe(PubSub.topic_done(me))
    %{me: me, other: other, task: task}
  end

  # The write: tells the test, and answers.
  def write(test, answer) do
    send(test, :wrote)
    answer
  end

  def crash, do: raise("boom")

  defp write_of(answer), do: {__MODULE__, :write, [self(), answer]}

  test "holds, writes once and says what the write answered", %{me: me, task: task} do
    assert :held = QuickDone.hold(task, me, write_of(:fine))
    assert_receive {:projects, :quick_done, %{uuid: ^task, event: :held}}
    assert QuickDone.held_for(me) == MapSet.new([task])
    refute_received :wrote

    assert {:ok, :fine} = QuickDone.write_now(task)
    assert_receive :wrote
    assert_receive {:projects, :quick_done, %{uuid: ^task, event: :written, outcome: :fine}}
    assert QuickDone.held_for(me) == MapSet.new()
    assert :not_held = QuickDone.write_now(task)
    refute_received :wrote
  end

  test "a second press changes nothing, whoever presses", ctx do
    assert :held = QuickDone.hold(ctx.task, ctx.me, write_of(:first))
    assert {:held_by, by} = QuickDone.hold(ctx.task, ctx.me, write_of(:second))
    assert {:held_by, ^by} = QuickDone.hold(ctx.task, ctx.other, write_of(:third))
    assert by == ctx.me
    assert QuickDone.held_for(ctx.other) == MapSet.new()
    assert {:ok, :first} = QuickDone.write_now(ctx.task)
  end

  test "only the person who pressed takes it back", ctx do
    assert :held = QuickDone.hold(ctx.task, ctx.me, write_of(:fine))
    assert :too_late = QuickDone.undo(ctx.task, ctx.other)
    assert :ok = QuickDone.undo(ctx.task, ctx.me)
    assert_receive {:projects, :quick_done, %{event: :undone}}
    assert :too_late = QuickDone.undo(ctx.task, ctx.me)
    assert :not_held = QuickDone.write_now(ctx.task)
    refute_received :wrote
  end

  test "the timer of a Done taken back does not write the next one early", ctx do
    assert :held = QuickDone.hold(ctx.task, ctx.me, write_of(:first))
    old = :sys.get_state(QuickDone)[ctx.task].token
    assert :ok = QuickDone.undo(ctx.task, ctx.me)
    assert :held = QuickDone.hold(ctx.task, ctx.me, write_of(:second))

    send(QuickDone, {:due, ctx.task, old})
    _ = :sys.get_state(QuickDone)
    refute_received :wrote
    assert QuickDone.held_for(ctx.me) == MapSet.new([ctx.task])
  end

  test "with nothing to write it the Done fails alone, and the rest stay held", ctx do
    another = Ecto.UUID.generate()
    assert :held = QuickDone.hold(ctx.task, ctx.me, write_of(:lost))
    assert :held = QuickDone.hold(another, ctx.me, write_of(:fine))
    holder = Process.whereis(QuickDone)

    log =
      capture_log(fn ->
        without_writers(fn ->
          assert {:ok, :failed} = QuickDone.write_now(ctx.task)
        end)
      end)

    assert log =~ "writing a held Done failed"
    assert_receive {:projects, :quick_done, %{event: :written, outcome: :failed}}
    assert Process.whereis(QuickDone) == holder
    assert {:ok, :fine} = QuickDone.write_now(another)
  end

  # The name taken away, as while the task supervisor restarts.
  defp without_writers(fun) do
    name = PhoenixKitProjects.DoneSupervisor
    pid = Process.whereis(name)
    Process.unregister(name)

    try do
      fun.()
    after
      Process.register(pid, name)
    end
  end

  test "a write that crashes is said, and takes no other Done with it", ctx do
    another = Ecto.UUID.generate()
    assert :held = QuickDone.hold(ctx.task, ctx.me, {__MODULE__, :crash, []})
    assert :held = QuickDone.hold(another, ctx.me, write_of(:fine))

    log = capture_log(fn -> assert {:ok, :failed} = QuickDone.write_now(ctx.task) end)
    assert log =~ "writing a held Done failed"
    assert_receive {:projects, :quick_done, %{event: :written, outcome: :failed}}
    assert {:ok, :fine} = QuickDone.write_now(another)
  end

  describe "when the holder goes" do
    @children PhoenixKitProjects.TestChildren

    test "stopped in order, it writes what it holds first", ctx do
      [second, broken] = for _ <- 1..2, do: Ecto.UUID.generate()
      assert :held = QuickDone.hold(ctx.task, ctx.me, write_of(:fine))
      assert :held = QuickDone.hold(second, ctx.other, write_of(:fine))
      assert :held = QuickDone.hold(broken, ctx.me, {__MODULE__, :crash, []})

      log =
        capture_log(fn ->
          :ok = Supervisor.terminate_child(@children, QuickDone)
          {:ok, _} = Supervisor.restart_child(@children, QuickDone)
        end)

      assert_received :wrote
      assert_received :wrote
      refute_received :wrote
      {task, lost} = {ctx.task, broken}
      assert_received {:projects, :quick_done, %{uuid: ^task, event: :written, outcome: :fine}}
      assert_received {:projects, :quick_done, %{uuid: ^lost, event: :written, outcome: :failed}}
      assert log =~ "writing a held Done failed"
      assert QuickDone.held_for(ctx.me) == MapSet.new()
    end

    test "stopped while a Done is being written, it waits for it", ctx do
      assert :held = QuickDone.hold(ctx.task, ctx.me, {__MODULE__, :write_when_told, [self()]})
      held = :sys.get_state(QuickDone)[ctx.task]
      send(QuickDone, {:due, ctx.task, held.token})
      assert_receive {:writing, writer}

      stop = Task.async(fn -> Supervisor.terminate_child(@children, QuickDone) end)
      send(writer, :go)
      assert :ok = Task.await(stop)
      {:ok, _} = Supervisor.restart_child(@children, QuickDone)

      assert_received :wrote
      assert_received {:projects, :quick_done, %{event: :written, outcome: :late}}
    end

    test "crashed, it writes nothing and says how many are lost", ctx do
      assert :held = QuickDone.hold(ctx.task, ctx.me, write_of(:fine))
      ref = Process.monitor(QuickDone)

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(QuickDone, :no_such_call))
          assert_receive {:DOWN, ^ref, :process, _, _}
          # Answers once the holder is back.
          Supervisor.which_children(@children)
        end)

      assert log =~ "1 held Done lost"
      refute_received :wrote
      assert QuickDone.held_for(ctx.me) == MapSet.new()
    end
  end

  def write_when_told(test) do
    send(test, {:writing, self()})

    receive do
      :go -> send(test, :wrote)
    end

    :late
  end
end
