defmodule HalC2.Flows.AgentRunTest do
  use ExUnit.Case, async: false

  alias HalC2.Flows.Nodes.AgentRun
  alias HalC2.{StreamState, Streams}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # Every wait is for a message; this only bounds a failing test.
  @wait 10_000
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)
  @ended ~w(completed failed cancelled interrupted)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    :ok
  end

  # A process waiting on the turn `message_id` starts in `thread_id`, as the node's own
  # wait does, looking again each `recheck` ms; tells the test what it got.
  defp waiter(thread_id, message_id, recheck) do
    parent = self()

    spawn(fn ->
      receive do: (:go -> :ok)
      :ok = Streams.watch(thread_id, self())
      send(parent, {:ended, self(), AgentRun.await(thread_id, message_id, recheck, nil)})
    end)
  end

  defp end_turn(thread_id, message_id, status) do
    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        {[
           HalC2.Orchestration.upsert(state, "run", "r", fn run ->
             Map.merge(run || %{"id" => "r"}, %{"userMessageId" => message_id, "status" => status})
           end)
         ], :ok}
      end)
  end

  # Regression guard: the thread went on the node only once its launch answered, so a
  # cancel landing in between found no thread there and left the item's turn going.
  test "the agent's thread is on the node before it starts, and off again if it did not" do
    parent = self()

    ctx = %{
      run_id: "r",
      node_id: "n",
      waiting: fn -> :ok end,
      thread: fn id -> send(parent, {:thread, id, id && Streams.get(id, "thread", id)}) end
    }

    # With every provider off, the launch is refused and no thread is made.
    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    providers = Map.new(["codex", "claudeAgent"], &{&1, %{"enabled" => false}})
    providers = Map.merge(settings["providers"] || %{}, providers)
    {:ok, _} = HalC2.Settings.put(%{"providers" => providers}, version)

    assert {:error, message} = AgentRun.run(%{"prompt" => "Hi"}, %{"projectId" => "p"}, ctx)
    assert message =~ "turned off"

    # Put on before the thread was there; taken off as the launch was refused.
    assert_receive {:thread, thread_id, nil}, @wait
    assert is_binary(thread_id)
    assert_receive {:thread, nil, nil}, @wait

    # Stopping the turn of a thread that never started stops nothing, and makes nothing.
    assert :ok = AgentRun.stop_turn(thread_id)
    assert Streams.get(thread_id, "thread", thread_id) == nil
  end

  # Regression guard: the wait looked again with local calls, so the process waiting on
  # an agent's turn (up to an hour) stayed on the module's code as it was when the wait
  # began, and held back release upgrades (`{:old_processes, M}`).
  test "a wait on an agent's turn calls in by name as it wakes and as the thread changes" do
    # A global trace pattern sees only calls made by module name, which are what move a
    # process to new code. It needs the module loaded to take.
    Code.ensure_loaded!(AgentRun)
    :erlang.trace_pattern({AgentRun, :await, 4}, true, [:global])
    on_exit(fn -> :erlang.trace_pattern({AgentRun, :await, 4}, false, [:global]) end)

    # One wakes every few ms; the other only as the thread's stream changes.
    waking = waiter("t", "m", 10)
    watching = waiter("t", "m", :timer.minutes(10))

    for pid <- [waking, watching] do
      :erlang.trace(pid, true, [:call])
      send(pid, :go)
    end

    call = fn pid -> assert_receive {:trace, ^pid, :call, {AgentRun, :await, _}}, @wait end
    for _ <- 1..3, do: call.(waking)
    # Once as it starts, and once for the note a watch starts with (`{:live, seq}`), so
    # the call after the patch below is the patch's.
    for _ <- 1..2, do: call.(watching)
    refute_received {:ended, _, _}

    end_turn("t", "m", "failed")

    # The turn's patch wakes the watching one, which calls in again to read it.
    call.(watching)
    assert_receive {:ended, ^waking, {:error, "The agent's turn ended failed."}}, @wait
    assert_receive {:ended, ^watching, {:error, "The agent's turn ended failed."}}, @wait
  end

  # Holds the agent's process (the one `ctx.thread` marked) at each call it makes to its
  # thread's stream, until the test lets it go on.
  def hold(test, :ensured, stream_id) do
    if Process.get(:held) == {test, stream_id} do
      send(test, {:ensured, self()})

      receive do
        {:go, :release} -> Process.delete(:held)
        {:go, :hold} -> :ok
      after
        @wait -> exit(:not_released)
      end
    end

    :ok
  end

  def hold(_test, _stage, _stream_id), do: :ok

  # Regression guard: a root launch makes the thread, then sends its first message. A
  # cancel's stop landing in between found no turn to stop, and the run's process,
  # killed only once the message had gone, left the agent's turn going.
  test "a run cut off between its thread and its first message stops the turn it started",
       %{tmp_dir: dir} do
    # A turn whose text says "wait" stays going until it is stopped. A thread without a
    # project works in the MC's directory: a repository of its own here.
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    previous_cwd = File.cwd!()
    File.cd!(work)
    on_exit(fn -> File.cd!(previous_cwd) end)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    test = self()
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold, [test]})
    on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

    ctx = %{
      run_id: "r",
      node_id: "n",
      waiting: fn -> send(test, :waiting) end,
      thread: fn
        nil ->
          :ok

        id ->
          Process.put(:held, {test, id})
          send(test, {:thread, self(), id})
      end
    }

    run = spawn(fn -> AgentRun.run(%{"prompt" => "wait"}, %{"projectId" => "p"}, ctx) end)
    assert_receive {:thread, agent, thread_id}, @wait
    agent_down = Process.monitor(agent)

    # Each call on the thread's stream until the thread is made goes on; the first after
    # it is on the way to the first message.
    held = made(thread_id)
    assert StreamState.list(Streams.state(thread_id), "run") == []

    # The cancel's stop lands there, and finds no turn to stop.
    assert :ok = AgentRun.stop_turn(thread_id)
    send(held, {:go, :release})

    # The message went; only now is the run's process stopped.
    assert_receive :waiting, @wait
    :ok = Streams.watch(thread_id, test)
    Process.exit(run, :kill)
    assert_receive {:DOWN, ^agent_down, :process, ^agent, :killed}, @wait

    ended(thread_id)
  end

  defp made(thread_id) do
    assert_receive {:ensured, agent}, @wait

    if Streams.get(thread_id, "thread", thread_id) do
      agent
    else
      send(agent, {:go, :hold})
      made(thread_id)
    end
  end

  # Waits for the thread's turns to have ended, as its stream says.
  defp ended(thread_id) do
    runs = StreamState.list(Streams.state(thread_id), "run")

    unless runs != [] and Enum.all?(runs, &(&1["status"] in @ended)) do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> ended(thread_id)
      after
        @wait -> flunk("A turn is still going: #{inspect(Enum.map(runs, & &1["status"]))}")
      end
    end
  end
end
