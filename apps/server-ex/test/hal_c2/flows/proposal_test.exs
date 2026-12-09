defmodule HalC2.Flows.ProposalTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.Run

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # Every wait is for a patch on the flow's stream; this only bounds a failing test.
  @wait 10_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :flow_node_types, HalC2.Test.FlowNodes.modules())
    on_exit(fn -> Application.delete_env(:hal_c2, :flow_node_types) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    :ok
  end

  # A manual trigger feeds a proposal, whose "approved" and "rejected" outputs each
  # feed a template.
  defp branching do
    {:ok, %{"id" => flow_id}} = Flows.create("Proposals")
    trigger = node(flow_id, "trigger.manual")
    proposal = node(flow_id, "proposal")
    approved = node(flow_id, "text.template")
    rejected = node(flow_id, "text.template")
    wire(flow_id, trigger, "event", proposal, "value")
    wire(flow_id, proposal, "approved", approved, "variables")
    wire(flow_id, proposal, "rejected", rejected, "variables")
    %{flow: flow_id, proposal: proposal, approved: approved, rejected: rejected}
  end

  defp node(flow_id, type) do
    {:ok, node} =
      Flows.add_node(%{"flowId" => flow_id, "type" => type, "position" => %{"x" => 0, "y" => 0}})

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

  defp waiting(%{flow: flow_id}) do
    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id})
    await(flow_id, run_id, &Run.proposal_waits?/1)
    run_id
  end

  # The run once `done?` holds for it, as the flow's stream says.
  defp await(flow_id, run_id, done?) do
    stream = Flows.stream_id(flow_id)
    :ok = Streams.watch(stream, self())
    deadline = System.monotonic_time(:millisecond) + @wait
    await(stream, run_id, done?, deadline)
  end

  defp await(stream, run_id, done?, deadline) do
    run = StreamState.get(Streams.state(stream), "flowRun")[run_id]

    if run && done?.(run) do
      run
    else
      receive do
        {:hal_c2_stream, ^stream, _} -> await(stream, run_id, done?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("the run did not get there: #{inspect(run)}")
      end
    end
  end

  defp ended(flow_id, run_id),
    do: await(flow_id, run_id, &(&1["status"] in ~w(completed failed cancelled)))

  defp decide(flow, run_id, decision) do
    Flows.decide_run(%{
      "flowId" => flow.flow,
      "runId" => run_id,
      "nodeId" => flow.proposal,
      "decision" => decision
    })
  end

  test "a rejected proposal runs its rejected branch and skips the approved one" do
    flow = branching()
    run_id = waiting(flow)

    assert {:ok, %{}} = decide(flow, run_id, "rejected")

    run = ended(flow.flow, run_id)
    assert run["status"] == "completed"
    assert run["nodes"][flow.proposal]["decision"] == "rejected"
    assert run["nodes"][flow.rejected]["status"] == "completed"
    assert run["nodes"][flow.approved]["status"] == "skipped"
  end

  test "a proposal is decided once, and only while its node waits on it" do
    flow = branching()
    run_id = waiting(flow)

    assert {:error, _} = decide(%{flow | proposal: flow.approved}, run_id, "approved")
    assert {:error, _} = decide(flow, run_id, "maybe")
    assert {:ok, %{}} = decide(flow, run_id, "approved")
    assert {:error, _} = decide(flow, run_id, "rejected")

    run = ended(flow.flow, run_id)
    assert run["nodes"][flow.proposal]["decision"] == "approved"
    assert run["nodes"][flow.approved]["status"] == "completed"
    assert run["nodes"][flow.rejected]["status"] == "skipped"
  end

  # Regression guard for the one wait a restart keeps: the flows' processes stop with
  # the run waiting, the person decides while they are down, and the run goes on with
  # that decision once they are back, for a flow that is off as much as one that is on.
  test "a run waiting on a proposal outlives a restart and goes on with the decision" do
    flow = branching()
    run_id = waiting(flow)

    :ok = stop_supervised(Flows.Supervisor)

    assert Run.proposal_waits?(
             StreamState.get(Streams.state(Flows.stream_id(flow.flow)), "flowRun")[run_id]
           )

    assert {:ok, _} = Run.decide(flow.flow, run_id, flow.proposal, "approved")

    start_supervised!(Flows.Supervisor)

    run = ended(flow.flow, run_id)
    assert run["status"] == "completed"
    assert run["nodes"][flow.approved]["status"] == "completed"
    assert run["nodes"][flow.rejected]["status"] == "skipped"
  end

  test "a run waiting on a proposal still waits after a restart, and a decision then ends it" do
    flow = branching()
    run_id = waiting(flow)

    :ok = stop_supervised(Flows.Supervisor)
    start_supervised!(Flows.Supervisor)
    booted()

    # Taken up again: the flow's Live runs it, waiting on the proposal.
    assert [{live, _}] = Registry.lookup(Flows.Registry, flow.flow)
    assert %{running: %{run_id: ^run_id}} = :sys.get_state(live)
    assert Run.proposal_waits?(await(flow.flow, run_id, &(&1["status"] == "waiting")))

    assert {:ok, %{}} = decide(flow, run_id, "rejected")
    assert ended(flow.flow, run_id)["nodes"][flow.rejected]["status"] == "completed"
  end

  # Regression guard for what the proposal property found: a Live that crashed ended
  # the run it waited on, where a restart kept it.
  test "a run waiting on a proposal outlives its Live crashing, and a decision then ends it" do
    flow = branching()
    run_id = waiting(flow)

    [{live, _}] = Registry.lookup(Flows.Registry, flow.flow)
    ref = Process.monitor(live)
    catch_exit(GenServer.call(live, :no_such_call))
    assert_receive {:DOWN, ^ref, :process, _, _}, @wait

    assert Run.proposal_waits?(
             StreamState.get(Streams.state(Flows.stream_id(flow.flow)), "flowRun")[run_id]
           )

    assert {:ok, %{}} = decide(flow, run_id, "approved")
    run = ended(flow.flow, run_id)
    assert run["status"] == "completed"
    assert run["nodes"][flow.approved]["status"] == "completed"
  end

  # Once the flows' boot step has started the flows it starts: it does so in a continue,
  # which the step's state call waits behind.
  defp booted do
    for {{HalC2.Flows.Boot, :start}, pid, _, _} <- Supervisor.which_children(Flows.Supervisor),
        do: :sys.get_state(pid)
  end
end
