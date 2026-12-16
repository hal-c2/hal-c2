defmodule HalC2.FlowGrantsStreamPropTest do
  @moduledoc """
  A flow's grants in its stream (`HalC2.Flows`), against the model of
  `HalC2.FlowGrantsPropTest` driven through the real thing: `aws.billing` nodes are
  added, changed to read with other connections and operations, and removed; the user
  grants a node what its hold asks for, or more, or less, and revokes it; the flows
  restart, reading everything back from disk.

  After every step the flow is held `awaitingGrant` exactly while a node needs more than
  its grant allows, the hold names exactly those nodes, and each node may use
  (`HalC2.Flows.allowed?/5`, what its run asks) exactly what its grant names: a node
  revoked, removed or added again nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Flows

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @read "aws:read"
  @names ~w(billing usage)
  @connections ~w(prod staging)
  @ops ~w(ce:GetCostAndUsage ce:GetAnomalies)

  property "a flow's stream holds it exactly while a node needs more than it was granted",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {:ok, flow} = Flows.create("Grants")
            Process.put(:flow, flow["id"])
            Process.put(:ids, %{})
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("flow-grants")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Flows.Supervisor
    ])
  end

  # --- the real thing ---------------------------------------------------------------------

  def add(name, connections, ops) do
    {:ok, node} =
      Flows.add_node(%{
        "flowId" => flow(),
        "type" => "aws.billing",
        "position" => %{"x" => 0, "y" => 0},
        "config" => %{"connections" => connections, "ops" => ops}
      })

    Process.put(:ids, Map.put(Process.get(:ids), name, node["id"]))
    observe()
  end

  def change(name, connections, ops) do
    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow(),
        "nodeId" => id(name),
        "config" => %{"connections" => connections, "ops" => ops}
      })

    observe()
  end

  def remove(name) do
    {:ok, _} = Flows.remove_nodes(%{"flowId" => flow(), "nodeIds" => [id(name)]})
    Process.put(:ids, Map.delete(Process.get(:ids), name))
    observe()
  end

  def grant(name, connections, ops) do
    {:ok, _} =
      Flows.grant(%{
        "flowId" => flow(),
        "nodeId" => id(name),
        "permission" => @read,
        "scope" => %{"connections" => connections, "ops" => ops}
      })

    observe()
  end

  # Granting what the hold asks of the node, as the editor's consent does; a node the
  # hold does not name is granted what it already has.
  def grant_asked(name) do
    missing = (Flows.get(flow())["held"] || %{})["missing"] || []

    case Enum.find(missing, &(&1["nodeId"] == id(name))) do
      nil -> observe()
      need -> grant(name, need["scope"]["connections"] || [], need["scope"]["ops"] || [])
    end
  end

  def revoke(name) do
    {:ok, _} = Flows.revoke(%{"flowId" => flow(), "nodeId" => id(name), "permission" => @read})
    observe()
  end

  def restart do
    :ok = HalC2.Prop.restart_service(HalC2.Streams)
    observe()
  end

  defp flow, do: Process.get(:flow)
  defp id(name), do: Map.fetch!(Process.get(:ids), name)

  defp observe do
    held = Flows.get(flow())["held"]
    names = Map.new(Process.get(:ids), fn {name, id} -> {id, name} end)

    allowed =
      for {name, id} <- Process.get(:ids),
          {kind, values} <- [{"connections", @connections}, {"ops", @ops}],
          value <- values,
          Flows.allowed?(flow(), id, @read, kind, value),
          into: MapSet.new(),
          do: {name, kind, value}

    %{
      held: held && held["code"],
      missing: for(need <- (held || %{})["missing"] || [], do: names[need["nodeId"]]),
      allowed: allowed
    }
  end

  # --- model ------------------------------------------------------------------------------

  # nodes: name => need, granted: name => scope; a need and a scope are
  # %{connections: MapSet, ops: MapSet}.
  def initial_state, do: %{nodes: %{}, granted: %{}}

  def command(%{nodes: nodes}) do
    there = Map.keys(nodes)
    gone = @names -- there

    adds =
      if gone == [],
        do: [],
        else: [
          {3, {:call, __MODULE__, :add, [elements(gone), subset(@connections), subset(@ops)]}}
        ]

    edits =
      if there == [] do
        []
      else
        name = elements(there)

        [
          {3, {:call, __MODULE__, :change, [name, subset(@connections), subset(@ops)]}},
          {3, {:call, __MODULE__, :grant_asked, [name]}},
          {2, {:call, __MODULE__, :grant, [name, subset(@connections), subset(@ops)]}},
          {2, {:call, __MODULE__, :revoke, [name]}},
          {1, {:call, __MODULE__, :remove, [name]}},
          {1, {:call, __MODULE__, :restart, []}}
        ]
      end

    frequency(adds ++ edits)
  end

  defp subset(pool), do: let(values <- list(elements(pool)), do: Enum.uniq(values))

  def precondition(state, {:call, _, :add, [name | _]}),
    do: name in @names and not Map.has_key?(state.nodes, name)

  def precondition(_state, {:call, _, :restart, []}), do: true
  def precondition(state, {:call, _, _, [name | _]}), do: Map.has_key?(state.nodes, name)

  def next_state(state, _result, {:call, _, :add, [name, connections, ops]}),
    do: put_in(state.nodes[name], need(connections, ops))

  def next_state(state, _result, {:call, _, :change, [name, connections, ops]}),
    do: put_in(state.nodes[name], need(connections, ops))

  def next_state(state, _result, {:call, _, :remove, [name]}),
    do: %{state | nodes: Map.delete(state.nodes, name), granted: Map.delete(state.granted, name)}

  def next_state(state, _result, {:call, _, :grant, [name, connections, ops]}),
    do: put_in(state.granted[name], scope(connections, ops))

  def next_state(state, _result, {:call, _, :grant_asked, [name]}) do
    need = state.nodes[name]
    if covered?(state.granted[name], need), do: state, else: put_in(state.granted[name], need)
  end

  def next_state(state, _result, {:call, _, :revoke, [name]}),
    do: %{state | granted: Map.delete(state.granted, name)}

  def next_state(state, _result, {:call, _, :restart, []}), do: state

  def postcondition(state, call, result) do
    after_ = next_state(state, result, call)

    missing =
      for {name, need} <- after_.nodes, not covered?(after_.granted[name], need), do: name

    allowed =
      for {name, granted} <- after_.granted,
          {kind, values} <- [{"connections", granted.connections}, {"ops", granted.ops}],
          value <- values,
          into: MapSet.new(),
          do: {name, kind, value}

    result.held == if(missing == [], do: nil, else: "awaitingGrant") and
      Enum.sort(result.missing) == Enum.sort(missing) and result.allowed == allowed
  end

  # A node that names no connection can do nothing, so it needs nothing.
  defp need([], _ops), do: scope([], [])
  defp need(connections, ops), do: scope(connections, ops)

  defp scope(connections, ops), do: %{connections: MapSet.new(connections), ops: MapSet.new(ops)}

  defp covered?(nil, need), do: MapSet.size(need.connections) == 0 and MapSet.size(need.ops) == 0

  defp covered?(granted, need),
    do:
      MapSet.subset?(need.connections, granted.connections) and
        MapSet.subset?(need.ops, granted.ops)
end
