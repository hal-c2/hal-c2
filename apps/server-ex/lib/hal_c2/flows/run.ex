defmodule HalC2.Flows.Run do
  @moduledoc """
  One run of a flow, in its own task (`HalC2.Flows.Live` starts it). It walks the
  flow's nodes as they stood when it started, in `HalC2.Flows.Graph.order/1`, and keeps
  the run's `flowRun` receipt up to date as each node goes: running, waiting on
  something outside the MC, and how it ended, with a preview of its output. Whole
  outputs go to the run's file (`HalC2.Flows.State`).

  The trigger that fired is the one source that runs; the others are skipped. A node
  whose upstream did not complete is skipped, and one with a required input that
  nothing feeds fails, so a failure stops only what depends on it. The run fails when
  any node failed.
  """

  alias HalC2.Flows
  alias HalC2.Flows.{Graph, NodeType, NodeTypes, State}
  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState, Streams}

  @preview_bytes 2 * 1024
  @restarted "The MC restarted during this run."

  @doc "A new run's receipt, queued until the flow's run before it ends."
  def queued(flow_id, run_id, node_id, key, summary) do
    %{
      "id" => run_id,
      "flowId" => flow_id,
      "trigger" => %{"nodeId" => node_id, "key" => key, "summary" => summary},
      "status" => "queued",
      "startedAt" => Entities.now(),
      "endedAt" => nil,
      "error" => nil,
      "nodes" => %{}
    }
  end

  @doc """
  Runs the flow for its queued run `run_id`, fired by the source `node_id` with
  `payload`. Answers the ended receipt and what its tool answer took, if it has one.
  """
  def execute(flow_id, run_id, node_id, payload) do
    graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))
    order = Graph.order(graph)

    update(flow_id, run_id, fn run ->
      %{
        run
        | "status" => "running",
          "startedAt" => Entities.now(),
          "nodes" => Map.new(order, &{&1, %{"status" => "pending"}})
      }
    end)

    walked =
      Enum.reduce(order, %{outputs: %{}, status: %{}, answer: nil, failure: nil}, fn id, acc ->
        step(flow_id, run_id, graph, graph.nodes[id], {node_id, payload}, acc)
      end)

    ended =
      update(flow_id, run_id, fn run ->
        %{
          run
          | "status" => if(walked.failure, do: "failed", else: "completed"),
            "endedAt" => Entities.now(),
            "error" => walked.failure
        }
      end)

    {ended, walked.answer}
  end

  defp step(flow_id, run_id, graph, node, {fired, payload}, acc) do
    id = node["id"]
    module = NodeTypes.module(node["type"])
    spec = module && module.spec()
    edges = Graph.inputs(graph, id)

    cond do
      (spec && spec["role"] == "source") and id != fired ->
        skip(flow_id, run_id, id, acc)

      Enum.any?(edges, &(acc.status[&1["from"]["nodeId"]] != "completed")) ->
        skip(flow_id, run_id, id, acc)

      module == nil ->
        fail(flow_id, run_id, node, "There is no node type #{node["type"]} on this MC.", acc)

      missing = Enum.find(spec["inputs"], &(not &1["optional"] and not fed?(edges, &1["id"]))) ->
        fail(flow_id, run_id, node, "Nothing is connected to #{missing["label"]}.", acc)

      true ->
        inputs =
          Map.new(edges, fn e ->
            {e["to"]["port"], get_in(acc.outputs, [e["from"]["nodeId"], e["from"]["port"]])}
          end)

        run_node(flow_id, run_id, node, module, spec, inputs, payload, acc)
    end
  end

  defp fed?(edges, port), do: Enum.any?(edges, &(&1["to"]["port"] == port))

  defp run_node(flow_id, run_id, node, module, spec, inputs, payload, acc) do
    id = node["id"]
    set_node(flow_id, run_id, id, %{"status" => "running", "startedAt" => Entities.now()})

    ctx = %{
      flow_id: flow_id,
      run_id: run_id,
      node_id: id,
      trigger: if(spec["role"] == "source", do: payload),
      waiting: fn -> set_node(flow_id, run_id, id, %{"status" => "waiting"}, "waiting") end,
      thread: fn thread_id -> set_node(flow_id, run_id, id, %{"threadId" => thread_id}) end,
      allowed?: fn permission, name, value ->
        Flows.allowed?(flow_id, id, permission, name, value)
      end,
      counts: fn counts -> set_node(flow_id, run_id, id, %{"counts" => counts}) end
    }

    case safely(fn -> module.run(inputs, node["config"] || %{}, ctx) end) do
      {:ok, outputs} when is_map(outputs) ->
        typed =
          for %{"id" => port, "type" => type} <- spec["outputs"],
              Map.has_key?(outputs, port),
              into: %{},
              do: {port, %{"type" => type, "value" => outputs[port]}}

        if typed != %{}, do: State.put_outputs(flow_id, run_id, id, typed)

        done =
          %{"status" => "completed", "endedAt" => Entities.now()}
          |> put_preview(spec, outputs)

        set_node(flow_id, run_id, id, done, "running")

        %{
          acc
          | outputs: Map.put(acc.outputs, id, outputs),
            status: Map.put(acc.status, id, "completed"),
            answer: if(node["type"] == "tool.answer", do: inputs["value"], else: acc.answer)
        }

      {:error, message} ->
        fail(flow_id, run_id, node, message, acc)
    end
  end

  defp safely(fun) do
    case fun.() do
      {:ok, _} = ok -> ok
      {:error, message} when is_binary(message) -> {:error, message}
      other -> {:error, "The node answered #{inspect(other, limit: 5)}."}
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, "The node stopped: #{inspect(reason, limit: 5)}"}
  end

  defp put_preview(fields, spec, outputs) do
    case Enum.find(spec["outputs"], &Map.has_key?(outputs, &1["id"])) do
      nil ->
        fields

      port ->
        Map.put(
          fields,
          "preview",
          State.cut(NodeType.to_text(outputs[port["id"]]), @preview_bytes)
        )
    end
  end

  defp skip(flow_id, run_id, id, acc) do
    set_node(flow_id, run_id, id, %{"status" => "skipped"})
    %{acc | status: Map.put(acc.status, id, "skipped")}
  end

  defp fail(flow_id, run_id, node, message, acc) do
    set_node(
      flow_id,
      run_id,
      node["id"],
      %{"status" => "failed", "endedAt" => Entities.now(), "error" => message},
      "running"
    )

    label = node["label"] || (NodeTypes.spec(node["type"]) || %{})["label"] || node["type"]

    %{
      acc
      | status: Map.put(acc.status, node["id"], "failed"),
        failure: acc.failure || "#{label}: #{message}"
    }
  end

  # Merges `fields` into the node's entry, and sets the run's status when given.
  defp set_node(flow_id, run_id, id, fields, run_status \\ nil) do
    update(flow_id, run_id, fn run ->
      run
      |> Map.update!(
        "nodes",
        &Map.update(&1, id, fields, fn entry -> Map.merge(entry, fields) end)
      )
      |> then(&if(run_status, do: Map.put(&1, "status", run_status), else: &1))
    end)
  end

  defp update(flow_id, run_id, fun) do
    Streams.transact(Flows.stream_id(flow_id), :flow, fn state ->
      case StreamState.get(state, "flowRun")[run_id] do
        nil ->
          {[], nil}

        run ->
          next = fun.(run)
          {[{"flowRun", run_id, Patch.diff(run, next)}], next}
      end
    end)
  end

  # --- ends from outside the run -------------------------------------------------------

  @doc "Ends a run that was cancelled: what was going is cancelled, what had not started skipped."
  def cancel(flow_id, run_id),
    do: update(flow_id, run_id, &stopped(&1, "cancelled", "cancelled", nil))

  @doc "Ends a run whose task stopped before it ended it."
  def crashed(flow_id, run_id, reason) do
    message = "The run stopped: #{inspect(reason, limit: 5)}"
    update(flow_id, run_id, &stopped(&1, "failed", "failed", message))
  end

  @doc "A run the MC stopped during, ended failed."
  def cut_off(run), do: stopped(run, "failed", "failed", @restarted)

  defp stopped(%{"status" => status} = run, _, _, _)
       when status in ~w(completed failed cancelled),
       do: run

  defp stopped(run, status, going, error) do
    at = Entities.now()

    nodes =
      Map.new(run["nodes"] || %{}, fn
        {id, %{"status" => s} = entry} when s in ~w(running waiting) ->
          {id, Map.merge(entry, %{"status" => going, "endedAt" => at}) |> put_error(error)}

        {id, %{"status" => "pending"} = entry} ->
          {id, %{entry | "status" => "skipped"}}

        other ->
          other
      end)

    %{run | "status" => status, "endedAt" => at, "error" => error, "nodes" => nodes}
  end

  defp put_error(entry, nil), do: entry
  defp put_error(entry, error), do: Map.put(entry, "error", error)
end
