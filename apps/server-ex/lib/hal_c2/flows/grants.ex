defmodule HalC2.Flows.Grants do
  @moduledoc """
  What a flow's nodes may do beyond their own inputs, and whether the flow must wait for
  the user: pure, so the flow's stream decides with it and the runner checks with it.

  A node type that reaches outside the MC (the `aws.billing` node first) says what each of
  its nodes needs from its config: `%{permission => scope}`. A scope reads like the IAM
  policy it mirrors, a map of lists, `%{"connections" => ["prod-keys"], "ops" => [...]}`.
  The user grants a node a permission with a scope (`flow.grant`) and takes it back
  (`flow.revoke`). A grant covers a need when every list in the need is inside the
  grant's list of that name, so a node changed to need less keeps its grant and one
  changed to need more (another connection, another operation) does not.

  `needs` and `grants` are both `%{{node_id, permission} => scope}`. A flow with a need
  no grant covers is held `awaitingGrant` (`hold/2`) and does not run.
  """

  @type scope :: %{optional(String.t()) => [String.t()]}
  @type key :: {node_id :: String.t(), permission :: String.t()}
  @type t :: %{optional(key) => scope}

  @doc "A scope with each list sorted and without repeats, and empty lists dropped."
  @spec scope(map) :: scope
  def scope(scope) when is_map(scope) do
    for {name, values} <- scope,
        is_binary(name),
        values = values |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort(),
        values != [],
        into: %{},
        do: {name, values}
  end

  @doc "Whether `granted` allows everything `needed` asks for."
  @spec covers?(scope | nil, scope) :: boolean
  def covers?(nil, needed), do: needed == %{}

  def covers?(granted, needed),
    do: Enum.all?(needed, fn {name, values} -> values -- Map.get(granted, name, []) == [] end)

  @doc "Grants `node_id` `permission` with `scope`, replacing what it had."
  @spec grant(t, String.t(), String.t(), map) :: t
  def grant(grants, node_id, permission, scope),
    do: Map.put(grants, {node_id, permission}, scope(scope))

  @doc "Takes back `node_id`'s `permission`."
  @spec revoke(t, String.t(), String.t()) :: t
  def revoke(grants, node_id, permission), do: Map.delete(grants, {node_id, permission})

  @doc "Drops the grants of nodes that are gone, so a node added again asks afresh."
  @spec keep_nodes(t, Enumerable.t()) :: t
  def keep_nodes(grants, node_ids) do
    ids = MapSet.new(node_ids)
    Map.filter(grants, fn {{node_id, _}, _} -> MapSet.member?(ids, node_id) end)
  end

  @doc """
  The needs no grant covers, as `[{node_id, permission, needed}]` in node and
  permission order.
  """
  @spec missing(t, t) :: [{String.t(), String.t(), scope}]
  def missing(needs, grants) do
    for {{node_id, permission} = key, needed} <- Enum.sort(needs),
        not covers?(grants[key], needed),
        do: {node_id, permission, needed}
  end

  @doc """
  Whether `node_id` may use `value` of `name` under `permission` now, as the runner asks
  before each thing the node does: `allowed?(grants, "n1", "aws:read", "ops",
  "ce:GetCostAndUsage")`.
  """
  @spec allowed?(t, String.t(), String.t(), String.t(), String.t()) :: boolean
  def allowed?(grants, node_id, permission, name, value) do
    case grants[{node_id, permission}] do
      nil -> false
      granted -> value in Map.get(granted, name, [])
    end
  end

  @doc """
  The flow's hold for its missing grants, or nil when nothing is missing. `consent`
  gives the sentence the user accepts for one, `consent.(node_id, permission, needed)`,
  naming the node: "AWS Cost Explorer may read billing data with Prod keys".
  """
  @spec hold([{String.t(), String.t(), scope}], (String.t(), String.t(), scope -> String.t())) ::
          nil | %{String.t() => String.t()}
  def hold([], _consent), do: nil

  def hold(missing, consent) do
    sentences =
      Enum.map(missing, fn {node_id, permission, needed} ->
        consent.(node_id, permission, needed)
      end)

    %{
      "code" => "awaitingGrant",
      "reason" => "Waiting for a grant: " <> Enum.join(sentences, "; ") <> "."
    }
  end
end
