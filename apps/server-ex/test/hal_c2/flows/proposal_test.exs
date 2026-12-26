defmodule HalC2.Flows.ProposalTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.{Run, State}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # Every wait is for a patch on the flow's stream; this only bounds a failing test.
  @wait 10_000

  # Tells the test what value it was given.
  defmodule Probe do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.probe",
        "label" => "Probe",
        "description" => "Says what it got.",
        "category" => "effect",
        "role" => "sink",
        "inputs" => [input("value", "Value", "any")],
        "outputs" => [],
        "config" => []
      })
    end

    @impl true
    def run(inputs, _config, _ctx) do
      send(Application.get_env(:hal_c2, :flow_test_probe), {:probed, inputs["value"]})
      {:ok, %{}}
    end
  end

  # Tells the test whether a person approved what its value came from.
  defmodule Witness do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.witness",
        "label" => "Witness",
        "description" => "Says whether its value was approved.",
        "category" => "effect",
        "role" => "sink",
        "inputs" => [input("value", "Value", "any")],
        "outputs" => [],
        "config" => []
      })
    end

    @impl true
    def run(_inputs, _config, ctx) do
      send(Application.get_env(:hal_c2, :flow_test_probe), {:approved?, ctx.approved?.("value")})
      {:ok, %{}}
    end
  end

  # An effect that answers with text built from what it was given, and a count. It fails,
  # raises or throws with that text in its words, as its settings say.
  defmodule Post do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.post",
        "label" => "Post",
        "description" => "Posts what it got.",
        "category" => "effect",
        "role" => "step",
        "inputs" => [input("value", "Value", "any")],
        "outputs" => [output("url", "Address", "text"), output("count", "Count", "number")],
        "config" => [setting("how", "How", "string")]
      })
    end

    @impl true
    def own_outputs, do: ["count"]

    @impl true
    def run(inputs, config, _ctx) do
      said = "https://example.test/" <> inputs["value"]["body"]
      send(Application.get_env(:hal_c2, :flow_test_probe), {:posted, said})

      case config["how"] do
        "fail" -> {:error, "Could not post #{said}"}
        "raise" -> raise said
        "throw" -> throw(said)
        _ -> {:ok, %{"url" => said, "count" => 1}}
      end
    end
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)

    Application.put_env(
      :hal_c2,
      :flow_node_types,
      HalC2.Test.FlowNodes.modules() ++ [Probe, Witness, Post]
    )

    Application.put_env(:hal_c2, :flow_test_probe, self())

    on_exit(fn ->
      Application.delete_env(:hal_c2, :flow_node_types)
      Application.delete_env(:hal_c2, :flow_test_probe)
    end)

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

  defp node(flow_id, type, config \\ %{}) do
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

  # Regression (CodeRabbit on #3023): `memory.save` trusted anything a proposal fed as a
  # person's approval, though a proposal set to apply passes its value on unasked.
  test "a node knows its value was approved only when a person decided so in this run" do
    {:ok, %{"id" => flow_id}} = Flows.create("Witnessed")
    trigger = node(flow_id, "trigger.manual")
    proposal = node(flow_id, "proposal")
    witness = node(flow_id, "test.witness")
    wire(flow_id, trigger, "event", proposal, "value")
    wire(flow_id, proposal, "approved", witness, "value")
    flow = %{flow: flow_id, proposal: proposal}

    run_id = waiting(flow)
    assert {:ok, %{}} = decide(flow, run_id, "approved")
    assert ended(flow_id, run_id)["status"] == "completed"
    assert_received {:approved?, true}

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow_id,
        "nodeId" => proposal,
        "config" => %{"apply" => true}
      })

    {:ok, %{"runId" => applied}} = Flows.run_now(%{"flowId" => flow_id})
    assert ended(flow_id, applied)["status"] == "completed"
    assert_received {:approved?, false}
  end

  # Regression (CodeRabbit on #3023): with two feeders on one input, a node took its
  # value from the first that completed but counted any approved proposal among them as
  # approving it, so an unreviewed value passed as a person's choice.
  test "a node's value counts as approved only when the approved proposal is what supplied it" do
    {:ok, %{"id" => flow_id}} = Flows.create("Two feeders")
    trigger = node(flow_id, "trigger.manual")
    proposal = node(flow_id, "proposal")
    witness = node(flow_id, "test.witness")
    wire(flow_id, trigger, "event", proposal, "value")
    wire(flow_id, proposal, "approved", witness, "value")
    wire(flow_id, trigger, "event", witness, "value")
    flow = %{flow: flow_id, proposal: proposal}

    run_id = waiting(flow)
    assert {:ok, %{}} = decide(flow, run_id, "approved")
    assert ended(flow_id, run_id)["status"] == "completed"
    assert_received {:approved?, false}
  end

  # Regression (#2202): a run waiting on a proposal kept frames of `Run` and
  # `Nodes.Proposal` on its process's stack, so a release upgrade that changed either
  # module a second time refused (`{:old_processes, M}`) for as long as it waited.
  test "a run waiting on a proposal holds no process on the code it waits in" do
    flow = branching()
    run_id = waiting(flow)
    [{live, _}] = Registry.lookup(Flows.Registry, flow.flow)
    [{pid, _}] = Registry.lookup(Flows.Registry, {:run, flow.flow, run_id})
    # The run shows "waiting" before it tells its Live (`Live.waits/2`), and may wait
    # on the stream's reply then; once it hibernates it has parked, and that message is
    # in the Live's mailbox ahead of this call.
    hibernated(pid)
    assert Map.has_key?(:sys.get_state(live).parked, run_id)

    for module <- [Run, Flows.Nodes.Proposal] do
      {^module, binary, file} = :code.get_object_code(module)
      {:module, ^module} = :code.load_binary(module, file, binary)
      assert for(p <- Process.list(), :erlang.check_process_code(p, module), do: p) == []
      assert :code.soft_purge(module)
    end

    # The keys it took stay its own, and the decision wakes it on the new code.
    assert {:ok, %{}} = decide(flow, run_id, "approved")
    run = ended(flow.flow, run_id)
    assert run["status"] == "completed"
    assert run["nodes"][flow.approved]["status"] == "completed"
  end

  # Once `pid` hibernates, the one wait a parked run makes (`Run.parked/3`).
  defp hibernated(pid, tries \\ 10_000) do
    cond do
      Process.info(pid, :current_function) == {:current_function, {:erlang, :hibernate, 3}} ->
        :ok

      tries == 0 ->
        flunk("the run's process did not park")

      true ->
        hibernated(pid, :erlang.yield() && tries - 1)
    end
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
    live = :sys.get_state(live)
    assert match?(%{run_id: ^run_id}, live.running) or Map.has_key?(live.parked, run_id)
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

  # Regression guard: a resumed run walked the flow as it was then, so a proposal set
  # to apply while it waited approved without reading the rejection recorded meanwhile.
  test "a decision recorded while the MC was down stands, whatever the proposal was set to since" do
    flow = branching()
    run_id = waiting(flow)

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => flow.flow,
               "nodeId" => flow.proposal,
               "config" => %{"apply" => true}
             })

    :ok = stop_supervised(Flows.Supervisor)
    assert {:ok, _} = Run.decide(flow.flow, run_id, flow.proposal, "rejected")
    start_supervised!(Flows.Supervisor)

    run = ended(flow.flow, run_id)
    assert run["nodes"][flow.proposal]["decision"] == "rejected"
    assert run["nodes"][flow.rejected]["status"] == "completed"
    assert run["nodes"][flow.approved]["status"] == "skipped"
  end

  # Regression guard: a resumed run read its values back from what `flow.run.value`
  # keeps, each cut to 256 KiB, so a large value went on as a cut string.
  test "a resumed run goes on with its values whole, however large" do
    {:ok, %{"id" => flow_id}} = Flows.create("Large")
    trigger = node(flow_id, "trigger.manual")
    proposal = node(flow_id, "proposal")
    probe = node(flow_id, "test.probe")
    wire(flow_id, trigger, "event", proposal, "value")
    wire(flow_id, proposal, "approved", probe, "value")

    event = %{"body" => String.duplicate("ab\"c", 100_000), "count" => 3}
    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "inputs" => event})
    await(flow_id, run_id, &Run.proposal_waits?/1)

    :ok = stop_supervised(Flows.Supervisor)
    assert {:ok, _} = Run.decide(flow_id, run_id, proposal, "approved")
    start_supervised!(Flows.Supervisor)

    assert ended(flow_id, run_id)["status"] == "completed"
    assert_received {:probed, ^event}
  end

  # A flow that does not keep its trigger's values hands them on within the run, writes
  # none to its outputs or checkpoint, and a run taken up after a restart cannot read
  # them back from a manual trigger, so the node that needs one fails saying why. The
  # proposal asks in its own words: what a person reads to decide is kept.
  describe "a flow that does not keep its trigger's values" do
    setup do
      {:ok, %{"id" => flow_id}} = Flows.create("Secret")
      {:ok, _} = Flows.set_keep_trigger_values(flow_id, false)
      trigger = node(flow_id, "trigger.manual")
      proposal = node(flow_id, "proposal", %{"text" => "Announce it?"})
      probe = node(flow_id, "test.probe")
      wire(flow_id, trigger, "event", proposal, "value")
      wire(flow_id, proposal, "approved", probe, "value")

      event = %{"body" => "our launch date is secret"}
      {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "inputs" => event})
      await(flow_id, run_id, &Run.proposal_waits?/1)

      stored =
        JSON.encode!([
          State.outputs(flow_id, run_id),
          State.checkpoint(flow_id, run_id),
          StreamState.get(Streams.state(Flows.stream_id(flow_id)), "flowRun")[run_id]
        ])

      refute stored =~ "launch date"
      %{flow_id: flow_id, run_id: run_id, proposal: proposal, event: event}
    end

    test "a decision while its run waits hands the value on", ctx do
      assert {:ok, %{}} =
               decide(%{flow: ctx.flow_id, proposal: ctx.proposal}, ctx.run_id, "approved")

      assert ended(ctx.flow_id, ctx.run_id)["status"] == "completed"
      event = ctx.event
      assert_receive {:probed, ^event}, @wait
      refute JSON.encode!(State.outputs(ctx.flow_id, ctx.run_id)) =~ "launch date"
    end

    test "a run taken up after a restart fails the node that needs the value", ctx do
      :ok = stop_supervised(Flows.Supervisor)
      assert {:ok, _} = Run.decide(ctx.flow_id, ctx.run_id, ctx.proposal, "approved")
      start_supervised!(Flows.Supervisor)

      run = ended(ctx.flow_id, ctx.run_id)
      assert run["status"] == "failed"
      assert run["nodes"][ctx.proposal]["error"] =~ "does not keep its trigger's values"
      refute_received {:probed, _}
    end
  end

  # Issue #3129: what a node made of the trigger's values holds them as much as they do,
  # so it is not stored either, wherever it would show.
  describe "what a node builds from a trigger's values the flow does not keep" do
    @secret "the launch is in May"

    setup do
      {:ok, %{"id" => flow_id}} = Flows.create("Builds")
      {:ok, _} = Flows.set_keep_trigger_values(flow_id, false)
      %{flow_id: flow_id, trigger: at(flow_id, "trigger.manual", %{}, 0)}
    end

    defp at(flow_id, type, config, y) do
      {:ok, node} =
        Flows.add_node(%{
          "flowId" => flow_id,
          "type" => type,
          "position" => %{"x" => 0, "y" => y},
          "config" => config
        })

      node["id"]
    end

    defp fire(flow_id) do
      inputs = %{"body" => @secret}
      {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "inputs" => inputs})
      run_id
    end

    defp holds_secret?(text), do: String.contains?(text, @secret)

    defp all_stored(flow_id, run_id) do
      JSON.encode!([
        State.outputs(flow_id, run_id),
        State.checkpoint(flow_id, run_id),
        StreamState.get(Streams.state(Flows.stream_id(flow_id)), "flowRun")[run_id]
      ])
    end

    test "an effect's text is lost to a restart, its count is not, and it runs once", ctx do
      %{flow_id: flow_id, trigger: trigger} = ctx
      post = at(flow_id, "test.post", %{}, 1)
      proposal = at(flow_id, "proposal", %{"text" => "Go on?"}, 2)
      url = at(flow_id, "test.probe", %{}, 3)
      wire(flow_id, trigger, "event", post, "value")
      wire(flow_id, post, "count", proposal, "value")
      wire(flow_id, post, "url", url, "value")
      probe = at(flow_id, "test.probe", %{}, 4)
      wire(flow_id, proposal, "approved", probe, "value")

      # Both probes are placed below the proposal, so wait their turn behind it.
      run_id = fire(flow_id)
      await(flow_id, run_id, &Run.proposal_waits?/1)
      refute holds_secret?(all_stored(flow_id, run_id)), "the run stored the value"
      assert State.output(flow_id, run_id, post, "count")["value"] == 1

      :ok = stop_supervised(Flows.Supervisor)
      assert {:ok, _} = Run.decide(flow_id, run_id, proposal, "approved")
      start_supervised!(Flows.Supervisor)

      run = ended(flow_id, run_id)
      assert run["status"] == "failed"
      assert run["nodes"][url]["error"] =~ "does not keep its trigger's values"
      assert run["nodes"][probe]["status"] == "completed"
      assert_received {:probed, 1}
      assert_received {:posted, _}
      refute_received {:posted, _}
      refute_received {:probed, _}
      refute holds_secret?(all_stored(flow_id, run_id)), "the run stored the value"
    end

    for how <- ~w(fail raise throw) do
      test "a node's own words as it ends in a #{how} are not stored", ctx do
        %{flow_id: flow_id, trigger: trigger} = ctx
        post = at(flow_id, "test.post", %{"how" => unquote(how)}, 1)
        wire(flow_id, trigger, "event", post, "value")

        {run, log} =
          ExUnit.CaptureLog.with_log(fn ->
            run_id = fire(flow_id)
            ended(flow_id, run_id)
          end)

        assert run["status"] == "failed"
        refute holds_secret?(all_stored(flow_id, run["id"])), "the run stored the value"
        refute holds_secret?(log), "the log shows the value"
        assert run["nodes"][post]["error"] =~ "a value this flow does not keep"
      end
    end

    test "a proposal shows its text while it waits, and not once it is decided", ctx do
      %{flow_id: flow_id, trigger: trigger} = ctx
      proposal = at(flow_id, "proposal", %{"text" => "Announce {{body}}?"}, 1)
      wire(flow_id, trigger, "event", proposal, "value")

      run_id = fire(flow_id)
      run = await(flow_id, run_id, &Run.proposal_waits?/1)
      assert run["nodes"][proposal]["proposal"] == "Announce #{@secret}?"
      checkpoint = JSON.encode!(State.checkpoint(flow_id, run_id))
      refute holds_secret?(checkpoint), "the checkpoint holds the value"

      assert {:ok, _} = decide(%{flow: flow_id, proposal: proposal}, run_id, "approved")
      assert ended(flow_id, run_id)["status"] == "completed"
      refute holds_secret?(all_stored(flow_id, run_id)), "the run stored the value"
    end

    test "a run that crashes says neither on its receipt nor in the log what it held", ctx do
      %{flow_id: flow_id, trigger: trigger} = ctx
      proposal = at(flow_id, "proposal", %{"text" => "Go on?"}, 1)
      wire(flow_id, trigger, "event", proposal, "value")
      run_id = fire(flow_id)
      await(flow_id, run_id, &Run.proposal_waits?/1)

      run = Run.crashed(flow_id, run_id, {%RuntimeError{message: @secret}, []})
      assert run["status"] == "failed"
      refute holds_secret?(JSON.encode!(run)), "the receipt holds the value"

      # A Live that crashes logs its state and the message it was on.
      trigger = %{node_id: trigger, key: "manual:1", summary: "By hand", payload: @secret}

      status =
        Flows.Live.format_status(%{
          state: %{queue: [%{run_id: run_id, payload: @secret}]},
          message: {:fire, trigger, true}
        })

      refute holds_secret?(inspect(status)), "a crash's log shows the value"
      exit = {:timeout, {GenServer, :call, [self(), {:fire, trigger, false}, 5_000]}}
      refute holds_secret?(Flows.Live.exit_text(exit)), "the error shows the value"
    end
  end

  # A tool answer that answered with the trigger's value, before its run waited, has
  # nothing to answer with once a restart took the value it did not keep: it fails as
  # any node that reads a lost value does, rather than the run answering empty. Its
  # proposal read only kept values, so the run would complete but for it.
  test "a run taken up after a restart fails a tool answer whose value it did not keep" do
    {:ok, %{"id" => flow_id}} = Flows.create("Secret answer")
    {:ok, _} = Flows.set_keep_trigger_values(flow_id, false)

    # Placed top to bottom, so the tool answer runs before the proposal waits.
    add = fn type, config, y ->
      {:ok, node} =
        Flows.add_node(%{
          "flowId" => flow_id,
          "type" => type,
          "position" => %{"x" => 0, "y" => y},
          "config" => config
        })

      node["id"]
    end

    trigger = add.("trigger.manual", %{}, 0)
    answer = add.("tool.answer", %{}, 1)
    # Reads nothing of the trigger's, so what it says is kept.
    template = add.("text.template", %{"template" => "Fix it"}, 2)
    proposal = add.("proposal", %{"text" => "Fix it?"}, 3)
    probe = add.("test.probe", %{}, 4)
    wire(flow_id, trigger, "event", answer, "value")
    wire(flow_id, template, "text", proposal, "value")
    wire(flow_id, proposal, "approved", probe, "value")

    event = %{"body" => "our launch date is secret"}
    {:ok, %{"runId" => run_id}} = Flows.run_now(%{"flowId" => flow_id, "inputs" => event})
    await(flow_id, run_id, &Run.proposal_waits?/1)
    checkpoint = State.checkpoint(flow_id, run_id)
    assert checkpoint["answer"] == nil
    refute JSON.encode!(checkpoint) =~ "launch date"

    :ok = stop_supervised(Flows.Supervisor)
    assert {:ok, _} = Run.decide(flow_id, run_id, proposal, "approved")
    start_supervised!(Flows.Supervisor)

    run = ended(flow_id, run_id)
    assert run["status"] == "failed"
    assert run["nodes"][answer]["status"] == "failed"
    assert run["nodes"][answer]["error"] =~ "does not keep its trigger's values"
    assert run["nodes"][proposal]["status"] == "completed"
    assert_receive {:probed, "Fix it"}, @wait
  end

  # Regression guard: with no Live (an off flow's, gone while its run waited), a cancel
  # answered ok and changed nothing, so the next boot or decision took the run up again.
  test "a run waiting on a proposal, cancelled while its flow has no Live, stays cancelled" do
    flow = branching()
    run_id = waiting(flow)

    [{live, _}] = Registry.lookup(Flows.Registry, flow.flow)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, @wait

    assert {:ok, %{}} = Flows.cancel_run(%{"flowId" => flow.flow, "runId" => run_id})
    assert ended(flow.flow, run_id)["status"] == "cancelled"

    assert {:error, _} = decide(flow, run_id, "approved")
    :ok = stop_supervised(Flows.Supervisor)
    start_supervised!(Flows.Supervisor)
    booted()

    run = StreamState.get(Streams.state(Flows.stream_id(flow.flow)), "flowRun")[run_id]
    assert run["status"] == "cancelled"
    assert run["nodes"][flow.approved]["status"] == "skipped"
    assert Registry.lookup(Flows.Registry, flow.flow) == []
  end

  # Regression guard: a decision is kept before the flow's Live starts, so a Live that
  # cannot start must not turn the kept decision into an error.
  test "a decision is answered ok though the flow's Live cannot start" do
    flow = branching()
    run_id = waiting(flow)

    [{live, _}] = Registry.lookup(Flows.Registry, flow.flow)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, @wait

    # Lives cannot start while their supervisor is gone.
    :ok = Supervisor.terminate_child(Flows.Supervisor, Flows.Lives)

    assert {:ok, %{}} = decide(flow, run_id, "approved")

    assert StreamState.get(Streams.state(Flows.stream_id(flow.flow)), "flowRun")[run_id][
             "nodes"
           ][flow.proposal]["decision"] == "approved"
  end

  # Once the flows' boot step has started the flows it starts: it does so in a continue,
  # which the step's state call waits behind.
  # Regression (#2200): a run waiting on a proposal held its flow's turn, so the flow's
  # next run stayed queued until a person decided the first.
  test "runs of one flow wait on their proposals at once, and each goes on as decided" do
    flow = branching()
    first = waiting(flow)
    second = waiting(flow)

    assert Run.proposal_waits?(await(flow.flow, first, & &1))
    assert {:ok, %{}} = decide(flow, second, "rejected")
    assert ended(flow.flow, second)["nodes"][flow.rejected]["status"] == "completed"
    assert Run.proposal_waits?(await(flow.flow, first, & &1))

    assert {:ok, %{}} = decide(flow, first, "approved")
    assert ended(flow.flow, first)["nodes"][flow.approved]["status"] == "completed"
  end

  test "a run that gave up its turn to wait on a proposal is still cancelled" do
    flow = branching()
    first = waiting(flow)
    second = waiting(flow)

    assert {:ok, %{}} = Flows.cancel_run(%{"flowId" => flow.flow, "runId" => first})
    assert ended(flow.flow, first)["status"] == "cancelled"
    assert Run.proposal_waits?(await(flow.flow, second, & &1))
    assert {:error, _} = decide(flow, first, "approved")
  end

  test "runs of one flow waiting on proposals across a restart each wait again, at once" do
    flow = branching()
    runs = for _ <- 1..3, do: waiting(flow)

    :ok = stop_supervised(Flows.Supervisor)
    start_supervised!(Flows.Supervisor)
    booted()

    for run_id <- runs,
        do: assert(Run.proposal_waits?(await(flow.flow, run_id, &(&1["status"] == "waiting"))))

    [{live, _}] = Registry.lookup(Flows.Registry, flow.flow)
    :sys.get_state(live)

    for run_id <- Enum.reverse(runs) do
      assert {:ok, %{}} = decide(flow, run_id, "approved")
      assert ended(flow.flow, run_id)["status"] == "completed"
    end
  end

  defp booted do
    for {{HalC2.Flows.Boot, :start}, pid, _, _} <- Supervisor.which_children(Flows.Supervisor),
        do: :sys.get_state(pid)
  end
end
