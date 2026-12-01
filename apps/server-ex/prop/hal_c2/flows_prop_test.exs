defmodule HalC2.FlowsPropTest do
  @moduledoc """
  A flow's stream (`HalC2.Flows`) against a model of its nodes and edges: nodes are
  added and removed, ports connected and disconnected, and the flow's streams restart,
  which reads everything back from disk. After each command the graph in the stream
  matches the model, and `HalC2.Flows.Graph.problems/2` finds nothing: no edge names a
  node or port that is not there, every edge type-checks, no two edges join the same
  ports and no edges make a loop. A connect the model refuses is refused for the same
  reason (`node`, `port`, `type` or `cycle`); one it takes adds an edge beside any
  already on that input, and connecting the same ports again adds nothing.

  The second property is the trigger receipt: whatever the order of fires and restarts
  of the flows' processes, a key always answers the run it first started, and distinct
  keys start distinct runs.

  The third is run gating, over random graphs of two triggers and steps with required
  and optional inputs, one trigger fired: the fired trigger completes and the other is
  skipped; a step runs when each required input has a feeder that completed and, when
  edges come into it, one of them did, and is skipped otherwise; a required input
  nothing is connected to fails the step; and a step that ran got a value on exactly
  the inputs whose feeders completed.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Flows, Streams}
  alias HalC2.Flows.{Graph, Live, NodeTypes}
  alias __MODULE__.{Loose, Strict}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @names ~w(n1 n2 n3 n4 n5)

  # The ports of the types drawn, as the model knows them: inputs and outputs, each
  # `port => type`. Enough to make every refusal reachable: an event does not fit a
  # text input, a thread does not either, and template ↔ agent makes a loop.
  @types %{
    "trigger.manual" => {%{}, %{"event" => "event"}},
    "text.template" => {%{"variables" => "any"}, %{"text" => "text"}},
    "agent.run" => {%{"prompt" => "text"}, %{"text" => "text", "thread" => "thread"}},
    "state.write" => {%{"value" => "any"}, %{}},
    "slack.post" => {%{"text" => "text"}, %{}}
  }

  property "a flow's graph follows the model and keeps every rule",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        start()
        {:ok, flow} = Flows.create("Prop")
        Process.put(:flow, flow["id"])
        Process.put(:ids, %{})
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  property "a trigger's key answers the run it first started, across restarts",
    numtests: HalC2.Prop.numtests(30) do
    forall steps <- resize(15, list(frequency([{5, {:fire, oneof(~w(a b c d))}}, {1, :restart}]))) do
      trap_exit do
        start()
        {:ok, flow} = Flows.create("Receipts")

        {:ok, node} =
          Flows.add_node(%{
            "flowId" => flow["id"],
            "type" => "trigger.manual",
            "position" => %{"x" => 0, "y" => 0}
          })

        {runs, ok?} =
          Enum.reduce(steps, {%{}, true}, fn
            :restart, acc ->
              :ok = HalC2.Prop.restart_service(HalC2.Flows.Supervisor)
              acc

            {:fire, key}, {runs, ok?} ->
              {:ok, run_id} =
                Live.fire(flow["id"], %{
                  node_id: node["id"],
                  payload: %{},
                  key: key,
                  summary: "Prop",
                  coalesce: false
                })

              case runs[key] do
                nil -> {Map.put(runs, key, run_id), ok? and run_id not in Map.values(runs)}
                first -> {runs, ok? and first == run_id}
              end
          end)

        kept = Streams.state(Flows.stream_id(flow["id"])) |> HalC2.StreamState.get("flowRun")
        HalC2.Prop.stop_services()

        (ok? and Enum.all?(Map.values(runs), &Map.has_key?(kept, &1)) and
           map_size(kept) == map_size(runs))
        |> when_fail(IO.inspect(%{steps: steps, runs: runs, kept: Map.keys(kept)}))
        |> aggregate(Enum.map(steps, &if(&1 == :restart, do: :restart, else: :fire)))
      end
    end
  end

  # Step types for the gating property: `prop.strict` needs `a` and may take `b`,
  # `prop.loose` may take `a`. Each answers the inputs it got.
  defmodule Strict do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.strict",
        "label" => "Strict",
        "description" => "Needs a.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("a", "A", "any"), input("b", "B", "any", true)],
        "outputs" => [output("got", "Got", "any")]
      })
    end

    @impl true
    def run(inputs, _config, _ctx), do: {:ok, %{"got" => Map.keys(inputs) |> Enum.sort()}}
  end

  defmodule Loose do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "prop.loose",
        "label" => "Loose",
        "description" => "May take a.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("a", "A", "any", true)],
        "outputs" => [output("got", "Got", "any")]
      })
    end

    @impl true
    def run(inputs, _config, _ctx), do: {:ok, %{"got" => Map.keys(inputs) |> Enum.sort()}}
  end

  # Two triggers (0 and 1), then steps; an edge goes from an earlier node to a later
  # one, so the graph never loops.
  defp gating_case do
    let steps <- resize(6, list(oneof(["prop.strict", "prop.loose"]))) do
      types = ["trigger.manual", "trigger.manual" | steps]
      n = length(types)

      let {edges, fired} <-
            {list({choose(0, n - 1), choose(0, n - 1), oneof(~w(a b))}), oneof([0, 1])} do
        edges = for {i, j, port} <- edges, i < j, j >= 2, do: {i, j, port}
        {types, Enum.uniq(edges), fired}
      end
    end
  end

  property "a step runs when each required input has a feeder that completed",
    numtests: HalC2.Prop.numtests(60) do
    forall {types, edges, fired} <- gating_case() do
      trap_exit do
        previous = Application.get_env(:hal_c2, :flow_node_types)
        Application.put_env(:hal_c2, :flow_node_types, [Strict, Loose])
        start()
        {:ok, flow} = Flows.create("Gating")

        ids =
          types
          |> Enum.with_index()
          |> Enum.map(fn {type, i} ->
            {:ok, node} =
              Flows.add_node(%{
                "flowId" => flow["id"],
                "type" => type,
                "position" => %{"x" => 0, "y" => i * 100}
              })

            node["id"]
          end)

        # A port the type does not have is refused; the model keeps the edges taken.
        taken =
          for {i, j, port} <- edges,
              match?(
                {:ok, _},
                Flows.connect(%{
                  "flowId" => flow["id"],
                  "from" => %{"nodeId" => Enum.at(ids, i), "port" => out(Enum.at(types, i))},
                  "to" => %{"nodeId" => Enum.at(ids, j), "port" => port}
                })
              ),
              do: {i, j, port}

        {:ok, run, _} =
          Live.call(flow["id"], %{
            node_id: Enum.at(ids, fired),
            payload: %{},
            key: "gating",
            summary: "Prop",
            coalesce: false
          })

        values =
          for {id, i} <- Enum.with_index(ids), into: %{} do
            {i, HalC2.Flows.State.output(flow["id"], run["id"], id, "got")}
          end

        HalC2.Prop.stop_services()
        restore(previous)

        statuses =
          for {id, i} <- Enum.with_index(ids), into: %{}, do: {i, run["nodes"][id]["status"]}

        expected = gated(types, taken, fired)
        got = for {i, v} <- values, v != nil, into: %{}, do: {i, v["value"]}

        (statuses == Map.new(expected, fn {i, {status, _}} -> {i, status} end) and
           got ==
             for({i, {"completed", ports}} <- expected, ports != nil, into: %{}, do: {i, ports}))
        |> when_fail(
          IO.inspect(%{types: types, edges: taken, fired: fired, run: statuses, model: expected})
        )
        |> aggregate(Enum.map(Map.values(statuses), &String.to_atom/1))
      end
    end
  end

  defp out("trigger.manual"), do: "event"
  defp out(_step), do: "got"

  defp restore(nil), do: Application.delete_env(:hal_c2, :flow_node_types)
  defp restore(types), do: Application.put_env(:hal_c2, :flow_node_types, types)

  # The model: each node's `{status, inputs it got}`, in index order.
  defp gated(types, edges, fired) do
    types
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {type, i}, acc ->
      into = for {from, ^i, port} <- edges, do: {port, acc[from] |> elem(0)}
      done = for {port, "completed"} <- into, uniq: true, do: port
      fed = for {port, _} <- into, uniq: true, do: port

      entry =
        cond do
          type == "trigger.manual" ->
            if(i == fired, do: {"completed", nil}, else: {"skipped", nil})

          into != [] and done == [] ->
            {"skipped", nil}

          type == "prop.strict" and "a" in fed and "a" not in done ->
            {"skipped", nil}

          type == "prop.strict" and "a" not in fed ->
            {"failed", nil}

          true ->
            {"completed", Enum.sort(done)}
        end

      Map.put(acc, i, entry)
    end)
  end

  defp start do
    home = HalC2.Prop.scratch_home("flows")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Flows.Supervisor
    ])
  end

  # --- model ------------------------------------------------------------------------

  # nodes: name => type; edges: a set of {from_name, from_port, to_name, to_port}, since
  # an input may take several edges and the same ports join at most once.
  def initial_state, do: %{nodes: %{}, edges: MapSet.new()}

  def command(state) do
    names = Map.keys(state.nodes)
    name = oneof(@names)
    any = if names == [], do: name, else: frequency([{4, oneof(names)}, {1, name}])

    frequency(
      [
        {4, {:call, __MODULE__, :add, [name, oneof(Map.keys(@types))]}},
        {6, {:call, __MODULE__, :connect, [any, port(), any, port()]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(names == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :remove, [resize(2, list(oneof(names)))]}},
            {2, {:call, __MODULE__, :disconnect, [oneof(names), port()]}}
          ]
        )
    )
  end

  defp port, do: oneof(~w(event text thread prompt variables value))

  def precondition(state, {:call, _, :add, [name, _]}), do: not Map.has_key?(state.nodes, name)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :add, [name, type]}),
    do: put_in(state, [:nodes, name], type)

  def next_state(state, _result, {:call, _, :connect, [from, out, to, in_]}) do
    case refusal(state, from, out, to, in_) do
      nil -> %{state | edges: MapSet.put(state.edges, {from, out, to, in_})}
      _ -> state
    end
  end

  def next_state(state, _result, {:call, _, :remove, [names]}) do
    %{
      nodes: Map.drop(state.nodes, names),
      edges: MapSet.reject(state.edges, fn {from, _, to, _} -> to in names or from in names end)
    }
  end

  def next_state(state, _result, {:call, _, :disconnect, [to, in_]}),
    do: %{state | edges: MapSet.reject(state.edges, &match?({_, _, ^to, ^in_}, &1))}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :connect, [from, out, to, in_]}, result) do
    expected =
      case refusal(state, from, out, to, in_) do
        nil -> :ok
        reason -> {:refused, to_string(reason)}
      end

    expected == result and
      sound?(next_state(state, result, {:call, nil, :connect, [from, out, to, in_]}))
  end

  def postcondition(state, call, _result), do: sound?(next_state(state, nil, call))

  # Why the model refuses the edge, in the order `HalC2.Flows.Graph.check/4` asks.
  defp refusal(state, from, out, to, in_) do
    cond do
      not Map.has_key?(state.nodes, from) ->
        :node

      not Map.has_key?(elem(@types[state.nodes[from]], 1), out) ->
        :port

      not Map.has_key?(state.nodes, to) ->
        :node

      not Map.has_key?(elem(@types[state.nodes[to]], 0), in_) ->
        :port

      not Graph.fits?(
        elem(@types[state.nodes[from]], 1)[out],
        elem(@types[state.nodes[to]], 0)[in_]
      ) ->
        :type

      reaches?(state.edges, to, from) ->
        :cycle

      true ->
        nil
    end
  end

  defp reaches?(edges, a, b) do
    next = for {^a, _, to, _} <- edges, do: to
    a == b or Enum.any?(next, &reaches?(edges, &1, b))
  end

  # The stream's graph is the model's, with no rule broken.
  defp sound?(model) do
    ids = Process.get(:ids)
    names = Map.new(ids, fn {name, id} -> {id, name} end)
    graph = Flows.graph(Streams.state(Flows.stream_id(Process.get(:flow))))

    nodes = Map.new(graph.nodes, fn {id, node} -> {names[id], node["type"]} end)

    edges =
      for {_, e} <- graph.edges,
          do:
            {names[e["from"]["nodeId"]], e["from"]["port"], names[e["to"]["nodeId"]],
             e["to"]["port"]}

    Graph.problems(graph, &NodeTypes.spec/1) == [] and nodes == model.nodes and
      length(edges) == MapSet.size(model.edges) and MapSet.new(edges) == model.edges
  end

  # --- commands ---------------------------------------------------------------------

  defp flow, do: Process.get(:flow)
  defp id(name), do: Process.get(:ids)[name] || "missing-" <> name

  def add(name, type) do
    {:ok, node} =
      Flows.add_node(%{"flowId" => flow(), "type" => type, "position" => %{"x" => 0, "y" => 0}})

    Process.put(:ids, Map.put(Process.get(:ids), name, node["id"]))
    :ok
  end

  def connect(from, out, to, in_) do
    case Flows.connect(%{
           "flowId" => flow(),
           "from" => %{"nodeId" => id(from), "port" => out},
           "to" => %{"nodeId" => id(to), "port" => in_}
         }) do
      {:ok, _edge} -> :ok
      {:error, %{"_tag" => "FlowEdgeRefused", "reason" => reason}} -> {:refused, reason}
    end
  end

  def remove(names) do
    {:ok, _} = Flows.remove_nodes(%{"flowId" => flow(), "nodeIds" => Enum.map(names, &id/1)})
    Process.put(:ids, Map.drop(Process.get(:ids), names))
    :ok
  end

  def disconnect(to, in_) do
    state = Streams.state(Flows.stream_id(flow()))

    ids =
      for {id, e} <- HalC2.StreamState.get(state, "flowEdge"),
          e["to"] == %{"nodeId" => id(to), "port" => in_},
          do: id

    {:ok, _} = Flows.disconnect(%{"flowId" => flow(), "edgeIds" => ids})
    :ok
  end

  def restart, do: HalC2.Prop.restart_service(HalC2.Streams)
end
