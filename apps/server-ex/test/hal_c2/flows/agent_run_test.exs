defmodule HalC2.Flows.AgentRunTest do
  use ExUnit.Case, async: false

  alias HalC2.Flows.Nodes.AgentRun
  alias HalC2.Test.CallTrace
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
    assert :ok = AgentRun.stop_turn(thread_id, {"r", "n"})
    assert Streams.get(thread_id, "thread", thread_id) == nil
  end

  # Regression guard: the wait looked again with local calls, so the process waiting on
  # an agent's turn (up to an hour) stayed on the module's code as it was when the wait
  # began, and held back release upgrades (`{:old_processes, M}`).
  test "a wait on an agent's turn calls in by name as it wakes and as the thread changes" do
    # A global trace pattern sees only calls made by module name, which are what move a
    # process to new code.
    CallTrace.calls({AgentRun, :await, 4}, [[:_, :_, :_, :_]])

    # One wakes every few ms; the other only as the thread's stream changes.
    waking = waiter("t", "m", 10)
    watching = waiter("t", "m", :timer.minutes(10))

    for pid <- [waking, watching] do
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

  # Regression guard (#2885): the wait ended with its run's stop by `exit/1`, so a catch
  # around it (as `Run.safely/1` and a for each's items have) could take the stop for
  # the node's failure and go on after its run had stopped.
  test "a wait whose run stops ends with it, past a catch around the wait" do
    test = self()

    for reason <- [:shutdown, {:shutdown, :cancelled}, :normal] do
      run = spawn(fn -> receive do: ({:stop, why} -> exit(why)) end)

      {waiter, ref} =
        spawn_monitor(fn ->
          Process.flag(:trap_exit, true)
          Process.link(run)
          send(test, {:waiting, self()})

          try do
            AgentRun.await("t", "m", :timer.minutes(10), run)
          catch
            kind, caught -> send(test, {:caught, kind, caught})
          end

          send(test, :went_on)
        end)

      assert_receive {:waiting, ^waiter}, @wait
      send(run, {:stop, reason})
      assert_receive {:DOWN, ^ref, :process, ^waiter, ^reason}, @wait
      refute_received {:caught, _, _}
      refute_received :went_on
    end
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

  # Regression guard: a root launch made the thread, then sent its first message. A
  # cancel's stop landing in between found no turn to stop, and the run's process,
  # killed only once the message had gone, left the agent's turn going. The thread now
  # lands with its first run, so the stop finds the turn and ends it.
  test "a run cut off between its thread and its first message stops the turn it started",
       %{tmp_dir: dir} do
    agent(dir)
    test = self()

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

    # Each call on the thread's stream until the thread is made goes on. The thread
    # lands with its first message and run, so the first call after it already has a
    # run to stop.
    held = made(thread_id)
    assert [%{"status" => "starting"}] = StreamState.list(Streams.state(thread_id), "run")

    # The cancel's stop lands there.
    assert :ok = AgentRun.stop_turn(thread_id, {"r", "n"})
    send(held, {:go, :release})

    # The stop ended the turn, so the agent's wait ends without the run's process
    # being stopped.
    assert_receive :waiting, @wait
    :ok = Streams.watch(thread_id, test)
    assert_receive {:DOWN, ^agent_down, :process, ^agent, :normal}, @wait
    Process.exit(run, :kill)

    ended(thread_id)
  end

  # Regression guard: a cancel that landed as the agent's turn ended waited unread in
  # the node's mailbox, and the node sent the agent its report request after it.
  test "a run cancelled as its agent's turn ends sends no report request after it",
       %{tmp_dir: dir} do
    gates = agent(dir)
    {run, agent, thread_id} = held_at_wait(self())
    :ok = Streams.watch(thread_id, self())

    # The turn ends with a report that lacks its field, while the node waits to read it.
    File.write!(Path.join(gates, "answer"), "{}")
    until(thread_id, &match?([%{"status" => "completed"}], &1))

    # The cancel is in the node's mailbox as it reads the turn's end.
    :erlang.trace(agent, true, [:receive])
    Process.exit(run, :kill)
    assert_receive {:trace, ^agent, :receive, {:EXIT, ^run, :killed}}, @wait
    :erlang.trace(agent, false, [:receive])
    send(agent, {:go, :release})

    assert_receive {:DOWN, _, :process, ^agent, :killed}, @wait
    assert Streams.get(thread_id, "message", "flow-report:r:n:1") == nil
  end

  # Regression guard: a cancel stopped the turn going on in the node's thread, which
  # both killed the person's turn and let the thread's queue go on so the report request
  # started after the run was cancelled. Cancelling now cancels only the queued report
  # request and leaves the person's turn running.
  test "a run cancelled while its report request waits in the queue takes it out and leaves another turn going",
       %{tmp_dir: dir} do
    gates = agent(dir)
    {run, agent, thread_id} = held_at_wait(self())
    :ok = Streams.watch(thread_id, self())
    File.write!(Path.join(gates, "answer"), "{}")
    until(thread_id, &match?([%{"status" => "completed"}], &1))

    # Another turn goes on in the thread, so the node's report request queues behind it.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "other",
        "text" => "wait",
        "attachments" => [],
        "createdBy" => "user"
      })

    until(thread_id, &Enum.any?(&1, fn r -> r["userMessageId"] == "other" and going?(r) end))
    send(agent, {:go, :release})
    retry = "flow-report:r:n:1"

    until(
      thread_id,
      &Enum.any?(&1, fn r -> r["userMessageId"] == retry and r["status"] == "queued" end)
    )

    Process.exit(run, :kill)
    assert_receive {:DOWN, _, :process, ^agent, :killed}, @wait

    # Live.stop_turns/1 also calls stop_turn/2 scoped to the flow run and node.
    assert :ok = AgentRun.stop_turn(thread_id, {"r", "n"})

    runs = StreamState.list(Streams.state(thread_id), "run")

    assert %{"status" => "cancelled", "startedAt" => nil} =
             Enum.find(runs, &(&1["userMessageId"] == retry))

    other = Enum.find(runs, &(&1["userMessageId"] == "other"))
    assert going?(other)

    # Clean up the person's turn so the provider exits before teardown.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => thread_id,
        "runId" => other["id"],
        "holdQueue" => false
      })

    ended(thread_id)
  end

  # Regression guard: cancelling a flow run stops the flow's own turn by run id, lets
  # a person's queued turn promote, and does not stop that person's turn when Live's
  # own stop_turn/2 lands after promotion.
  test "cancelling a flow run stops its own turn and leaves a person's turn going",
       %{tmp_dir: dir} do
    agent(dir)
    test = self()

    ctx = %{
      run_id: "r",
      node_id: "n",
      waiting: fn -> send(test, :waiting) end,
      thread: fn
        nil -> :ok
        id -> send(test, {:thread, self(), id})
      end
    }

    run = spawn(fn -> AgentRun.run(%{"prompt" => "wait"}, %{"projectId" => "p"}, ctx) end)
    assert_receive {:thread, agent, thread_id}, @wait
    agent_down = Process.monitor(agent)
    assert_receive :waiting, @wait
    :ok = Streams.watch(thread_id, test)

    flow_msg = "flow-prompt:r:n"
    until(thread_id, &Enum.any?(&1, fn r -> r["userMessageId"] == flow_msg and going?(r) end))

    # A person queues a turn on the flow's thread while the flow's turn is running.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "human-1",
        "text" => "wait",
        "attachments" => [],
        "createdBy" => "user",
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    until(
      thread_id,
      &Enum.any?(&1, fn r -> r["userMessageId"] == "human-1" and r["status"] == "queued" end)
    )

    # Cancelling the run stops the flow's turn; the person's queued turn promotes and runs.
    Process.exit(run, :kill)
    assert_receive {:DOWN, ^agent_down, :process, ^agent, :killed}, @wait

    until(
      thread_id,
      fn runs ->
        flow = Enum.find(runs, &(&1["userMessageId"] == flow_msg))
        human = Enum.find(runs, &(&1["userMessageId"] == "human-1"))

        flow != nil and flow["status"] in @ended and human != nil and
          human["status"] == "running"
      end
    )

    # A second stop_turn from Live.stop_turns/1 after promotion leaves the person's turn alone.
    assert :ok = AgentRun.stop_turn(thread_id, {"r", "n"})
    runs = StreamState.list(Streams.state(thread_id), "run")
    human = Enum.find(runs, &(&1["userMessageId"] == "human-1"))
    assert going?(human)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => thread_id,
        "runId" => human["id"],
        "holdQueue" => false
      })

    ended(thread_id)
  end

  # End-to-end guard for Live.stop_turns/1 on a ForEach item thread: cancelling the
  # flow run stops only the flow's item turn (`flow-prompt:<run>:<node>:1`) and leaves
  # a person's queued turn on that thread running.
  test "Flows.cancel_run stops only the flow's ForEach item turn and leaves a person's turn going",
       %{tmp_dir: dir} do
    agent(dir)
    start_supervised!(HalC2.ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)

    {:ok, %{"id" => flow_id}} = HalC2.Flows.create("ForEach cancel")

    {:ok, %{"id" => trigger_id}} =
      HalC2.Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.manual",
        "position" => %{"x" => 0, "y" => 0}
      })

    {:ok, %{"id" => pass_id}} =
      HalC2.Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "lock",
        "position" => %{"x" => 150, "y" => 0},
        "config" => %{"key" => "items"}
      })

    {:ok, %{"id" => each_id}} =
      HalC2.Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "forEach",
        "position" => %{"x" => 350, "y" => 0},
        "config" => %{
          "type" => "agent.run",
          "port" => "prompt",
          "output" => "text",
          "config" => %{"projectId" => "p"}
        }
      })

    {:ok, _} =
      HalC2.Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger_id, "port" => "event"},
        "to" => %{"nodeId" => pass_id, "port" => "value"}
      })

    {:ok, _} =
      HalC2.Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => pass_id, "port" => "value"},
        "to" => %{"nodeId" => each_id, "port" => "items"}
      })

    {:ok, %{"runId" => run_id}} =
      HalC2.Flows.run_now(%{
        "flowId" => flow_id,
        "nodeId" => trigger_id,
        "payload" => ["wait"]
      })

    flow_stream = HalC2.Flows.stream_id(flow_id)
    :ok = Streams.watch(flow_stream, self())

    thread_id =
      await_flow(flow_stream, fn ->
        case Streams.get(flow_stream, "flowRun", run_id) do
          %{"nodes" => %{^each_id => %{"itemThreads" => %{"1" => id}}}} when is_binary(id) ->
            {:ok, id}

          _ ->
            :wait
        end
      end)

    :ok = Streams.watch(thread_id, self())
    flow_msg = "flow-prompt:#{run_id}:#{each_id}:1"
    until(thread_id, &Enum.any?(&1, fn r -> r["userMessageId"] == flow_msg and going?(r) end))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "human-each-1",
        "text" => "wait",
        "attachments" => [],
        "createdBy" => "user",
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    until(
      thread_id,
      &Enum.any?(&1, fn r -> r["userMessageId"] == "human-each-1" and r["status"] == "queued" end)
    )

    assert {:ok, _} = HalC2.Flows.cancel_run(%{"flowId" => flow_id, "runId" => run_id})

    await_flow(flow_stream, fn ->
      case Streams.get(flow_stream, "flowRun", run_id) do
        %{"status" => "cancelled"} -> {:ok, :cancelled}
        _ -> :wait
      end
    end)

    until(
      thread_id,
      fn runs ->
        flow = Enum.find(runs, &(&1["userMessageId"] == flow_msg))
        human = Enum.find(runs, &(&1["userMessageId"] == "human-each-1"))

        flow != nil and flow["status"] in @ended and human != nil and
          human["status"] == "running"
      end
    )

    human =
      thread_id
      |> Streams.state()
      |> StreamState.list("run")
      |> Enum.find(&(&1["userMessageId"] == "human-each-1"))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => thread_id,
        "runId" => human["id"],
        "holdQueue" => false
      })

    ended(thread_id)
  end

  test "guard_cancel stops a committed turn and kills the process if fun raises after a cancel",
       %{tmp_dir: dir} do
    agent(dir)
    test = self()
    thread_id = "guard-cancel-#{System.unique_integer([:positive])}"
    message_id = "flow-prompt:r:guard"

    worker =
      spawn(fn ->
        try do
          AgentRun.guard_cancel(thread_id, message_id, fn ->
            {:ok, _} =
              HalC2.Orchestration.launch_thread(%{
                "threadId" => thread_id,
                "projectId" => "p",
                "title" => "guard cancel",
                "commandId" => "flow:r:guard",
                "createdBy" => "user",
                "initialMessage" => %{
                  "messageId" => message_id,
                  "text" => "wait",
                  "attachments" => []
                }
              })

            send(test, :committed)

            receive do
              :continue -> raise "boom after commit"
            end
          end)
        catch
          kind, reason -> send(test, {:caught, kind, reason})
        end
      end)

    ref = Process.monitor(worker)
    assert_receive :committed, @wait
    :ok = Streams.watch(thread_id, test)
    until(thread_id, &Enum.any?(&1, fn r -> r["userMessageId"] == message_id and going?(r) end))

    # Deliver a cancel signal while guard_cancel is trapping exits, then let fun raise.
    :erlang.trace(worker, true, [:receive])
    Process.exit(worker, :shutdown)
    assert_receive {:trace, ^worker, :receive, {:EXIT, ^test, :shutdown}}, @wait
    :erlang.trace(worker, false, [:receive])
    send(worker, :continue)

    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, @wait
    refute_receive {:caught, _, _}, 50
    ended(thread_id)
  end

  test "guard_cancel kills the process even when stop_turn fails and preserves errors without cancel" do
    # Without a cancel signal, raised errors propagate and trap_exit is restored.
    assert Process.info(self(), :trap_exit) == {:trap_exit, false}

    assert_raise RuntimeError, "plain failure", fn ->
      AgentRun.guard_cancel("no-such-thread", "m", fn -> raise "plain failure" end)
    end

    assert Process.info(self(), :trap_exit) == {:trap_exit, false}

    # With a cancel signal, even if stop_turn raises (invalid thread_id), :kill still fires.
    test = self()

    worker =
      spawn(fn ->
        try do
          AgentRun.guard_cancel(:invalid_thread_id, "m", fn ->
            send(test, :ready)

            receive do
              :continue -> {:ok, :committed}
            end
          end)
        catch
          kind, reason -> send(test, {:caught, kind, reason})
        end
      end)

    ref = Process.monitor(worker)
    assert_receive :ready, @wait
    :erlang.trace(worker, true, [:receive])
    Process.exit(worker, :shutdown)
    assert_receive {:trace, ^worker, :receive, {:EXIT, ^test, :shutdown}}, @wait
    :erlang.trace(worker, false, [:receive])
    send(worker, :continue)

    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, @wait
    refute_receive {:caught, _, _}, 50
  end

  defp await_flow(stream_id, check) do
    case check.() do
      {:ok, value} ->
        value

      :wait ->
        receive do
          {:hal_c2_stream, ^stream_id, _} -> await_flow(stream_id, check)
        after
          @wait -> flunk("flow stream #{stream_id} did not reach expected state")
        end
    end
  end

  # The fake agent: a turn whose text says "wait" stays going until it is stopped, and
  # one that says "answer from gate" answers what the gate file "answer" says once it
  # is there. A thread without a project works in the MC's directory: a repository of
  # its own here. Answers the gates' directory.
  defp agent(dir) do
    work = Path.join(dir, "work")
    gates = Path.join(dir, "gates")
    File.mkdir_p!(work)
    File.mkdir_p!(gates)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    previous_cwd = File.cwd!()
    File.cd!(work)
    on_exit(fn -> File.cd!(previous_cwd) end)

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_GATE=#{gates}",
      "python3",
      "-u",
      @fake_codex
    ])

    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold, [self()]})
    on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)
    gates
  end

  # Starts a run of an agent node that asks for a report with a "verdict", and holds
  # the node's process as it first looks at its turn. Answers the run's process, the
  # node's (monitored) and its thread.
  defp held_at_wait(test) do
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

    config = %{"projectId" => "p", "report" => ["verdict"]}
    run = spawn(fn -> AgentRun.run(%{"prompt" => "answer from gate"}, config, ctx) end)
    assert_receive {:thread, agent, thread_id}, @wait
    Process.monitor(agent)
    launched(agent)
    {run, agent, thread_id}
  end

  # Lets the node's calls go on until it launched its thread; the next is its wait's.
  defp launched(agent) do
    receive do
      {:ensured, ^agent} ->
        send(agent, {:go, :hold})
        launched(agent)

      :waiting ->
        assert_receive {:ensured, ^agent}, @wait
    after
      @wait -> flunk("The agent's thread did not launch.")
    end
  end

  defp going?(run), do: run["status"] not in ["queued" | @ended]

  # Waits for the thread's turns to be as `pred` wants, as its stream says.
  defp until(thread_id, pred) do
    runs = StreamState.list(Streams.state(thread_id), "run")

    unless pred.(runs) do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> until(thread_id, pred)
      after
        @wait -> flunk("The thread's turns are #{inspect(Enum.map(runs, & &1["status"]))}")
      end
    end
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
