defmodule HalC2.Flows.ParkedRunsTest do
  use ExUnit.Case, async: false

  alias HalC2.Flows
  alias HalC2.Flows.{Live, Run, State}
  alias HalC2.Flows.Nodes.{AgentRun, ForEach, Lock, Proposal}
  alias HalC2.{StreamState, Streams}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @wait 10_000
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)
  @ended ~w(completed failed cancelled interrupted)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(HalC2.ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    :ok
  end

  describe "agent.run parking" do
    test "parks with no code on its stack and finishes without starting a second thread",
         %{tmp_dir: dir} do
      gates = agent(dir)
      {flow_id, trigger, agent_node} = agent_flow("Parked agent", %{"projectId" => "p"})
      after_node = add_node(flow_id, "text.template", %{"template" => "Got: {{value}}"})
      wire(flow_id, agent_node, "text", after_node, "variables")

      {:ok, %{"runId" => run_id}} =
        Flows.run_now(%{
          "flowId" => flow_id,
          "nodeId" => trigger,
          "inputs" => %{"prompt" => "answer from gate file one"}
        })

      waiting =
        await_run(flow_id, run_id, fn run ->
          entry = run["nodes"][agent_node]
          entry["status"] == "waiting" and is_binary(entry["threadId"])
        end)

      thread_id = waiting["nodes"][agent_node]["threadId"]
      started_at = waiting["nodes"][agent_node]["startedAt"]

      pid = run_pid(flow_id, run_id)
      hibernated(pid)
      assert_purgeable([Run, AgentRun], pid)

      # Releasing the gate wakes the parked run on the reloaded modules.
      release_gate(gates, "one", "hello from parked agent")

      ended = await_run(flow_id, run_id, &(&1["status"] == "completed"))
      assert ended["nodes"][agent_node]["threadId"] == thread_id
      assert ended["nodes"][agent_node]["startedAt"] == started_at

      assert State.outputs(flow_id, run_id)[after_node]["text"]["value"] ==
               "Got: hello from parked agent"

      assert thread_count(dir) == 1
    end

    test "parses a valid report and retries a missing report across parks on one thread",
         %{tmp_dir: dir} do
      gates = agent(dir)

      {flow_id, trigger, agent_node} =
        agent_flow("Parked report", %{"projectId" => "p", "report" => ["verdict"]})

      # 1. Valid report after reload while parked.
      {:ok, %{"runId" => ok_run}} =
        Flows.run_now(%{
          "flowId" => flow_id,
          "nodeId" => trigger,
          "inputs" => %{"prompt" => "answer from gate file report-ok"}
        })

      await_run(flow_id, ok_run, &(&1["nodes"][agent_node]["status"] == "waiting"))
      pid = run_pid(flow_id, ok_run)
      hibernated(pid)
      assert_purgeable([Run, AgentRun], pid)

      release_gate(gates, "report-ok", ~s(All set. {"verdict": "ship"}))

      ended = await_run(flow_id, ok_run, &(&1["status"] == "completed"))
      assert ended["status"] == "completed"

      assert State.outputs(flow_id, ok_run)[agent_node]["report"]["value"] == %{
               "verdict" => "ship"
             }

      # 2. Missing report dispatches a retry on the same thread, parks, and completes with the retry's report.
      {:ok, %{"runId" => retry_run}} =
        Flows.run_now(%{
          "flowId" => flow_id,
          "nodeId" => trigger,
          "inputs" => %{"prompt" => "answer from gate file report-retry"}
        })

      waiting =
        await_run(flow_id, retry_run, fn run ->
          entry = run["nodes"][agent_node]
          entry["status"] == "waiting" and is_binary(entry["threadId"])
        end)

      thread_id = waiting["nodes"][agent_node]["threadId"]
      pid = run_pid(flow_id, retry_run)
      hibernated(pid)
      assert_purgeable([Run, AgentRun], pid)

      release_gate(gates, "report-retry", "no json report here")

      retried = await_run(flow_id, retry_run, &(&1["status"] == "completed"))
      assert retried["nodes"][agent_node]["threadId"] == thread_id

      assert State.outputs(flow_id, retry_run)[agent_node]["report"]["value"] == %{
               "verdict" => "the verdict"
             }

      # Initial turn + 1 report retry turn on the same thread.
      runs = StreamState.list(Streams.state(thread_id), "run")
      assert length(runs) == 2
      assert thread_count(dir) == 2
    end

    test "enforces the agent turn cap while parked and stops the turn", %{tmp_dir: dir} do
      agent(dir)
      Application.put_env(:hal_c2, :flow_agent_cap_ms, 250)
      on_exit(fn -> Application.delete_env(:hal_c2, :flow_agent_cap_ms) end)

      {flow_id, trigger, agent_node} = agent_flow("Parked cap", %{"projectId" => "p"})

      {:ok, %{"runId" => run_id}} =
        Flows.run_now(%{
          "flowId" => flow_id,
          "nodeId" => trigger,
          "inputs" => %{"prompt" => "wait"}
        })

      waiting =
        await_run(flow_id, run_id, fn run ->
          entry = run["nodes"][agent_node]
          entry["status"] == "waiting" and is_binary(entry["threadId"])
        end)

      thread_id = waiting["nodes"][agent_node]["threadId"]
      :ok = Streams.watch(thread_id, self())

      failed = await_run(flow_id, run_id, &(&1["status"] == "failed"))
      assert failed["nodes"][agent_node]["error"] == "The agent did not finish within an hour."

      ended_turns(thread_id)
    end

    test "cancelling a parked agent run stops only the flow's turn and leaves a queued human turn going",
         %{tmp_dir: dir} do
      agent(dir)
      {flow_id, trigger, agent_node} = agent_flow("Parked cancel", %{"projectId" => "p"})

      {:ok, %{"runId" => run_id}} =
        Flows.run_now(%{
          "flowId" => flow_id,
          "nodeId" => trigger,
          "inputs" => %{"prompt" => "wait"}
        })

      waiting =
        await_run(flow_id, run_id, fn run ->
          entry = run["nodes"][agent_node]
          entry["status"] == "waiting" and is_binary(entry["threadId"])
        end)

      thread_id = waiting["nodes"][agent_node]["threadId"]
      pid = run_pid(flow_id, run_id)
      hibernated(pid)

      :ok = Streams.watch(thread_id, self())
      flow_msg = "flow-prompt:#{run_id}:#{agent_node}"

      until_thread(
        thread_id,
        &Enum.any?(&1, fn r -> r["userMessageId"] == flow_msg and going?(r) end)
      )

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "threadId" => thread_id,
          "messageId" => "human-parked-1",
          "text" => "wait",
          "attachments" => [],
          "createdBy" => "user",
          "dispatchMode" => %{"type" => "queue_after_active"}
        })

      until_thread(
        thread_id,
        &Enum.any?(&1, fn r ->
          r["userMessageId"] == "human-parked-1" and r["status"] == "queued"
        end)
      )

      assert {:ok, _} = Flows.cancel_run(%{"flowId" => flow_id, "runId" => run_id})
      await_run(flow_id, run_id, &(&1["status"] == "cancelled"))

      until_thread(thread_id, fn runs ->
        flow = Enum.find(runs, &(&1["userMessageId"] == flow_msg))
        human = Enum.find(runs, &(&1["userMessageId"] == "human-parked-1"))
        flow != nil and flow["status"] in @ended and human != nil and human["status"] == "running"
      end)

      human =
        thread_id
        |> Streams.state()
        |> StreamState.list("run")
        |> Enum.find(&(&1["userMessageId"] == "human-parked-1"))

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => thread_id,
          "runId" => human["id"],
          "holdQueue" => false
        })

      ended_turns(thread_id)
    end
  end

  describe "forEach agent.run parking" do
    test "parks with no code on its stack, honours limit, and keeps results in list order",
         %{tmp_dir: dir} do
      gates = agent(dir)
      {flow_id, trigger, each} = for_each_agent_flow("Parked forEach", 2)

      {:ok, run_id} =
        fire_payload(flow_id, trigger, [
          "answer from gate file a1",
          "answer from gate file a2",
          "answer from gate file a3"
        ])

      waiting =
        await_run(flow_id, run_id, fn run ->
          entry = run["nodes"][each]
          entry["status"] == "waiting" and map_size(entry["itemThreads"] || %{}) == 2
        end)

      assert Map.keys(waiting["nodes"][each]["itemThreads"]) |> Enum.sort() == ["1", "2"]

      pid = run_pid(flow_id, run_id)
      hibernated(pid)
      assert_purgeable([Run, ForEach, AgentRun], pid)

      # Finish item 2 first: item 3 starts while item 1 stays running, then parks again.
      release_gate(gates, "a2", "second")

      second_wave =
        await_run(flow_id, run_id, fn run ->
          threads = run["nodes"][each]["itemThreads"] || %{}

          Map.has_key?(threads, "1") and Map.has_key?(threads, "3") and
            not Map.has_key?(threads, "2")
        end)

      assert Map.keys(second_wave["nodes"][each]["itemThreads"]) |> Enum.sort() == ["1", "3"]
      # Item 3's thread is on the node before its launch (so a take-over that kills the
      # run mid-launch still stops its turn), so this waits for the park that follows it.
      hibernated(pid)
      assert_purgeable([Run, ForEach, AgentRun], pid)

      # Finish item 3, then item 1 — results must still come out in list order.
      release_gate(gates, "a3", "third")
      release_gate(gates, "a1", "first")

      ended = await_run(flow_id, run_id, &(&1["status"] == "completed"))
      refute Map.has_key?(ended["nodes"][each], "itemThreads")

      assert State.outputs(flow_id, run_id)[each]["results"]["value"] == [
               "first",
               "second",
               "third"
             ]

      assert thread_count(dir) == 3
    end

    test "reports the first failing item in list order and stops later active items",
         %{tmp_dir: dir} do
      gates = agent(dir)
      {flow_id, trigger, each} = for_each_agent_flow("Parked forEach failure", 2)

      # Case 1: item 2 fails while item 1 is still running -> item 3 never starts,
      # and once item 1 succeeds, item 2's failure is reported.
      {:ok, run_one} =
        fire_payload(flow_id, trigger, [
          "answer from gate file f1",
          "answer from gate file f2",
          "answer from gate file f3"
        ])

      await_run(flow_id, run_one, fn run ->
        map_size(run["nodes"][each]["itemThreads"] || %{}) == 2
      end)

      pid_one = run_pid(flow_id, run_one)
      hibernated(pid_one)

      release_gate(gates, "f2", "!fail")

      await_run(flow_id, run_one, fn run ->
        (run["nodes"][each]["itemThreads"] || %{}) |> Map.keys() == ["1"]
      end)

      hibernated(pid_one)
      release_gate(gates, "f1", "ok-1")

      failed_one = await_run(flow_id, run_one, &(&1["status"] == "failed"))
      assert failed_one["nodes"][each]["error"] == "Item 2: The agent's turn ended failed."
      refute Map.has_key?(failed_one["nodes"][each], "itemThreads")
      assert thread_count(dir) == 2

      # Case 2: item 1 fails while item 2 is waiting -> item 2's turn is stopped right away.
      {:ok, run_two} =
        fire_payload(flow_id, trigger, ["answer from gate file g1", "wait"])

      waiting_two =
        await_run(flow_id, run_two, fn run ->
          map_size(run["nodes"][each]["itemThreads"] || %{}) == 2
        end)

      item_two_thread = waiting_two["nodes"][each]["itemThreads"]["2"]
      :ok = Streams.watch(item_two_thread, self())

      pid_two = run_pid(flow_id, run_two)
      hibernated(pid_two)

      release_gate(gates, "g1", "!fail")

      failed_two = await_run(flow_id, run_two, &(&1["status"] == "failed"))
      assert failed_two["nodes"][each]["error"] == "Item 1: The agent's turn ended failed."
      refute Map.has_key?(failed_two["nodes"][each], "itemThreads")
      ended_turns(item_two_thread)
    end
  end

  describe "resumed lock wait parking" do
    test "a resumed run blocked in hold_again parks with no code on its stack" do
      {:ok, %{"id" => flow_id}} = Flows.create("Resumed lock")
      trigger = add_node(flow_id, "trigger.manual")
      lock = add_node(flow_id, "lock", %{"key" => "issue-{{number}}"})
      proposal = add_node(flow_id, "proposal")
      done = add_node(flow_id, "text.template", %{"template" => "done"})

      wire(flow_id, trigger, "event", lock, "value")
      wire(flow_id, lock, "value", proposal, "value")
      wire(flow_id, proposal, "approved", done, "variables")

      {:ok, %{"runId" => run_id}} =
        Flows.run_now(%{"flowId" => flow_id, "inputs" => %{"number" => 42}})

      await_run(flow_id, run_id, &Run.proposal_waits?/1)

      # Stopping Live drops the lock key; another process takes it before the proposal is decided.
      stop_live(flow_id)
      holder = hold_lock("issue-42")

      assert {:ok, _} =
               Flows.decide_run(%{
                 "flowId" => flow_id,
                 "runId" => run_id,
                 "nodeId" => proposal,
                 "decision" => "approved"
               })

      await_run(flow_id, run_id, &(&1["nodes"][lock]["status"] == "waiting"))
      pid = run_pid(flow_id, run_id)
      hibernated(pid)
      assert_purgeable([Run, Lock], pid)

      Process.exit(holder, :kill)
      ended = await_run(flow_id, run_id, &(&1["status"] == "completed"))
      assert ended["nodes"][lock]["status"] == "completed"
      assert ended["nodes"][done]["status"] == "completed"
    end
  end

  # --- helpers -------------------------------------------------------------------------

  defp agent_flow(name, config) do
    {:ok, %{"id" => flow_id}} = Flows.create(name)
    trigger = add_node(flow_id, "trigger.manual")
    prompt = add_node(flow_id, "text.template", %{"template" => "{{prompt}}"})
    agent_node = add_node(flow_id, "agent.run", config)
    wire(flow_id, trigger, "event", prompt, "variables")
    wire(flow_id, prompt, "text", agent_node, "prompt")
    {flow_id, trigger, agent_node}
  end

  defp for_each_agent_flow(name, limit) do
    {:ok, %{"id" => flow_id}} = Flows.create(name)
    trigger = add_node(flow_id, "trigger.manual")
    pass = add_node(flow_id, "lock", %{"key" => "items"})

    each =
      add_node(flow_id, "forEach", %{
        "type" => "agent.run",
        "port" => "prompt",
        "output" => "text",
        "limit" => limit,
        "config" => %{"projectId" => "p"}
      })

    wire(flow_id, trigger, "event", pass, "value")
    wire(flow_id, pass, "value", each, "items")
    {flow_id, trigger, each}
  end

  defp fire_payload(flow_id, trigger, payload) do
    Live.fire(flow_id, %{
      node_id: trigger,
      payload: payload,
      key: "manual:" <> HalC2.Environment.uuid4(),
      summary: "Run by hand",
      coalesce: false,
      by_hand: true
    })
  end

  defp add_node(flow_id, type, config \\ %{}) do
    {:ok, node} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => type,
        "position" => %{"x" => 0, "y" => 0},
        "config" => config
      })

    node["id"]
  end

  defp wire(flow_id, from, from_port, to, to_port) do
    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => from, "port" => from_port},
        "to" => %{"nodeId" => to, "port" => to_port}
      })
  end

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
    gates
  end

  defp release_gate(gates, name, content) do
    tmp = Path.join(gates, "#{name}.tmp")
    File.write!(tmp, content)
    File.rename!(tmp, Path.join(gates, name))
  end

  defp thread_count(dir) do
    dir
    |> Path.join("hal-c2.sqlite")
    |> HalC2.Store.list_streams()
    |> Enum.count(&(&1.kind == "thread"))
  end

  defp run_pid(flow_id, run_id) do
    case Registry.lookup(Flows.Registry, {:run, flow_id, run_id}) do
      [{pid, _}] -> pid
      [] -> flunk("No live run process for #{flow_id}/#{run_id}")
    end
  end

  # Waits until the run's process is parked: hibernated, with nothing left in its mailbox
  # (so a message sent before the call, like `assert_purgeable/2`'s nudge, was read first).
  # A trace message only says when to look again, never that it parked: one left over
  # from an earlier wait, or a park the run left on a thread's stream commit, would
  # otherwise end the wait while it still runs (#3013).
  defp hibernated(pid) do
    session = :trace.session_create(__MODULE__, self(), [])
    :trace.process(session, pid, true, [:running])

    try do
      await_parked(pid)
    after
      :trace.session_destroy(session)
      flush_trace(pid)
    end
  end

  defp await_parked(pid) do
    case Process.info(pid, [:current_function, :message_queue_len]) do
      [current_function: {:erlang, :hibernate, 3}, message_queue_len: 0] ->
        :ok

      _ ->
        receive do
          {:trace, ^pid, :out, _} -> await_parked(pid)
        after
          @wait ->
            flunk("The run did not park: #{inspect(Process.info(pid, :current_stacktrace))}")
        end
    end
  end

  defp flush_trace(pid) do
    receive do
      {:trace, ^pid, _, _} -> flush_trace(pid)
    after
      0 -> :ok
    end
  end

  # Reloads every given module twice in a row, waking the parked process with a
  # non-terminal message between the two loads so it re-enters `Run.parked/3` on the
  # reloaded code and re-hibernates before the second load and `soft_purge`.
  defp assert_purgeable(modules, pid) do
    all = Enum.uniq(modules ++ [Run, AgentRun, ForEach, Lock, Proposal])

    for pass <- 1..2 do
      for module <- all do
        {^module, binary, file} = :code.get_object_code(module)
        {:module, ^module} = :code.load_binary(module, file, binary)

        old =
          for p <- Process.list(),
              :erlang.check_process_code(p, module),
              do: {if(p == pid, do: {:run, p}, else: p), Process.info(p, :current_stacktrace)}

        assert old == [],
               "Pass #{pass}: still on old #{inspect(module)}: #{inspect(old, pretty: true)}"

        assert :code.soft_purge(module),
               "Pass #{pass}: could not soft_purge #{inspect(module)}"
      end

      if pass == 1 do
        send(pid, {:hal_c2_stream, "noop", %{}})
        hibernated(pid)
      end
    end
  end

  defp await_run(flow_id, run_id, done?) do
    stream = Flows.stream_id(flow_id)
    :ok = Streams.watch(stream, self())
    await_run_loop(stream, run_id, done?)
  end

  defp await_run_loop(stream, run_id, done?) do
    run = Streams.get(stream, "flowRun", run_id)

    if run && done?.(run) do
      run
    else
      receive do
        {:hal_c2_stream, ^stream, _} -> await_run_loop(stream, run_id, done?)
      after
        @wait -> flunk("Run #{run_id} did not reach expected state: #{inspect(run)}")
      end
    end
  end

  defp going?(run), do: run["status"] not in ["queued" | @ended]

  defp until_thread(thread_id, pred) do
    runs = StreamState.list(Streams.state(thread_id), "run")

    unless pred.(runs) do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> until_thread(thread_id, pred)
      after
        @wait ->
          flunk("The thread's turns are #{inspect(Enum.map(runs, & &1["status"]))}")
      end
    end
  end

  defp ended_turns(thread_id) do
    until_thread(thread_id, fn runs ->
      runs != [] and Enum.all?(runs, &(&1["status"] in @ended))
    end)
  end

  defp stop_live(flow_id) do
    [{live, _}] = Registry.lookup(Flows.Registry, flow_id)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, @wait
  end

  defp hold_lock(key) do
    test = self()

    pid =
      spawn(fn ->
        :ok = Lock.hold(key)
        send(test, {:locked, self()})
        receive do: (:release -> :ok)
      end)

    assert_receive {:locked, ^pid}, @wait
    pid
  end
end
