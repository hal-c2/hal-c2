defmodule HalC2.Flows.NodeType do
  @moduledoc """
  One kind of node a flow can hold (`HalC2.Flows.NodeTypes`).

  `spec/0` is what `flow.nodeTypes` sends (`FlowNodeTypeSpec`): the type's name, its
  role, its typed input and output ports and its settings. `run/3` does the node's
  one thing in the run's own process, given its inputs by port id and its settings,
  and answers its outputs by port id. A source answers from `ctx.trigger`, what started
  the run.

  `ctx` carries `flow_id`, `run_id`, `node_id`, `owner` (the flow's `FlowOwner`:
  `%{"type" => "user"}`, or a plugin's with its `"pluginId"`), `trigger`, `thread`
  (a function a node calls with the thread it started) and `waiting`, a function a
  node calls when it starts waiting on something outside the MC (an agent's turn, a
  person), so the run shows it waiting rather than working. `propose.(text)` shows the
  node waiting on a person's decision about `text` and answers it, `{:ok, "approved"}`
  or `{:ok, "rejected"}`, once they decided (`HalC2.Flows.Nodes.Proposal`), and
  `approved?.(port)` is whether the value of the node's input `port` came straight from
  a proposal a person approved in this run (not one set to apply without asking, nor
  another feeder of the same input); the run's
  process does not wait in the node's code meanwhile, but parks, and calls `run/3`
  again once decided, which answers the decision at once. `park` (nil in a for each's
  items) parks the run's process the same way on a lock's wait (`HalC2.Flows.Nodes.Lock`),
  an agent turn (`HalC2.Flows.Nodes.AgentRun`), or a for each's agent items
  (`HalC2.Flows.Nodes.ForEach`), handing back any plain-data state in `ctx.pending` when
  the run wakes. `allowed?.(permission,
  name, value)` reads the node's grant as it stands now, so a revoke stops the node at
  its next check, and `counts.(%{what => n})` puts on the run what the node asked of a
  service that bills by the request. `bill.(what)` takes one such request from the
  node's floor before it is made, `:ok` or `{:error, why}` (`HalC2.Flows.Meter`): a
  type whose spec declares `limits` asks it before each request.
  """

  @callback spec() :: map
  @callback run(inputs :: map, config :: map, ctx :: map) :: {:ok, map} | {:error, String.t()}

  @doc """
  What a node with `config` needs the user to grant before the flow runs, by
  permission (`HalC2.Flows.Grants`): `%{"aws:read" => %{"connections" => [...]}}`.
  Only a type that reaches outside the MC has it; the run asks `ctx.allowed?` before
  each thing it does.
  """
  @callback needs(config :: map) :: %{optional(String.t()) => map}

  @doc "The sentence the user accepts for a grant of `scope`, naming the node by `label`."
  @callback consent(label :: String.t() | nil, permission :: String.t(), scope :: map) ::
              String.t()

  @doc """
  Whether a node's settings may be saved: an edit (`HalC2.Flows.add_node/1`,
  `update_node/1`) that this refuses is not written. Only a type whose
  settings have a shape another contract relies on has it.
  """
  @callback validate(config :: map) :: :ok | {:error, String.t()}

  @doc """
  Whether the node takes branches: an output it answers no value on feeds nothing, so
  the nodes down that output are skipped. A node of any other type feeds every edge
  once it completed, its value or not.
  """
  @callback branches?() :: boolean

  @doc """
  For a trigger whose flow does not keep its values (`HalC2.Flows.Run`): the few ids its
  fired `outputs` can be read again by, kept in their place, or nil when they cannot.
  """
  @callback ref(outputs :: map) :: map | nil

  @doc """
  The trigger's outputs read again by `ref` (`c:ref/1`), as `run/3` answered them, for a
  run resumed after a restart that did not keep them.
  """
  @callback reread(ref :: map, config :: map) :: {:ok, map} | {:error, String.t()}

  @doc """
  The output ports whose value cannot carry anything the node read: a count, a yes or
  no, an id the node made itself. In a flow that does not keep its trigger's values
  (`HalC2.Flows.Run`) every other output of a node that read one is not kept either,
  so a type says nothing here until each port it names is sure: a list of what it
  found, an address or an error text can hold what it was given.
  """
  @callback own_outputs() :: [String.t()]

  @doc """
  The outputs `run/3` answered for `inputs`, worked out again for a run resumed after a
  restart that did not keep them. Only for a type that works from its inputs and
  settings alone and changes nothing outside: the run never runs a node twice, so what
  any other type answered is gone, and a node that reads it fails.
  """
  @callback recompute(inputs :: map, config :: map) :: {:ok, map} | {:error, String.t()}

  @optional_callbacks needs: 1,
                      consent: 3,
                      validate: 1,
                      branches?: 0,
                      ref: 1,
                      reread: 2,
                      own_outputs: 0,
                      recompute: 2

  @doc "An input port; `optional` ones may be left unconnected."
  def input(id, label, type, optional \\ false),
    do: %{"id" => id, "label" => label, "type" => type, "optional" => optional}

  @doc "An output port."
  def output(id, label, type), do: %{"id" => id, "label" => label, "type" => type}

  @doc "A setting, as a plugin's settings field (`PluginSettingField`)."
  def setting(key, label, type, extra \\ %{}),
    do: Map.merge(%{"key" => key, "label" => label, "type" => type}, extra)

  @doc "A spec with what every core node type leaves empty filled in."
  def spec(fields) do
    Map.merge(
      %{
        "pluginId" => nil,
        "inputs" => [],
        "outputs" => [],
        "config" => [],
        "permissions" => [],
        "limits" => nil
      },
      fields
    )
  end

  @doc "A text setting, or `default` when it is missing or blank."
  def text(config, key, default \\ nil) do
    case config[key] do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end

  @doc "A value as the text a person reads: text as it is, anything else as JSON."
  def to_text(nil), do: ""
  def to_text(value) when is_binary(value), do: value
  def to_text(value) when is_number(value) or is_boolean(value), do: to_string(value)
  def to_text(value), do: JSON.encode!(value)
end
