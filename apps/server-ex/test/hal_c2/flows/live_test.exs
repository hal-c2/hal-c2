defmodule HalC2.Flows.LiveTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.{Live, Rpc}
  alias HalC2.Test.FlowNodes

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # Every wait is for a message a run or a process sends; this only bounds a failing test.
  @wait 10_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :flow_node_types, FlowNodes.modules() ++ [FlowNodes.InGit])
    Application.put_env(:hal_c2, :flow_test_hold, self())

    on_exit(fn ->
      Application.delete_env(:hal_c2, :flow_node_types)
      Application.delete_env(:hal_c2, :flow_test_hold)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    :ok
  end

  defp node(flow_id, type, x, y \\ 0) do
    {:ok, node} =
      Flows.add_node(%{"flowId" => flow_id, "type" => type, "position" => %{"x" => x, "y" => y}})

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

  defp runs(flow_id), do: StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")
  defp run(flow_id, run_id), do: Enum.find(runs(flow_id), &(&1["id"] == run_id))

  defp live(flow_id) do
    [{pid, _}] = Registry.lookup(Flows.Registry, flow_id)
    pid
  end

  # A flow of two schedule triggers that each feed a step that holds until let go.
  defp two_sources do
    {:ok, %{"id" => flow_id}} = Flows.create("Two sources")
    a = node(flow_id, "trigger.schedule", 0)
    b = node(flow_id, "trigger.schedule", 0, 200)
    hold = node(flow_id, "test.hold", 300)
    wire(flow_id, a, "event", hold, "value")
    wire(flow_id, b, "event", hold, "value")
    {flow_id, a, b}
  end

  defp held(run_id) do
    assert_receive {:flow_held, ^run_id, pid}, @wait
    pid
  end

  # Regression: a trigger that coalesced joined any queued run that coalesced, so
  # running a flow with two sources by hand while it ran queued one run, not two.
  test "triggers from two sources queue a run each, while a run is going" do
    {flow_id, a, b} = two_sources()
    {:ok, %{"runId" => first}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    held(first)

    {:ok, _} = Flows.run_now(%{"flowId" => flow_id})

    queued = for run <- runs(flow_id), run["status"] == "queued", do: run["trigger"]["nodeId"]
    assert Enum.sort(queued) == Enum.sort([a, b])
  end

  # Regression: a run's task was not linked to its Live, so it ran on after the Live
  # crashed, and its receipt said it was running.
  test "a Live that crashes stops its run's task and ends its runs" do
    {flow_id, a, b} = two_sources()
    {:ok, %{"runId" => first}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    task = held(first)
    {:ok, %{"runId" => second}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => b})

    live = live(flow_id)
    task_ref = Process.monitor(task)
    live_ref = Process.monitor(live)
    catch_exit(GenServer.call(live, :no_such_call))

    assert_receive {:DOWN, ^task_ref, :process, _, _}, @wait
    assert_receive {:DOWN, ^live_ref, :process, _, _}, @wait

    for run_id <- [first, second] do
      assert %{"status" => "failed", "error" => "The flow stopped during this run."} =
               run(flow_id, run_id)
    end
  end

  # Regression (#2940): `Run.safely/1` caught the stop a cancel sent the run's task in
  # the middle of a node's git, failed the node with "The node stopped" and walked on, so
  # the cancelled run ended failed.
  test "a run cancelled while a node's git runs ends cancelled" do
    {:ok, %{"id" => flow_id}} = Flows.create("Git")
    manual = node(flow_id, "trigger.manual", 0)
    step = node(flow_id, "test.inGit", 300)
    wire(flow_id, manual, "event", step, "value")
    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => manual})
    assert_receive {:in_git, ^run_id, _}, @wait

    assert {:ok, _} = Flows.cancel_run(%{"flowId" => flow_id, "runId" => run_id})

    assert %{"status" => "cancelled", "nodes" => %{^step => entry}} = run(flow_id, run_id)
    refute entry["status"] == "failed"
  end

  # Regression (found by the flows property): a Live that crashed with a run whose
  # receipt had ended already wrote a patch of no change, which stopped the flow's stream.
  test "a Live that crashes leaves runs that ended already as they ended" do
    {flow_id, a, b} = two_sources()
    {:ok, %{"runId" => first}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    held(first)
    {:ok, %{"runId" => second}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => b})

    # Something else ended both receipts before the Live went.
    :ok = Flows.fail_cut_off("Ended elsewhere.")
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
    stream_ref = Process.monitor(stream)

    live = live(flow_id)
    live_ref = Process.monitor(live)
    catch_exit(GenServer.call(live, :no_such_call))
    assert_receive {:DOWN, ^live_ref, :process, _, _}, @wait

    refute_received {:DOWN, ^stream_ref, :process, _, _}

    for run_id <- [first, second],
        do: assert(%{"status" => "failed", "error" => "Ended elsewhere."} = run(flow_id, run_id))

    assert Process.alive?(stream)
  end

  test "a Live killed outright takes its run's task with it, and the next one ends its runs" do
    {flow_id, a, _b} = two_sources()
    {:ok, %{"runId" => first}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    task = held(first)

    task_ref = Process.monitor(task)
    Process.exit(live(flow_id), :kill)
    assert_receive {:DOWN, ^task_ref, :process, _, :killed}, @wait

    # The next Live takes the flow over before it takes the run asked of it.
    {:ok, %{"runId" => next}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})

    assert %{"status" => "failed", "error" => "The flow stopped during this run."} =
             run(flow_id, first)

    held(next)
  end

  # Regression: the flows' children restarting left runs that nothing ran showing as
  # going, and the flows that were on off until the MC restarted.
  test "when the flows' processes restart, what they ran ends and the flows that are on start" do
    {flow_id, a, _b} = two_sources()
    {:ok, _} = Flows.set_enabled(flow_id, true)
    {:ok, first} = Live.fire(flow_id, trigger(a, "k1"))
    task = held(first)

    # Killed outright, the Live leaves its run as going.
    task_ref = Process.monitor(task)
    Process.exit(live(flow_id), :kill)
    assert_receive {:DOWN, ^task_ref, :process, _, _}, @wait
    assert %{"status" => status} = run(flow_id, first)
    assert status in ~w(running waiting)

    tasks = Process.whereis(Flows.Tasks)
    tasks_ref = Process.monitor(tasks)
    Process.exit(tasks, :kill)
    assert_receive {:DOWN, ^tasks_ref, :process, _, _}, @wait

    # The supervisor answers once it has started its children again; the boot step
    # answers once it has started the flows.
    children = Supervisor.which_children(Flows.Supervisor)
    {_, start, _, _} = List.keyfind(children, {Flows.Boot, :start}, 0)
    :sys.get_state(start)

    assert %{"status" => "failed", "error" => "The MC's flows restarted during this run."} =
             run(flow_id, first)

    assert Enum.any?(Live.armed(:schedule), &match?({^flow_id, ^a, _}, &1))
    assert is_pid(live(flow_id))
  end

  # Regression: the supervisor's init/1 ended cut-off runs itself. An upgrade in place
  # calls it again from code_change/3 while the release handler holds the streams
  # suspended, so the write waited on them until the upgrade timed out, and the MC hung.
  test "an upgrade in place changes the supervisor's code while the flows' streams are suspended" do
    {flow_id, a, _b} = two_sources()
    {:ok, %{"runId" => first}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    held(first)

    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
    supervisor = Process.whereis(Flows.Supervisor)
    :ok = :sys.suspend(stream)
    :ok = :sys.suspend(supervisor)

    try do
      assert :ok = :sys.change_code(supervisor, Flows.Supervisor, :old, [], @wait)
    after
      :sys.resume(supervisor)
      :sys.resume(stream)
    end

    assert %{"status" => status} = run(flow_id, first)
    assert status in ~w(running waiting)
  end

  # Regression (review): a trigger armed as the flow was turned off still started it.
  test "a trigger the flow armed is refused once the flow is off; a run by hand is not" do
    {flow_id, a, _b} = two_sources()

    assert {:error, %{"message" => "The flow is turned off."}} =
             Live.fire(flow_id, trigger(a, "k1"))

    assert runs(flow_id) == []

    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    held(run_id)
  end

  # Regression (PR #2919 review): a Live that read its flow as on just before it was
  # turned off still appended an automatic run, after the flow went off.
  test "a trigger read as its flow is turned off is refused, not run after it" do
    {flow_id, a, _b} = two_sources()
    {:ok, _} = Flows.set_enabled(flow_id, true)
    live = live(flow_id)
    [{index, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.index())

    # The flows' index holds both reads until the Live has read the flow as on and the
    # turning off is the next thing it takes.
    1 = :erlang.trace(index, true, [:receive])
    :ok = :sys.suspend(index)
    fire = Task.async(fn -> Live.fire(flow_id, trigger(a, "k1")) end)

    assert_receive {:trace, ^index, :receive,
                    {:"$gen_call", {^live, _}, {:get, "flow", ^flow_id}}},
                   @wait

    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^index, :receive, {:"$gen_call", _, {:transact, :flow, _, _}}}, @wait
    :erlang.trace(index, false, [:receive])
    :ok = :sys.resume(index)

    assert {:error, %{"message" => "The flow is turned off."}} = Task.await(fire, @wait)
    assert {:ok, %{"enabled" => false}} = Task.await(off, @wait)
    assert runs(flow_id) == []

    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    held(run_id)
  end

  # Regression (PR #2919 review): the flows' index commits apart from the flow's stream,
  # so a turning off could commit after the append's own read of the flow and before
  # the append, and the run started on a flow already off. The read after the append
  # refuses it: no task starts and no receipt is written.
  test "a trigger whose flow turns off between the append's read and the append starts nothing" do
    {flow_id, a, _b} = two_sources()
    {:ok, _} = Flows.set_enabled(flow_id, true)
    live = live(flow_id)
    [{index, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.index())
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
    1 = :erlang.trace(Process.whereis(HalC2.Flows.Tasks), true, [:procs])
    1 = :erlang.trace(live, true, [:receive])
    1 = :erlang.trace(index, true, [:receive, :send])
    :ok = :sys.suspend(index)
    fire = Task.async(fn -> Live.fire(flow_id, trigger(a, "k1")) end)

    # The Live's own read, then the one the append's transaction makes, each as on.
    answer_read(index, live, flow_id, :suspended)
    answer_read(index, stream, flow_id, :running)

    # The turning off commits (its Live is told next) before the append does.
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :sync}}, @wait
    true = :erlang.resume_process(stream)

    assert {:error, %{"message" => "The flow is turned off."}} = Task.await(fire, @wait)
    assert {:ok, %{"enabled" => false}} = Task.await(off, @wait)

    # The Live is gone with its flow; its trace with it.
    for pid <- [Process.whereis(HalC2.Flows.Tasks), index], do: :erlang.trace(pid, false, [:all])

    refute_received {:trace, _, :spawn, _, _}
    assert Live.receipt(flow_id, "k1") == nil
    assert [%{"status" => "cancelled"}] = runs(flow_id)
  end

  # Regression (PR #2919 review): a turn event read under one turning on of its flow
  # started a run once the flow was turned off and on again between the append's read
  # and the append, on a flow on but not as the event was read under. The read after
  # the append refuses it as re-armed: no task starts and no receipt is written.
  test "a turn event whose flow turns off and on again before its append starts nothing" do
    {:ok, %{"id" => flow_id}} = Flows.create("Turns")
    t = node(flow_id, "trigger.turn", 0)
    hold = node(flow_id, "test.hold", 300)
    wire(flow_id, t, "event", hold, "value")
    {:ok, _} = Flows.set_enabled(flow_id, true)
    [activation] = Enum.filter(Live.activations(:turn), &(elem(&1, 0) == flow_id))

    trigger = %{
      node_id: t,
      activation: {{:activation, :turn}, activation},
      payload: %{"runId" => "r1", "threadId" => "t1", "status" => "completed"},
      key: "turn:#{t}:r1",
      summary: "Turn completed",
      coalesce: false
    }

    live = live(flow_id)
    [{index, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.index())
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
    1 = :erlang.trace(Process.whereis(HalC2.Flows.Tasks), true, [:procs])
    1 = :erlang.trace(live, true, [:receive])
    1 = :erlang.trace(index, true, [:receive, :send])
    :ok = :sys.suspend(index)
    fire = Task.async(fn -> Live.fire(flow_id, trigger) end)
    answer_read(index, live, flow_id, :suspended)
    answer_read(index, stream, flow_id, :running)

    # Off, then on again, each committed, before the append.
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :sync}}, @wait
    %{pid: on_pid} = on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)

    assert_receive {:trace, ^index, :send, {_, {:transacted, {:ok, %{"enabled" => true}}, _}},
                    ^on_pid},
                   @wait

    true = :erlang.resume_process(stream)

    assert {:error, :rearmed} = Task.await(fire, @wait)
    assert {:ok, _} = Task.await(off, @wait)
    assert {:ok, %{"enabled" => true}} = Task.await(on, @wait)

    for pid <- [Process.whereis(HalC2.Flows.Tasks), live, index],
        do: :erlang.trace(pid, false, [:all])

    refute_received {:trace, _, :spawn, _, _}
    assert Live.receipt(flow_id, "turn:#{t}:r1") == nil
    assert [%{"status" => "cancelled"}] = runs(flow_id)
  end

  # Regression (hal-c2/hal-c2#3016): the step of the turn-trigger property's
  # counterexample that went wrong. A run's status commits before its task answers the
  # Live, which then reads the flow again (`idle/1`) ahead of the next delivery's read;
  # the property took that read for the delivery's and held the index on the wrong
  # one. Here the run's end and a turn racing its flow's turning off interleave as
  # there: the turn is refused, leaving a cancelled record and no receipt, and the same
  # turn delivered once the flow is on again starts and completes its run.
  test "a turn read as its flow's last run ends and its flow turns off is refused, then runs once on" do
    {:ok, %{"id" => flow_id}} = Flows.create("Turns")
    t = node(flow_id, "trigger.turn", 0)
    hold = node(flow_id, "test.hold", 300)
    wire(flow_id, t, "event", hold, "value")
    {:ok, _} = Flows.set_enabled(flow_id, true)

    turn = fn run_id ->
      [activation] = activations(:turn, flow_id)

      %{
        node_id: t,
        activation: {{:activation, :turn}, activation},
        payload: %{"runId" => run_id, "threadId" => "t-#{run_id}", "status" => "completed"},
        key: "turn:#{t}:#{run_id}",
        summary: "Turn completed",
        coalesce: false
      }
    end

    {:ok, first} = Live.fire(flow_id, turn.("r2"))
    pid = held(first)

    live = live(flow_id)
    [{index, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.index())
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
    1 = :erlang.trace(live, true, [:receive])
    1 = :erlang.trace(index, true, [:receive, :send])
    :ok = :sys.suspend(index)

    # The run ends; the Live, taking its answer, reads the flow, and the next turn
    # waits behind that read.
    send(pid, :let_go)

    assert_receive {:trace, ^index, :receive,
                    {:"$gen_call", {^live, _}, {:get, "flow", ^flow_id}}},
                   @wait

    fire = Task.async(fn -> Live.fire(flow_id, turn.("r4")) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, _}}}, @wait

    # Answered in turn: the run's end, the turn's own read, the append's. The Live is
    # held while the index answers the run's end, so it cannot take the turn and have
    # its read answered before the index is held again.
    true = :erlang.suspend_process(live)
    :ok = :sys.resume(index)

    assert_receive {:trace, ^index, :send, {_, %{"enabled" => true}}, ^live}, @wait
    :ok = :sys.suspend(index)
    true = :erlang.resume_process(live)
    answer_read(index, live, flow_id, :suspended)
    answer_read(index, stream, flow_id, :running)

    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :sync}}, @wait
    true = :erlang.resume_process(stream)

    assert {:error, %{"message" => "The flow is turned off."}} = Task.await(fire, @wait)
    assert {:ok, %{"enabled" => false}} = Task.await(off, @wait)
    # The Live is gone with its flow; its trace with it.
    :erlang.trace(index, false, [:all])
    assert Live.receipt(flow_id, "turn:#{t}:r4") == nil

    {:ok, _} = Flows.set_enabled(flow_id, true)
    call = Task.async(fn -> Live.call(flow_id, turn.("r4")) end)
    send(held_next(), :let_go)
    assert {:ok, %{"id" => again}, _} = Task.await(call, @wait)
    assert Live.receipt(flow_id, "turn:#{t}:r4") == again

    assert %{"completed" => 2, "cancelled" => 1} =
             Enum.frequencies_by(runs(flow_id), & &1["status"])
  end

  # Regression (PR #2919 review): a refused run the store would not cancel crashed the
  # Live before it answered, and its crash clean-up missed the run, left queued. The
  # fire is answered, the run never starts, and the clean-up ends it.
  test "a refused run whose cancel fails is answered and ended by the Live's clean-up" do
    {flow_id, a, _b} = two_sources()
    {:ok, _} = Flows.set_enabled(flow_id, true)
    live = live(flow_id)
    ref = Process.monitor(live)
    [{index, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.index())
    [{stream, _}] = Registry.lookup(HalC2.Streams.Registry, Flows.stream_id(flow_id))
    1 = :erlang.trace(Process.whereis(HalC2.Flows.Tasks), true, [:procs])
    1 = :erlang.trace(live, true, [:receive])
    1 = :erlang.trace(index, true, [:receive, :send])
    1 = :erlang.trace(stream, true, [:receive])
    :ok = :sys.suspend(index)
    fire = Task.async(fn -> Live.fire(flow_id, trigger(a, "k1")) end)
    answer_read(index, live, flow_id, :suspended)
    answer_read(index, stream, flow_id, :running)
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :sync}}, @wait

    # The append commits; the Live's read after it waits on the index.
    :ok = :sys.suspend(index)

    assert_receive {:trace, ^stream, :receive,
                    {:"$gen_call", {^live, _}, {:transact, :flow, _, _}}},
                   @wait

    true = :erlang.resume_process(stream)

    assert_receive {:trace, ^index, :receive,
                    {:"$gen_call", {^live, _}, {:get, "flow", ^flow_id}}},
                   @wait

    # Its cancel reaches a stream that goes before answering it.
    :ok = :sys.suspend(stream)
    :ok = :sys.resume(index)

    assert_receive {:trace, ^stream, :receive,
                    {:"$gen_call", {^live, _}, {:transact, :flow, _, _}}},
                   @wait

    Process.exit(stream, :kill)

    assert {:error, %{"message" => "The flow is turned off."}} = Task.await(fire, @wait)
    assert_receive {:DOWN, ^ref, :process, _, {:not_cancelled, :exit, _}}, @wait
    Task.await(off, @wait)
    for pid <- [Process.whereis(HalC2.Flows.Tasks), index], do: :erlang.trace(pid, false, [:all])

    refute_received {:trace, _, :spawn, _, _}
    assert Live.receipt(flow_id, "k1") == nil
    assert [%{"status" => "failed"}] = runs(flow_id)
  end

  # Answers `from`'s read of the flow on the suspended, traced (`:receive` and `:send`)
  # index, then leaves `from` suspended and the index `:running`, or the other way round.
  defp answer_read(index, from, flow_id, leave) do
    assert_receive {:trace, ^index, :receive,
                    {:"$gen_call", {^from, tag}, {:get, "flow", ^flow_id}}},
                   @wait

    true = :erlang.suspend_process(from)
    :ok = :sys.resume(index)
    assert_receive {:trace, ^index, :send, {^tag, %{"enabled" => true}}, ^from}, @wait

    if leave == :suspended do
      :ok = :sys.suspend(index)
      true = :erlang.resume_process(from)
    end
  end

  # Regression (review): a run whose trigger was removed while it was queued skipped
  # every node and reported that it completed.
  test "a run whose trigger was removed before it ran fails saying so" do
    {flow_id, a, b} = two_sources()
    {:ok, %{"runId" => first}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => a})
    task = held(first)
    {:ok, %{"runId" => second}} = Flows.run_now(%{"flowId" => flow_id, "nodeId" => b})
    {:ok, _} = Flows.remove_nodes(%{"flowId" => flow_id, "nodeIds" => [b]})

    {:ok, _} = Flows.set_enabled(flow_id, true)
    waiter = Task.async(fn -> Live.call(flow_id, trigger(a, "k2")) end)
    send(task, :let_go)
    send(held_next(), :let_go)
    {:ok, _, _} = Task.await(waiter, @wait)

    assert %{
             "status" => "failed",
             "error" => "Its trigger was removed from the flow before it ran."
           } = run(flow_id, second)
  end

  # Regression (review): a node of a type the MC does not know raised in the run,
  # rather than failing the node.
  test "a node whose type the MC no longer knows fails, and the run with it" do
    {:ok, %{"id" => flow_id}} = Flows.create("Unknown")
    manual = node(flow_id, "trigger.manual", 0)
    fail = node(flow_id, "test.fail", 300)
    wire(flow_id, manual, "event", fail, "value")
    Application.put_env(:hal_c2, :flow_node_types, [])

    {:ok, run, _} = Live.call(flow_id, Map.put(trigger(manual, "k1"), :by_hand, true))

    assert %{"status" => "failed"} = run

    assert %{"status" => "failed", "error" => "There is no node type test.fail on this MC."} =
             run["nodes"][fail]
  end

  # Regression (review of #1955): a node whose outputs could not be written to the run's
  # file completed, so `flow.run.value` read nothing for it.
  test "a node whose outputs cannot be kept fails, and the run with it" do
    {:ok, %{"id" => flow_id}} = Flows.create("Unkept")
    manual = node(flow_id, "trigger.manual", 0)
    # A file where the runs' directory goes: no run's outputs can be written.
    dir = Path.join([HalC2.Paths.data_dir(), "flows", flow_id])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "runs"), "")

    {:ok, run, _} = Live.call(flow_id, Map.put(trigger(manual, "k1"), :by_hand, true))

    assert %{"status" => "failed"} = run

    assert %{"status" => "failed", "error" => "The flow's values could not be kept" <> _} =
             run["nodes"][manual]
  end

  # Regression (review): runs queued behind a long one stayed past the 20 kept.
  test "once runs end, the flow keeps its newest 20" do
    {flow_id, a, b} = two_sources()
    {:ok, _} = Flows.set_enabled(flow_id, true)
    {:ok, first} = Live.fire(flow_id, trigger(a, "k0"))
    task = held(first)
    Application.put_env(:hal_c2, :flow_test_hold, nil)

    for n <- 1..21, do: {:ok, _} = Live.fire(flow_id, %{trigger(b, "k#{n}") | coalesce: false})
    assert length(runs(flow_id)) == 22

    waiter = Task.async(fn -> Live.call(flow_id, %{trigger(b, "k22") | coalesce: false}) end)
    send(task, :let_go)
    {:ok, _, _} = Task.await(waiter, @wait)
    :sys.get_state(live(flow_id))

    assert length(runs(flow_id)) == 20
  end

  # Regression (#2140): a receipt went with its run, so a key delivered again once
  # twenty newer runs had ended (a Slack retry, say) started a second run.
  test "a key delivered again after its run was pruned starts nothing, for a week" do
    clock = :counters.new(1, [])

    Application.put_env(:hal_c2, :flow_github_clock, fn ->
      DateTime.from_unix!(1_800_000_000 + :counters.get(clock, 1))
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :flow_github_clock) end)

    {:ok, %{"id" => flow_id}} = Flows.create("Retried")
    manual = node(flow_id, "trigger.manual", 0)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    others = fn from ->
      for n <- from..(from + 20),
          do: {:ok, _, _} = Live.call(flow_id, trigger(manual, "other:#{n}"))

      # The Live has pruned once it answers again.
      :sys.get_state(live(flow_id))
    end

    {:ok, %{"id" => first}, _} = Live.call(flow_id, trigger(manual, "slack:C1:1"))
    others.(1)
    :counters.add(clock, 1, 6 * 86_400)
    others.(100)

    assert run(flow_id, first) == nil
    assert {:ok, ^first} = Live.fire(flow_id, trigger(manual, "slack:C1:1"))
    assert length(runs(flow_id)) == 20

    # Past the week, it goes as the next run is pruned, and the key starts anew.
    :counters.add(clock, 1, 2 * 86_400)
    {:ok, _, _} = Live.call(flow_id, trigger(manual, "other:200"))
    :sys.get_state(live(flow_id))
    assert {:ok, again} = Live.fire(flow_id, trigger(manual, "slack:C1:1"))
    refute again == first
  end

  # Regression (review): rename, delete and setEnabled answered `{}`, not the
  # contract's `FlowIdResult`.
  defp scheduled_trigger(node_id, key),
    do: %{
      node_id: node_id,
      payload: %{},
      key: key,
      summary: "On schedule",
      coalesce: true,
      by_hand: true
    }

  # Regression: a Live stopped (its supervisor's `:shutdown`) with a scheduled run's
  # call unread exited the caller like a run that failed, so the scheduled tasks'
  # timer counted it and a one-time task lost its only run.
  test "a Live that stops before taking a run answers not started, and nothing ran" do
    {flow_id, a, _b} = two_sources()
    test = self()
    on_exit(fn -> Application.delete_env(:hal_c2, :flow_live_before_take) end)

    Application.put_env(:hal_c2, :flow_live_before_take, fn pid ->
      send(test, {:taking, pid, self()})
      receive(do: (:go -> :ok))
    end)

    taker = Task.async(fn -> Live.take(flow_id, scheduled_trigger(a, "k1")) end)
    assert_receive {:taking, live, caller}, @wait
    Application.delete_env(:hal_c2, :flow_live_before_take)
    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    send(caller, :go)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, true}}}, @wait
    :erlang.trace(live, false, [:receive])
    :ok = DynamicSupervisor.terminate_child(Flows.Lives, live)

    assert Task.await(taker, @wait) == {:error, :not_started}
    assert runs(flow_id) == []
  end

  # A Live that took the run and then stopped may have begun it: the caller fails as
  # before, and firing the key again answers that run rather than start a second.
  test "a Live that stops after taking a run fails it, and its key runs nothing again" do
    {flow_id, a, _b} = two_sources()

    {caller, ref} =
      spawn_monitor(fn -> Live.take(flow_id, scheduled_trigger(a, "k1")) end)

    assert_receive {:flow_held, run_id, _hold}, @wait
    :ok = DynamicSupervisor.terminate_child(Flows.Lives, live(flow_id))

    assert_receive {:DOWN, ^ref, :process, ^caller, {:shutdown, {GenServer, :call, _}}},
                   @wait

    assert {:ok, ^run_id} = Live.take(flow_id, scheduled_trigger(a, "k1"))
    assert [%{"id" => ^run_id}] = runs(flow_id)
  end

  test "rename, setEnabled and delete answer the flow's id" do
    {:ok, %{"flowId" => id}} = Rpc.handle("create", %{"name" => "A"})
    assert {:ok, %{"flowId" => ^id}} = Rpc.handle("rename", %{"flowId" => id, "name" => "B"})

    assert {:ok, %{"flowId" => ^id}} =
             Rpc.handle("setEnabled", %{"flowId" => id, "enabled" => true})

    assert {:ok, %{"flowId" => ^id}} = Rpc.handle("delete", %{"flowId" => id})
  end

  # Regression (review): two flows offering one tool name listed it twice, and which
  # one ran depended on the registry's order.
  test "two flows offering one tool name list it once, and the one listed runs" do
    flows =
      for name <- ["One", "Two"] do
        {:ok, %{"id" => flow_id}} = Flows.create(name)
        tool = node(flow_id, "trigger.mcpTool", 0)
        hold = node(flow_id, "test.hold", 300)

        {:ok, _} =
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => tool,
            "config" => %{"name" => "digest"}
          })

        wire(flow_id, tool, "arguments", hold, "value")
        {:ok, _} = Flows.set_enabled(flow_id, true)
        flow_id
      end

    assert [%{"name" => "digest"}] = Flows.tools()

    waiter = Task.async(fn -> Flows.call_tool("digest", %{}) end)
    assert_receive {:flow_held, run_id, pid}, @wait
    send(pid, :let_go)
    Task.await(waiter, @wait)

    assert run(Enum.min(flows), run_id)
  end

  # Regression (PR #2919 review): a tool renamed while its flow's Live rebuilt kept its
  # old name routable, and a call matched to it started a run of the renamed node. The
  # call carries the registration it matched: refused, it looks its name up again and
  # finds no tool, while the new name runs.
  test "a tool call matched to a name its tool was renamed from starts no run" do
    {:ok, %{"id" => flow_id}} = Flows.create("Renamed tool")
    tool = node(flow_id, "trigger.mcpTool", 0)
    hold = node(flow_id, "test.hold", 300)
    config = %{"flowId" => flow_id, "nodeId" => tool}
    {:ok, _} = Flows.update_node(Map.put(config, "config", %{"name" => "digest"}))
    wire(flow_id, tool, "arguments", hold, "value")
    {:ok, _} = Flows.set_enabled(flow_id, true)
    live = live(flow_id)
    1 = :erlang.trace(live, true, [:receive])
    :ok = :sys.suspend(live)

    try do
      # Matched as `digest`, then the rename commits; both wait on the Live.
      call = Task.async(fn -> Flows.call_tool("digest", %{}) end)
      assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, true}}}, @wait

      rename =
        Task.async(fn ->
          Flows.update_node(Map.put(config, "config", %{"name" => "summarize"}))
        end)

      assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :rearm}}, @wait
      :ok = :sys.resume(live)

      assert Task.await(call, @wait) == nil
      assert {:ok, _} = Task.await(rename, @wait)
      refute_received {:flow_held, _, _}
      assert runs(flow_id) == []
    after
      :erlang.trace(live, false, [:all])
    end

    call = Task.async(fn -> Flows.call_tool("summarize", %{}) end)
    assert_receive {:flow_held, run_id, pid}, @wait
    send(pid, :let_go)
    assert {:ok, _} = Task.await(call, @wait)
    assert run(flow_id, run_id)["trigger"]["nodeId"] == tool
  end

  # Regression (PR #3026 review): a tool call queued behind another run kept only its
  # node, so a rename committed while it waited ran the renamed source with its
  # arguments. The queued run holds the call to the tool it matched and fails instead.
  test "a tool call queued behind a run, its tool renamed meanwhile, runs nothing" do
    {:ok, %{"id" => flow_id}} = Flows.create("Queued renamed tool")
    tool = node(flow_id, "trigger.mcpTool", 0)
    hold = node(flow_id, "test.hold", 300)
    config = %{"flowId" => flow_id, "nodeId" => tool}
    {:ok, _} = Flows.update_node(Map.put(config, "config", %{"name" => "digest"}))
    wire(flow_id, tool, "arguments", hold, "value")
    {:ok, _} = Flows.set_enabled(flow_id, true)
    live = live(flow_id)

    first = Task.async(fn -> Flows.call_tool("digest", %{"n" => 1}) end)
    assert_receive {:flow_held, first_run, first_pid}, @wait

    1 = :erlang.trace(live, true, [:receive])
    second = Task.async(fn -> Flows.call_tool("digest", %{"n" => 2}) end)

    try do
      assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, true}}}, @wait
    after
      :erlang.trace(live, false, [:all])
    end

    # Handled once the Live answers a call behind it: the second call waits, queued.
    assert [%{run_id: queued}] = :sys.get_state(live).queue
    {:ok, _} = Flows.update_node(Map.put(config, "config", %{"name" => "summarize"}))

    send(first_pid, :let_go)
    assert {:ok, _} = Task.await(first, @wait)

    assert {:error, "flow_failed", "The tool it was called as changed before it ran."} =
             Task.await(second, @wait)

    refute_received {:flow_held, _, _}
    assert %{"status" => "failed", "nodes" => nodes} = run(flow_id, queued)
    assert nodes == %{}
    assert run(flow_id, first_run)["status"] == "completed"

    # A call that still matches its tool runs as before.
    third = Task.async(fn -> Flows.call_tool("summarize", %{}) end)
    send(held_next(), :let_go)
    assert {:ok, _} = Task.await(third, @wait)
  end

  # Regression (PR #3026 review): a tool call refused as `:rearmed` looked its name up
  # again anywhere, so another flow offering the same name took its arguments. The
  # retry stays with the flow the call matched.
  test "a tool call refused as re-armed never reaches another flow offering its name" do
    [{first, first_tool}, {other, _}] =
      for name <- ["One", "Two"] do
        {:ok, %{"id" => flow_id}} = Flows.create(name)
        tool = node(flow_id, "trigger.mcpTool", 0)
        hold = node(flow_id, "test.hold", 300)

        {:ok, _} =
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => tool,
            "config" => %{"name" => "digest"}
          })

        wire(flow_id, tool, "arguments", hold, "value")
        {:ok, _} = Flows.set_enabled(flow_id, true)
        {flow_id, tool}
      end
      |> Enum.sort()

    live = live(first)
    1 = :erlang.trace(live, true, [:receive])
    :ok = :sys.suspend(live)

    try do
      # Matched to the first flow's `digest`, then its rename commits.
      call = Task.async(fn -> Flows.call_tool("digest", %{}) end)
      assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, true}}}, @wait

      rename =
        Task.async(fn ->
          Flows.update_node(%{
            "flowId" => first,
            "nodeId" => first_tool,
            "config" => %{"name" => "summarize"}
          })
        end)

      assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :rearm}}, @wait
      :ok = :sys.resume(live)

      assert Task.await(call, @wait) == nil
      assert {:ok, _} = Task.await(rename, @wait)
    after
      :erlang.trace(live, false, [:all])
    end

    refute_received {:flow_held, _, _}
    assert runs(first) == []
    assert runs(other) == []

    # A fresh call by that name now reaches the other flow.
    call = Task.async(fn -> Flows.call_tool("digest", %{}) end)
    assert_receive {:flow_held, run_id, pid}, @wait
    send(pid, :let_go)
    assert {:ok, _} = Task.await(call, @wait)
    assert run(other, run_id)
  end

  # Regression: a Live upgraded from before diffed trigger registrations has no
  # `:registrations` field in state, while already holding entries in `HalC2.Flows.Triggers`;
  # one from before activations holds its turn and page triggers without them.
  test "code_change/3 migrates :registrations from the registry and arms activations" do
    {:ok, %{"id" => flow_id}} = Flows.create("Upgrade registrations")
    turn_node = node(flow_id, "trigger.turn", 0)
    page_node = node(flow_id, "trigger.page", 0, 200)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    pid = live(flow_id)

    assert [{^flow_id, ^turn_node, turn_config}] =
             Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id))

    assert [{^flow_id, ^page_node, page_config}] =
             Enum.filter(Live.armed(:page), &(elem(&1, 0) == flow_id))

    # Simulate an older Live state that pre-dates `:registrations`, `:parked` and
    # activations.
    :sys.replace_state(pid, fn state ->
      Registry.unregister(HalC2.Flows.Triggers, {:activation, :turn})
      Registry.unregister(HalC2.Flows.Triggers, {:activation, :page})
      Map.drop(state, [:registrations, :parked])
    end)

    assert [] == activations(:turn, flow_id)

    :ok = :sys.suspend(pid)

    try do
      assert :ok = :sys.change_code(pid, Live, :old, [], @wait)
    after
      :sys.resume(pid)
    end

    # `:rearm`, sent by the upgrade, is handled before this.
    migrated = :sys.get_state(pid)
    assert migrated.parked == %{}

    assert [{:turn, {^flow_id, ^turn_node, ^turn_config}}] =
             Enum.filter(migrated.registrations, &match?({:turn, _}, &1))

    assert [{^flow_id, ^turn_node, ^turn_config}] =
             Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id))

    assert [{^flow_id, ^turn_node, ^turn_config, turn_id}] = activations(:turn, flow_id)
    assert [{^flow_id, ^page_node, ^page_config, page_id}] = activations(:page, flow_id)

    # New settings give the node a new activation; the other keeps its own.
    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow_id,
        "nodeId" => turn_node,
        "config" => %{"projectId" => "proj-migrated"}
      })

    assert [{^flow_id, ^page_node, ^page_config, ^page_id}] = activations(:page, flow_id)

    assert [{^flow_id, ^turn_node, %{"projectId" => "proj-migrated"}, new_turn_id}] =
             activations(:turn, flow_id)

    assert new_turn_id != turn_id

    {:ok, _} = Flows.remove_nodes(%{"flowId" => flow_id, "nodeIds" => [page_node]})

    assert [{^flow_id, ^turn_node, %{"projectId" => "proj-migrated"}}] =
             Enum.filter(Live.armed(:turn), &(elem(&1, 0) == flow_id))

    assert [] == Enum.filter(Live.armed(:page), &(elem(&1, 0) == flow_id))
    assert [] == activations(:page, flow_id)
  end

  # Regression (PR #2919 review): a trigger turned off and on again under the same
  # settings is a new activation, so an event read under the first starts nothing.
  test "a turn trigger turned off and on again gets a new activation that refuses old events" do
    {:ok, %{"id" => flow_id}} = Flows.create("Re-enabled activation")
    turn_node = node(flow_id, "trigger.turn", 0)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    assert [{^flow_id, ^turn_node, config, first} = before] = activations(:turn, flow_id)

    # An unchanged flow arms again under the same activation.
    :ok = GenServer.call(live(flow_id), :rearm)
    assert [^before] = activations(:turn, flow_id)

    {:ok, _} = Flows.set_enabled(flow_id, false)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    assert [{^flow_id, ^turn_node, ^config, second}] = activations(:turn, flow_id)
    assert second != first

    fire = fn activation ->
      Live.fire(flow_id, %{
        node_id: turn_node,
        activation: {{:activation, :turn}, activation},
        payload: %{},
        key: "turn:#{turn_node}:#{System.unique_integer([:positive])}",
        summary: "Test",
        coalesce: false
      })
    end

    assert {:error, :rearmed} = fire.(before)
    assert {:ok, run_id} = fire.({flow_id, turn_node, config, second})
    assert is_binary(run_id)

    # The same Live arming under a turning on it had not armed for (the flow went off
    # and on before it heard) mints one too.
    pid = live(flow_id)
    :sys.replace_state(pid, &%{&1 | armed: "an-earlier-turning-on"})
    :ok = GenServer.call(pid, :rearm)

    assert [{^flow_id, ^turn_node, ^config, third}] = activations(:turn, flow_id)
    assert third != second
    assert {:error, :rearmed} = fire.({flow_id, turn_node, config, second})
  end

  # Regression (PR #2919 review): an edit commits before its Live arms again
  # (`Flows.transact/2`), so an event read under a node's activation can reach the
  # Live after its node was removed or reconfigured but before the Live dropped the
  # activation. That event starts nothing; one for an unchanged node still does.
  # Neither does one whose node was edited and edited back (PR #2919 review): its
  # settings match the activation again, its revision does not.
  for edit <- [:removed, :reconfigured, :reverted] do
    test "a turn event for a trigger #{edit} before its Live arms again starts nothing" do
      {:ok, %{"id" => flow_id}} = Flows.create("Edited before rearm")
      edited = node(flow_id, "trigger.turn", 0)
      kept = node(flow_id, "trigger.page", 0, 200)
      {:ok, _} = Flows.set_enabled(flow_id, true)

      [edited_activation] = activations(:turn, flow_id)
      [kept_activation] = activations(:page, flow_id)

      fire = fn node_id, kind, activation ->
        trigger = %{
          node_id: node_id,
          activation: {{:activation, kind}, activation},
          payload: %{},
          key: "#{kind}:#{node_id}:#{System.unique_integer([:positive])}",
          summary: "Test",
          coalesce: false
        }

        {trigger.key, Task.async(fn -> Live.fire(flow_id, trigger) end)}
      end

      pid = live(flow_id)
      :ok = :sys.suspend(pid)
      :erlang.trace(pid, true, [:receive])
      {edited_key, edited_fire} = fire.(edited, :turn, edited_activation)
      assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, _}}, @wait
      {_kept_key, kept_fire} = fire.(kept, :page, kept_activation)
      assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, _}}, @wait

      {_, _, armed_config, _} = edited_activation

      configure = fn project_id ->
        Task.async(fn ->
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => edited,
            "config" => %{"projectId" => project_id}
          })
        end)
      end

      # Each edit commits, then waits on the suspended Live to arm again.
      changes =
        case unquote(edit) do
          :removed ->
            [
              Task.async(fn ->
                Flows.remove_nodes(%{"flowId" => flow_id, "nodeIds" => [edited]})
              end)
            ]

          :reconfigured ->
            [configure.("proj-elsewhere")]

          :reverted ->
            first = configure.("proj-elsewhere")
            assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, :rearm}}, @wait
            [first, configure.(armed_config["projectId"])]
        end

      assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, :rearm}}, @wait
      :erlang.trace(pid, false, [:receive])
      :ok = :sys.resume(pid)

      assert {:error, :rearmed} = Task.await(edited_fire)
      assert {:ok, run_id} = Task.await(kept_fire)
      assert is_binary(run_id)
      for change <- changes, do: {:ok, _} = Task.await(change)
      assert Live.receipt(flow_id, edited_key) == nil
    end
  end

  test "a node's revision moves with its type, settings and visibility, not its label or place" do
    {:ok, %{"id" => flow_id}} = Flows.create("Node revisions")
    id = node(flow_id, "trigger.turn", 0)

    revision = fn ->
      StreamState.get(Streams.state(Flows.stream_id(flow_id)), "flowNode")[id]["revision"]
    end

    added = revision.()
    assert is_binary(added)

    {:ok, _} = Flows.update_node(%{"flowId" => flow_id, "nodeId" => id, "label" => "Renamed"})

    {:ok, _} =
      Flows.move_nodes(%{
        "flowId" => flow_id,
        "moves" => [%{"nodeId" => id, "position" => %{"x" => 40, "y" => 40}}]
      })

    assert revision.() == added

    {:ok, _} =
      Flows.update_node(%{"flowId" => flow_id, "nodeId" => id, "config" => %{"projectId" => "p"}})

    edited = revision.()
    assert edited not in [nil, added]

    {:ok, _} =
      Flows.update_node(%{"flowId" => flow_id, "nodeId" => id, "config" => %{"projectId" => nil}})

    assert revision.() not in [nil, added, edited]
  end

  defp activations(kind, flow_id),
    do: Enum.filter(Live.activations(kind), &(elem(&1, 0) == flow_id))

  defp trigger(node_id, key),
    do: %{node_id: node_id, payload: %{}, key: key, summary: "Test", coalesce: true}

  defp held_next do
    assert_receive {:flow_held, _, pid}, @wait
    pid
  end
end
