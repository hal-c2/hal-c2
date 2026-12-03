defmodule HalC2.Flows.Run do
  @moduledoc """
  One run of a flow, in its own task (`HalC2.Flows.Live` starts it). It walks the
  flow's nodes as they stood when it started, in `HalC2.Flows.Graph.order/1`, and keeps
  the run's `flowRun` receipt up to date as each node goes: running, waiting on
  something outside the MC, and how it ended, with a preview of its output. Whole
  outputs go to the run's file (`HalC2.Flows.State`).

  The trigger that fired is the one source that runs; the others are skipped. A step
  runs once each of its required inputs has a feeder that completed, and, when edges
  come into it at all, once one of them did; otherwise it is skipped. So a step fed
  by a schedule and a manual trigger runs on either, a branch hanging off a trigger
  that did not fire is skipped, and a failure stops only what depends on it. An input
  takes the value of its first feeder that completed, in the run's order; an optional
  one whose feeders did not complete gets no value. A required input that nothing is
  connected to fails the step, once nothing above has skipped it: a step on a branch
  that did not run is skipped, however it is wired. The run fails when any node failed.

  A run whose trigger left the flow while it was queued fails saying so, rather than
  skip every node and report that it completed.

  An ended receipt never changes again: a run cancelled, or failed because its `Live`
  stopped, keeps that end, whatever its task still writes as it goes.
  """

  alias HalC2.Flows
  alias HalC2.Flows.{Graph, NodeType, NodeTypes, State}
  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState, Streams}

  @preview_bytes 2 * 1024
  @restarted "The MC restarted during this run."
  @ended ~w(completed failed cancelled)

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
    # The flow's Live waits for this task to be gone before it takes over the flow's runs.
    Registry.register(HalC2.Flows.Registry, {:run, flow_id}, run_id)
    graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))

    if graph.nodes[node_id],
      do: walk(flow_id, run_id, graph, node_id, payload),
      else: {orphaned(flow_id, run_id), nil}
  end

  defp walk(flow_id, run_id, graph, node_id, payload) do
    order = Graph.order(graph)
    owner = (Flows.get(flow_id) || %{})["owner"] || %{"type" => "user"}

    update(flow_id, run_id, fn run ->
      %{
        run
        | "status" => "running",
          "startedAt" => Entities.now(),
          "nodes" => Map.new(order, &{&1, %{"status" => "pending"}})
      }
    end)

    walk = %{
      outputs: %{},
      status: %{},
      answer: nil,
      failure: nil,
      owner: owner,
      rank: order |> Enum.with_index() |> Map.new()
    }

    walked =
      Enum.reduce(order, walk, fn id, acc ->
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

  defp orphaned(flow_id, run_id) do
    update(flow_id, run_id, fn run ->
      %{
        run
        | "status" => "failed",
          "endedAt" => Entities.now(),
          "error" => "Its trigger was removed from the flow before it ran."
      }
    end)
  end

  defp step(flow_id, run_id, graph, node, {fired, payload}, acc) do
    id = node["id"]
    spec = NodeTypes.spec(node["type"])
    edges = Graph.inputs(graph, id)
    done = Enum.filter(edges, &(acc.status[&1["from"]["nodeId"]] == "completed"))
    required = if spec, do: for(%{"optional" => false} = p <- spec["inputs"], do: p), else: []

    cond do
      spec != nil and spec["role"] == "source" and id != fired ->
        skip(flow_id, run_id, id, acc)

      edges != [] and done == [] ->
        skip(flow_id, run_id, id, acc)

      Enum.any?(required, &(fed?(edges, &1["id"]) and not fed?(done, &1["id"]))) ->
        skip(flow_id, run_id, id, acc)

      spec == nil ->
        fail(flow_id, run_id, node, "There is no node type #{node["type"]} on this MC.", acc)

      missing = Enum.find(required, &(not fed?(edges, &1["id"]))) ->
        fail(flow_id, run_id, node, "Nothing is connected to #{missing["label"]}.", acc)

      true ->
        inputs =
          done
          |> Enum.sort_by(&acc.rank[&1["from"]["nodeId"]], :desc)
          |> Map.new(fn e ->
            {e["to"]["port"], get_in(acc.outputs, [e["from"]["nodeId"], e["from"]["port"]])}
          end)

        run_node(flow_id, run_id, node, spec, inputs, payload, acc)
    end
  end

  defp fed?(edges, port), do: Enum.any?(edges, &(&1["to"]["port"] == port))

  defp run_node(flow_id, run_id, node, spec, inputs, payload, acc) do
    id = node["id"]
    set_node(flow_id, run_id, id, %{"status" => "running", "startedAt" => Entities.now()})

    ctx = %{
      flow_id: flow_id,
      run_id: run_id,
      node_id: id,
      owner: acc.owner,
      trigger: if(spec["role"] == "source", do: payload),
      waiting: fn -> set_node(flow_id, run_id, id, %{"status" => "waiting"}, "waiting") end,
      thread: fn thread_id -> set_node(flow_id, run_id, id, %{"threadId" => thread_id}) end,
      allowed?: fn permission, name, value ->
        Flows.allowed?(flow_id, id, permission, name, value)
      end,
      counts: fn counts -> set_node(flow_id, run_id, id, %{"counts" => counts}) end
    }

    case safely(fn -> NodeTypes.run(node["type"], inputs, node["config"] || %{}, ctx) end) do
      {:ok, outputs} when is_map(outputs) ->
        typed =
          for %{"id" => port, "type" => type} <- spec["outputs"],
              Map.has_key?(outputs, port),
              into: %{},
              do: {port, %{"type" => type, "value" => outputs[port]}}

        # Outputs the run cannot keep fail the node: `flow.run.value` would read nothing.
        case keep(flow_id, run_id, id, typed) do
          :ok ->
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

      {:error, message} ->
        fail(flow_id, run_id, node, message, acc)
    end
  end

  defp keep(_flow_id, _run_id, _id, typed) when typed == %{}, do: :ok
  defp keep(flow_id, run_id, id, typed), do: State.put_outputs(flow_id, run_id, id, typed)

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

        %{"status" => status} = run when status in @ended ->
          {[], run}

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

  @doc "A run the MC, or what ran it, stopped during, ended failed with `reason`."
  def cut_off(run, reason \\ @restarted), do: stopped(run, "failed", "failed", reason)

  defp stopped(%{"status" => status} = run, _, _, _) when status in @ended, do: run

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
