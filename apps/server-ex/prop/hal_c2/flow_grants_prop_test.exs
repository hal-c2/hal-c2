defmodule HalC2.FlowGrantsPropTest do
  @moduledoc """
  `HalC2.Flows.Grants`, what a flow's nodes may do, against a model of its promise: a flow
  is held while any node needs something its grant does not allow, and a node may do
  only what its grant allows, now.

  Commands change what a node needs (a user edit or a plugin update changing its
  connections or operations, more or fewer), remove a node, add it back, grant a node a
  scope (what was asked, more, or less) and revoke it. After every step the hold must
  match the model, every missing need must be one the model says is missing, and each
  node may use exactly the connections and operations its grant names: a revoked or
  removed node none.
  """

  use ExUnit.Case, async: true
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Flows.Grants

  @moduletag timeout: :infinity

  @read "aws:read"
  @nodes ~w(billing usage)
  @connections ~w(prod staging dev)
  @ops ~w(ce:GetCostAndUsage ce:GetAnomalies budgets:ViewBudget)

  property "a flow is held exactly while a node needs more than it was granted",
    numtests: HalC2.Prop.numtests(300),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      Process.put(:grants, %{grants: %{}, needs: %{}})
      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # --- the real thing, as the flow's stream holds it ------------------------------------

  def need(node, connections, ops) do
    update(fn %{needs: needs} = s ->
      %{
        s
        | needs:
            Map.put(
              needs,
              {node, @read},
              Grants.scope(%{"connections" => connections, "ops" => ops})
            )
      }
    end)
  end

  def remove(node) do
    update(fn s ->
      needs = Map.reject(s.needs, fn {{n, _}, _} -> n == node end)
      nodes = for {{n, _}, _} <- needs, do: n
      %{s | needs: needs, grants: Grants.keep_nodes(s.grants, nodes)}
    end)
  end

  def grant(node, connections, ops),
    do:
      update(
        &%{
          &1
          | grants:
              Grants.grant(&1.grants, node, @read, %{"connections" => connections, "ops" => ops})
        }
      )

  def revoke(node), do: update(&%{&1 | grants: Grants.revoke(&1.grants, node, @read)})

  defp update(fun) do
    s = fun.(Process.get(:grants))
    Process.put(:grants, s)
    missing = Grants.missing(s.needs, s.grants)
    hold = Grants.hold(missing, fn node, _, _ -> node end)

    allowed =
      for node <- @nodes,
          name <- ["connections", "ops"],
          value <- @connections ++ @ops,
          Grants.allowed?(s.grants, node, @read, name, value),
          into: MapSet.new(),
          do: {node, name, value}

    %{held: hold != nil, missing: Enum.map(missing, &elem(&1, 0)), allowed: allowed}
  end

  # --- model ----------------------------------------------------------------------------

  # needs and granted: node => %{connections: MapSet, ops: MapSet}. A grant goes with its
  # node when the node goes.
  def initial_state, do: %{needs: %{}, granted: %{}}

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :need, [node_id(), subset(@connections), subset(@ops)]}},
      {4, {:call, __MODULE__, :grant, [granted_node(state), subset(@connections), subset(@ops)]}},
      {3, {:call, __MODULE__, :grant_asked, [granted_node(state)]}},
      {2, {:call, __MODULE__, :revoke, [node_id()]}},
      {1, {:call, __MODULE__, :remove, [node_id()]}}
    ])
  end

  # Granting exactly what was asked, as the consent dialog does.
  def grant_asked(node) do
    %{needs: needs} = Process.get(:grants)

    case needs[{node, @read}] do
      nil -> grant(node, [], [])
      scope -> grant(node, scope["connections"] || [], scope["ops"] || [])
    end
  end

  defp node_id, do: elements(@nodes)
  defp granted_node(_state), do: elements(@nodes)
  defp subset(pool), do: let(values <- list(elements(pool)), do: Enum.uniq(values))

  def precondition(state, {:call, _, :grant, [node | _]}), do: Map.has_key?(state.needs, node)
  def precondition(state, {:call, _, :grant_asked, [node]}), do: Map.has_key?(state.needs, node)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :need, [node, connections, ops]}),
    do: put_in(state.needs[node], scope(connections, ops))

  def next_state(state, _result, {:call, _, :grant, [node, connections, ops]}),
    do: put_in(state.granted[node], scope(connections, ops))

  def next_state(state, _result, {:call, _, :grant_asked, [node]}),
    do: put_in(state.granted[node], state.needs[node])

  def next_state(state, _result, {:call, _, :revoke, [node]}),
    do: %{state | granted: Map.delete(state.granted, node)}

  def next_state(state, _result, {:call, _, :remove, [node]}),
    do: %{state | needs: Map.delete(state.needs, node), granted: Map.delete(state.granted, node)}

  def postcondition(state, call, result) do
    after_ = next_state(state, result, call)

    missing =
      for {node, need} <- after_.needs, not covered?(after_.granted[node], need), do: node

    allowed =
      for {node, granted} <- after_.granted,
          {name, values} <- [{"connections", granted.connections}, {"ops", granted.ops}],
          value <- values,
          into: MapSet.new(),
          do: {node, name, value}

    result.held == (missing != []) and Enum.sort(result.missing) == Enum.sort(missing) and
      result.allowed == allowed
  end

  defp scope(connections, ops), do: %{connections: MapSet.new(connections), ops: MapSet.new(ops)}

  # A need asking for nothing is met without a grant.
  defp covered?(nil, need), do: MapSet.size(need.connections) == 0 and MapSet.size(need.ops) == 0

  defp covered?(granted, need),
    do:
      MapSet.subset?(need.connections, granted.connections) and
        MapSet.subset?(need.ops, granted.ops)
end
