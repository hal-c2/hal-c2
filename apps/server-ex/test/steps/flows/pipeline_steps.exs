defmodule HalC2.Steps.Flows.Pipeline do
  @moduledoc """
  Steps for the plugin flows Rule "Agent pipelines share their nodes": the shared node
  types agent pipelines are built from (`HalC2.Flows.Nodes.Proposal` and the rest).

  The agent runs on the fake Codex, which answers "say X" with X, so a flow's prompt
  template is `say {{text}}` and a run's `text` input is what the agent says.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Flows, StreamState, Streams}
  alias HalC2.Flows.Run
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @ended ~w(completed failed cancelled)

  # --- proposals -------------------------------------------------------------------------

  step "a flow whose agent node feeds a proposal", context do
    agent_proposal(context, %{})
  end

  step "a flow whose proposal node applies what is proposed", context do
    agent_proposal(context, %{"apply" => true})
  end

  step "the agent proposes {string}", %{args: [text]} = context do
    context
    |> run_now(%{"text" => text})
    |> await_run(&(Run.proposal_waits?(&1) or &1["status"] in @ended))
  end

  step "the run still waits on the proposal {string}", %{args: [text]} = context do
    proposal = node_id(context, "proposal")

    context =
      await_run(context, fn run ->
        Run.proposal_waits?(run) and run["nodes"][proposal]["proposal"] == text
      end)

    # The flow's Live took the run up again, once the flows' boot step has started
    # their Lives (in a continue, which its state call waits behind): it runs it.
    for {{HalC2.Flows.Boot, :start}, pid, _, _} <- Supervisor.which_children(Flows.Supervisor),
        do: :sys.get_state(pid)

    assert [{live, _}] = Registry.lookup(HalC2.Flows.Registry, context.flow)
    assert :sys.get_state(live).running.run_id == context.run
    context
  end

  step "a run waiting on the proposal {string}", %{args: [text]} = context do
    context
    |> create("Proposals")
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "{{text}}"})
    |> add("proposal", "proposal")
    |> connect!({"trigger", "event"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"proposal", "value"})
    |> run_now(%{"text" => text})
    |> await_run(&Run.proposal_waits?/1)
  end

  step ~r/^the person (?<decides>approves|rejects) the proposal$/,
       %{args: [decides]} = context do
    decision = if decides == "approves", do: "approved", else: "rejected"

    payload = %{
      "flowId" => context.flow,
      "runId" => context.run,
      "nodeId" => node_id(context, "proposal"),
      "decision" => decision
    }

    {_, context} = World.call!(context, "flow.run.decide", payload)
    context
  end

  step "the decision output carries {string}", %{args: [decision]} = context do
    context = await_run(context)
    assert run(context)["status"] == "completed"
    assert run(context)["nodes"][node_id(context, "proposal")]["decision"] == decision
    assert %{"value" => %{"decision" => ^decision}} = value(context, "proposal", "decision")
    context
  end

  step "the decision output carries {string} without waiting for a person",
       %{args: [decision]} = context do
    context = await_run(context)
    assert run(context)["status"] == "completed"
    refute Map.has_key?(run(context)["nodes"][node_id(context, "proposal")], "proposal")
    assert %{"value" => %{"decision" => ^decision}} = value(context, "proposal", "decision")
    context
  end

  # A manual trigger feeds the template `say {{text}}`, which prompts an agent whose
  # answer the proposal proposes.
  defp agent_proposal(context, config) do
    context = context |> World.providers() |> World.create_project("Pipelines")

    context
    |> create("Proposals")
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "say {{text}}"})
    |> add("agent", "agent.run", %{"projectId" => World.project(context, "Pipelines").id})
    |> add("proposal", "proposal", config)
    |> connect!({"trigger", "event"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"agent", "prompt"})
    |> connect!({"agent", "text"}, {"proposal", "value"})
  end

  # --- helpers ---------------------------------------------------------------------------

  # Flows run on the scenario's MC with the test node types on its catalog.
  defp ready(%{flows_ready: true} = context), do: context

  defp ready(context) do
    World.put_app_env(:flow_node_types, HalC2.Test.FlowNodes.modules())
    Mc.ensure(HalC2.Flows.Supervisor)

    context
    |> Map.put(:flows_ready, true)
    |> Map.put_new(:flows, %{})
    |> Map.put_new(:nodes, %{})
  end

  defp create(context, name) do
    context = ready(context)
    {%{"flowId" => id}, context} = World.call!(context, "flow.create", %{"name" => name})
    context |> put_in([:flows, name], id) |> Map.put(:flow, id) |> Map.put(:nodes, %{})
  end

  defp node_id(context, role),
    do: context.nodes[role] || flunk("no #{role} node in this scenario")

  defp add(context, role, type, config \\ %{}) do
    payload = %{
      "flowId" => context.flow,
      "type" => type,
      "position" => %{"x" => map_size(context.nodes) * 300, "y" => 40},
      "config" => config
    }

    {%{"nodeId" => id}, context} = World.call!(context, "flow.node.add", payload)
    put_in(context, [:nodes, role], id)
  end

  defp connect!(context, {from, out}, {to, in_}) do
    payload = %{
      "flowId" => context.flow,
      "from" => %{"nodeId" => node_id(context, from), "port" => out},
      "to" => %{"nodeId" => node_id(context, to), "port" => in_}
    }

    case World.call(context, "flow.edge.connect", payload) do
      {{:ok, %{"edgeId" => _}}, context} -> context
      {reply, _} -> flunk("connecting #{from}.#{out} to #{to}.#{in_}: #{inspect(reply)}")
    end
  end

  defp run_now(context, inputs) do
    payload = %{"flowId" => context.flow, "inputs" => inputs}
    {%{"runId" => run}, context} = World.call!(context, "flow.runNow", payload)
    Map.put(context, :run, run)
  end

  # Waits until the scenario's run satisfies `done?` (by default, until it ended).
  defp await_run(context, done? \\ &(&1["status"] in @ended)) do
    run_id = context.run

    World.await_stream(Flows.stream_id(context.flow), fn state ->
      run = StreamState.get(state, "flowRun")[run_id]
      run && done?.(run)
    end)

    context
  end

  defp run(context),
    do: StreamState.get(Streams.state(Flows.stream_id(context.flow)), "flowRun")[context.run]

  defp value(context, role, port) do
    {reply, _} =
      World.call(context, "flow.run.value", %{
        "flowId" => context.flow,
        "runId" => context.run,
        "nodeId" => node_id(context, role),
        "port" => port
      })

    case reply do
      {:ok, value} -> value
      other -> flunk("#{role}.#{port}: #{inspect(other)}")
    end
  end
end
