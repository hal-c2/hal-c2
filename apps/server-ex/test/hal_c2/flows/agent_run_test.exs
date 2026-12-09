defmodule HalC2.Flows.AgentRunTest do
  use ExUnit.Case, async: false

  alias HalC2.Flows.Nodes.AgentRun
  alias HalC2.Streams

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # Every wait is for a message; this only bounds a failing test.
  @wait 10_000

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
      send(parent, {:ended, self(), AgentRun.await(thread_id, message_id, recheck)})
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
    :erlang.trace_pattern({AgentRun, :await, 3}, true, [:global])
    on_exit(fn -> :erlang.trace_pattern({AgentRun, :await, 3}, false, [:global]) end)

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
end
