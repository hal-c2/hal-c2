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
  skip every node and report that it completed; so does an agent's tool call whose
  tool was renamed or edited while it was queued.

  A node whose type branches (`c:HalC2.Flows.NodeType.branches?/0`) and completed
  without a value on one of its outputs feeds nothing down that output's edges: a
  proposal the person rejected leaves its "approved" branch skipped.

  An ended receipt never changes again: a run cancelled, or failed because its `Live`
  stopped, keeps that end, whatever its task still writes as it goes.

  A run waiting on a proposal (`HalC2.Flows.Nodes.Proposal`) is the one run a restart
  does not end: its receipt names the node and what it proposes, and the flow's next
  `Live` takes it up again with `resume/2`, which walks on from where it stood, holding
  again the keys its locks took (`HalC2.Flows.Nodes.Lock`). As it starts to wait, the
  run keeps the graph it started with and its outputs whole
  (`HalC2.Flows.State.put_checkpoint/3`), so the resumed walk is the one it would have
  been: an edit to the flow meanwhile, a proposal set to apply among them, changes
  nothing, and no value comes back cut as `flow.run.value` shows it. The same resume
  is how the run goes on when it is decided without a restart: while it waits, its
  process parks with an empty stack (`parked/3`), so it holds nothing back of a
  release upgrade, and wakes to walk on from that checkpoint. A run waiting on
  another's lock, an agent's turn (`HalC2.Flows.Nodes.AgentRun`), or a for each's
  agent items (`HalC2.Flows.Nodes.ForEach`) parks the same way.
  """

  alias HalC2.Flows
  alias HalC2.Flows.{Graph, Meter, NodeType, NodeTypes, Nodes, State}
  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState, Streams}

  @preview_bytes 2 * 1024
  @recheck 5_000
  @restarted "The MC restarted during this run."
  @ended ~w(completed failed cancelled)

  @doc """
  A new run's receipt, queued until the flow's run before it ends. `by_hand` is whether
  a person asked for it, which a node's floor (`HalC2.Flows.Meter`) reads.
  """
  def queued(flow_id, run_id, node_id, key, summary, by_hand) do
    %{
      "id" => run_id,
      "flowId" => flow_id,
      "trigger" => %{"nodeId" => node_id, "key" => key, "summary" => summary, "byHand" => by_hand},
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
  With `expect`, `{type, config}`, the source runs only while it is still that (an
  agent's tool call, held to the tool it matched), and the run fails otherwise.
  """
  def execute(flow_id, run_id, node_id, payload, expect \\ nil) do
    # The flow's Live waits for this task to be gone before it takes over the flow's runs.
    Registry.register(HalC2.Flows.Registry, {:run, flow_id, run_id}, nil)
    graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))

    node = graph.nodes[node_id]

    cond do
      node == nil ->
        {orphaned(flow_id, run_id), nil}

      expect != nil and {node["type"], node["config"] || %{}} != expect ->
        {failed(flow_id, run_id, "The tool it was called as changed before it ran."), nil}

      true ->
        walk(flow_id, run_id, graph, node_id, payload)
    end
  end

  defp walk(flow_id, run_id, graph, node_id, payload) do
    order = Graph.order(graph)

    update(flow_id, run_id, fn run ->
      %{
        run
        | "status" => "running",
          "startedAt" => Entities.now(),
          "nodes" => Map.new(order, &{&1, %{"status" => "pending"}})
      }
    end)

    walk_on(flow_id, run_id, graph, {node_id, payload}, walk(flow_id, order))
  end

  defp walk(flow_id, order) do
    %{
      outputs: %{},
      status: %{},
      pending: %{},
      answer: nil,
      failure: nil,
      # Completed before a restart, but below a lock the resumed run could not take
      # again (`hold_again/4`): shown as they were, they feed nothing on.
      cut: MapSet.new(),
      owner: (Flows.get(flow_id) || %{})["owner"] || %{"type" => "user"},
      rank: order |> Enum.with_index() |> Map.new()
    }
  end

  # Runs each node the walk has not settled yet, in order, then ends the run.
  defp walk_on(flow_id, run_id, graph, fired, walk) do
    walked =
      Enum.reduce(Graph.order(graph), walk, fn id, acc ->
        if Map.has_key?(acc.status, id),
          do: acc,
          else: step(flow_id, run_id, graph, graph.nodes[id], fired, acc)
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

    State.drop_checkpoint(flow_id, run_id)
    {ended, walked.answer}
  end

  @doc """
  Takes up again a run that waits on a proposal, after a restart: what its nodes did
  before stands, read back from the receipt and the run's file, and the walk goes on
  from the node that waits, which waits again or goes on as the person chose.
  Answers as `execute/4` does.
  """
  def resume(flow_id, run_id) do
    Registry.register(HalC2.Flows.Registry, {:run, flow_id, run_id}, nil)
    walk_again(flow_id, run_id)
  end

  defp walk_again(flow_id, run_id, pending \\ %{}) do
    case Streams.get(Flows.stream_id(flow_id), "flowRun", run_id) do
      %{"status" => status} = run when status in @ended ->
        {run, nil}

      %{"trigger" => %{"nodeId" => fired}} = run ->
        {graph, walk, outputs} = restore(flow_id, run_id)
        walk = %{walk | pending: pending}
        walked = hold_again(flow_id, run_id, graph, settled(run, graph, outputs, walk))
        walk_on(flow_id, run_id, graph, {fired, nil}, walked)

      _ ->
        {nil, nil}
    end
  end

  # The graph the run started with, its walk and its nodes' outputs, from its
  # checkpoint. A run that waited before runs kept one walks the flow as it is now,
  # with the outputs its file kept.
  defp restore(flow_id, run_id) do
    case State.checkpoint(flow_id, run_id) do
      %{"graph" => %{"nodes" => nodes, "edges" => edges}, "outputs" => outputs} = kept ->
        graph = Graph.new(nodes, edges)

        walk = %{
          walk(flow_id, Graph.order(graph))
          | owner: kept["owner"],
            answer: kept["answer"]
        }

        {graph, walk, outputs}

      _ ->
        graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))

        outputs =
          Map.new(State.outputs(flow_id, run_id), fn {id, ports} ->
            {id, Map.new(ports, fn {port, typed} -> {port, typed["value"]} end)}
          end)

        {graph, walk(flow_id, Graph.order(graph)), outputs}
    end
  end

  # What the run's nodes did before it stopped, as a walk. The outputs of a lock that
  # completed and then failed or was skipped as a resumed run took its keys again stay
  # with it: they are what tells the next resume it was lost (`hold_again/4`).
  defp settled(run, graph, kept, walk) do
    for {id, %{"status" => shown} = entry} <- run["nodes"] || %{},
        Map.has_key?(graph.nodes, id),
        status = restored(shown, graph.nodes[id], kept[id]),
        status in ~w(completed skipped failed),
        reduce: walk do
      acc ->
        acc = %{acc | status: Map.put(acc.status, id, status)}

        acc =
          if status == "completed" or kept[id],
            do: %{acc | outputs: Map.put(acc.outputs, id, kept[id] || %{})},
            else: acc

        case status do
          "failed" ->
            %{acc | failure: acc.failure || "#{label(graph.nodes[id])}: #{entry["error"]}"}

          _ ->
            acc
        end
    end
  end

  # A lock shown waiting whose output the run kept had completed: it waited to take its
  # key again (`hold_again/4`) when the MC stopped, and takes it again as before.
  defp restored("waiting", %{"type" => "lock"}, %{"key" => key}) when is_binary(key),
    do: "completed"

  defp restored(status, _node, _kept), do: status

  # The keys the run's locks took before it stopped, taken again, in the order the run
  # took them: a restart let them go. A lock that finds its key held meanwhile shows
  # waiting, as it did the first time, and completed again once it holds it; one whose
  # wait would never end (`Nodes.Lock.hold/4`) fails. What it let through before then
  # stands, but feeds nothing on (`cut_below/3`), so nothing below it runs without
  # the key: a lock below it is not taken again, and shows skipped. The cut is not
  # kept: a later resume makes it again from the locks it finds failed or skipped
  # though they took a key, which only a resume makes.
  defp hold_again(flow_id, run_id, graph, walked) do
    Enum.reduce(Graph.order(graph), walked, fn id, acc ->
      case {acc.status[id], graph.nodes[id], acc.outputs[id]} do
        {"completed", %{"type" => "lock"} = node, %{"key" => key}} when is_binary(key) ->
          if MapSet.member?(acc.cut, id),
            do: skip(flow_id, run_id, id, acc),
            else: take_again(flow_id, run_id, graph, node, key, acc)

        {status, %{"type" => "lock"}, %{"key" => key}}
        when status in ~w(failed skipped) and is_binary(key) ->
          cut_below(graph, id, acc)

        _ ->
          acc
      end
    end)
  end

  defp take_again(flow_id, run_id, graph, node, key, acc) do
    park = fn wait -> park(flow_id, run_id, node["id"], wait, checkpoint(graph, acc)) end

    case Nodes.Lock.hold(key, waiting(flow_id, run_id, node["id"]), nil, park) do
      :ok ->
        set_node(flow_id, run_id, node["id"], %{"status" => "completed"})
        acc

      {:error, message} ->
        cut_below(graph, node["id"], fail(flow_id, run_id, node, message, acc))
    end
  end

  # Cuts off the completed nodes below `id`, through the completed nodes there, along
  # the edges that carried a value (`supplied?/3`): a node fed only past a branch
  # `id` did not take used nothing from it.
  defp cut_below(graph, id, acc) do
    for {_, %{"from" => %{"nodeId" => ^id} = from, "to" => %{"nodeId" => next}}} <- graph.edges,
        acc.status[next] == "completed",
        supplied?(acc, graph, from),
        reduce: acc do
      acc ->
        if MapSet.member?(acc.cut, next),
          do: acc,
          else: cut_below(graph, next, %{acc | cut: MapSet.put(acc.cut, next)})
    end
  end

  # Shows the node, and its run, waiting on something outside the MC.
  defp waiting(flow_id, run_id, id),
    do: fn -> set_node(flow_id, run_id, id, %{"status" => "waiting"}, "waiting") end

  @doc """
  Whether `run` waits on a proposal a person has to decide: the run waits, and its
  waiting node is a proposal. Such a run outlives a restart.
  """
  def proposal_waits?(%{"status" => "waiting", "nodes" => nodes}) when is_map(nodes) do
    Enum.any?(nodes, fn {_, entry} -> match?(%{"status" => "waiting", "proposal" => _}, entry) end) and
      not Enum.any?(nodes, fn {_, entry} -> entry["status"] == "running" end)
  end

  def proposal_waits?(_run), do: false

  @doc """
  Records the person's `decision` ("approved" or "rejected") on the proposal node
  `node_id` waits on, once: a proposal decided already, or a node not waiting on one,
  answers `{:error, message}`.
  """
  def decide(flow_id, run_id, node_id, decision) when decision in ~w(approved rejected) do
    Streams.transact(Flows.stream_id(flow_id), :flow, fn state ->
      with %{"status" => "waiting"} = run <- StreamState.get(state, "flowRun")[run_id],
           %{"status" => "waiting", "proposal" => _} = entry <- run["nodes"][node_id],
           false <- Map.has_key?(entry, "decision") do
        next = put_in(run, ["nodes", node_id, "decision"], decision)
        {[{"flowRun", run_id, Patch.diff(run, next)}], {:ok, next}}
      else
        true -> {[], {:error, "That proposal was decided already."}}
        _ -> {[], {:error, "That run is not waiting on a proposal there."}}
      end
    end)
  end

  defp orphaned(flow_id, run_id),
    do: failed(flow_id, run_id, "Its trigger was removed from the flow before it ran.")

  defp failed(flow_id, run_id, error) do
    update(flow_id, run_id, fn run ->
      %{run | "status" => "failed", "endedAt" => Entities.now(), "error" => error}
    end)
  end

  # A plugin's pure type whose sandbox could not boot says why (`HalC2.Plugins.why_missing/1`).
  defp missing(type),
    do: HalC2.Plugins.why_missing(type) || "There is no node type #{type} on this MC."

  defp step(flow_id, run_id, graph, node, {fired, payload}, acc) do
    id = node["id"]
    spec = NodeTypes.spec(node["type"])
    edges = Graph.inputs(graph, id)
    done = Enum.filter(edges, &fed_by?(acc, graph, &1["from"]))
    required = if spec, do: for(%{"optional" => false} = p <- spec["inputs"], do: p), else: []

    cond do
      spec != nil and spec["role"] == "source" and id != fired ->
        skip(flow_id, run_id, id, acc)

      edges != [] and done == [] ->
        skip(flow_id, run_id, id, acc)

      Enum.any?(required, &(fed?(edges, &1["id"]) and not fed?(done, &1["id"]))) ->
        skip(flow_id, run_id, id, acc)

      spec == nil ->
        fail(flow_id, run_id, node, missing(node["type"]), acc)

      missing = Enum.find(required, &(not fed?(edges, &1["id"]))) ->
        fail(flow_id, run_id, node, "Nothing is connected to #{missing["label"]}.", acc)

      true ->
        # The output each input reads: its first feeder that completed, in the run's order.
        sources =
          done
          |> Enum.sort_by(&acc.rank[&1["from"]["nodeId"]], :desc)
          |> Map.new(&{&1["to"]["port"], &1["from"]})

        inputs =
          Map.new(sources, fn {port, from} ->
            {port, get_in(acc.outputs, [from["nodeId"], from["port"]])}
          end)

        run_node(flow_id, run_id, graph, node, spec, {inputs, sources}, payload, acc)
    end
  end

  defp fed?(edges, port), do: Enum.any?(edges, &(&1["to"]["port"] == port))

  # An output feeds its edges once its node completed, and was not cut off below a
  # lock a resumed run lost (`hold_again/4`), if it carried a value (`supplied?/3`).
  defp fed_by?(acc, graph, %{"nodeId" => from} = output) do
    acc.status[from] == "completed" and not MapSet.member?(acc.cut, from) and
      supplied?(acc, graph, output)
  end

  # Whether a node's output carried a value: a branching node's only on the branches it
  # took, every other node's on all of them.
  defp supplied?(acc, graph, %{"nodeId" => from, "port" => port}) do
    Map.has_key?(acc.outputs[from] || %{}, port) or
      not NodeTypes.branches?(graph.nodes[from]["type"])
  end

  defp run_node(flow_id, run_id, graph, node, spec, {inputs, sources}, payload, acc) do
    id = node["id"]
    pending = Map.get(acc.pending, id)
    if pending == nil, do: start_node(flow_id, run_id, id)

    ctx = %{
      flow_id: flow_id,
      run_id: run_id,
      node_id: id,
      owner: acc.owner,
      trigger: if(spec["role"] == "source", do: payload),
      waiting: waiting(flow_id, run_id, id),
      park: fn wait -> park(flow_id, run_id, id, wait, checkpoint(graph, acc)) end,
      pending: pending,
      propose: fn text -> propose(flow_id, run_id, id, text, checkpoint(graph, acc)) end,
      approved?: fn port -> approved?(flow_id, run_id, graph, sources[port]) end,
      thread: fn thread_id -> put_thread(flow_id, run_id, id, thread_id) end,
      item_thread: fn n, thread_id -> item_thread(flow_id, run_id, id, n, thread_id) end,
      allowed?: fn permission, name, value ->
        Flows.allowed?(flow_id, id, permission, name, value)
      end,
      counts: fn counts -> set_node(flow_id, run_id, id, %{"counts" => counts}) end,
      bill: biller(flow_id, run_id, id, spec["limits"])
    }

    acc = %{acc | pending: Map.delete(acc.pending, id)}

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

  # What the node asks before each request it makes (`HalC2.Flows.Meter`): `:ok` for
  # what does not bill, else one billed request taken from its meter, or why not.
  # Whether a person or an agent asked for the run is read from its receipt, once.
  defp biller(_flow_id, _run_id, _id, nil), do: fn _what -> :ok end

  defp biller(flow_id, run_id, id, limits) do
    asked? = asked?(flow_id, run_id)

    fn what ->
      if Meter.billed?(limits, what),
        do: Flows.bill(flow_id, id, run_id, limits, asked?),
        else: :ok
    end
  end

  defp asked?(flow_id, run_id) do
    case Streams.get(Flows.stream_id(flow_id), "flowRun", run_id) do
      %{"trigger" => %{"byHand" => true}} ->
        true

      %{"trigger" => %{"nodeId" => fired}} ->
        graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))
        (graph.nodes[fired] || %{})["type"] == "trigger.mcpTool"

      _ ->
        false
    end
  end

  # Shows the node waiting on its proposal, and waits for the person's decision on it
  # (`decide/4`), which a decision made before a restart, or the one that woke the run
  # (`parked/3`), already is. The run gives up its flow's turn as it starts to wait
  # (`Live.waits/2`), so the flow's next run goes, and walks on once decided without
  # taking it back.
  defp propose(flow_id, run_id, id, text, checkpoint) do
    case decision(flow_id, run_id, id) do
      :waits ->
        with :ok <- State.put_checkpoint(flow_id, run_id, checkpoint) do
          set_node(flow_id, run_id, id, %{"status" => "waiting", "proposal" => text}, "waiting")
          Flows.Live.waits(flow_id, run_id)
          park(flow_id, run_id, {:proposal, id})
        end

      decided ->
        decided
    end
  end

  # Whether the output an input read its value from (`step/6`) is the "approved" output
  # of a proposal a person approved in this run. Only that output counts: another
  # feeder of the same input may have supplied the value. `decide/4` is all that puts a
  # decision on a node's entry, so a proposal set to apply, which approves with no one
  # asked, is not.
  defp approved?(flow_id, run_id, graph, %{"nodeId" => from, "port" => "approved"}) do
    (graph.nodes[from] || %{})["type"] == "proposal" and
      get_in(Streams.get(Flows.stream_id(flow_id), "flowRun", run_id) || %{}, [
        "nodes",
        from,
        "decision"
      ]) == "approved"
  end

  defp approved?(_flow_id, _run_id, _graph, _source), do: false

  # The decision on the proposal node `id`, `:waits` while there is none.
  defp decision(flow_id, run_id, id) do
    case Streams.get(Flows.stream_id(flow_id), "flowRun", run_id) do
      %{"nodes" => %{^id => %{"decision" => decision}}} -> {:ok, decision}
      %{"status" => status} when status not in @ended -> :waits
      _ -> {:error, "The run ended before the proposal was decided."}
    end
  end

  # A run waits on a proposal for days, or on another run's lock, an agent's turn, or
  # a for each's agent items, with nothing of this module's or its node's code on its
  # stack: a release upgrade that changes either twice would otherwise refuse while it
  # waits (`{:old_processes, M}`). The run's process stays, with its lock keys, its
  # place among its flow's runs and its Live's watch on it, and hibernates, which
  # empties its stack, into `parked/3`. That walks on, on the module's newest code,
  # from the checkpoint (`checkpoint/2`), the way a restart's resume does, and ends
  # the process with what the run came to.
  defp park(flow_id, run_id, id, ref, checkpoint) when is_reference(ref),
    do: park(flow_id, run_id, id, {:lock, ref}, checkpoint)

  defp park(flow_id, run_id, _id, {:lock, _} = wait, checkpoint) do
    case State.put_checkpoint(flow_id, run_id, checkpoint) do
      :ok -> park(flow_id, run_id, wait)
      # With nothing to walk on from, it waits where it is.
      {:error, _} -> :wait_here
    end
  end

  defp park(flow_id, run_id, id, {:agent, state}, checkpoint) do
    case State.put_checkpoint(flow_id, run_id, checkpoint) do
      :ok ->
        timer = arm_wait(state.deadline)
        park(flow_id, run_id, {:agent, id, state, timer})

      {:error, _} ->
        :wait_here
    end
  end

  defp park(flow_id, run_id, id, {:for_each, state, deadline}, checkpoint) do
    case State.put_checkpoint(flow_id, run_id, checkpoint) do
      :ok ->
        timer = arm_wait(deadline)
        park(flow_id, run_id, {:for_each, id, state, deadline, timer})

      {:error, _} ->
        :wait_here
    end
  end

  defp park(flow_id, run_id, wait),
    do: :proc_lib.hibernate(__MODULE__, :parked, [flow_id, run_id, wait])

  defp arm_wait(deadline) do
    delay = min(max(deadline - System.monotonic_time(:millisecond), 0), @recheck)
    tag = make_ref()
    timer = Process.send_after(self(), {:flow_wait, tag}, delay)
    {timer, tag}
  end

  defp cancel_wait({timer, _tag}), do: Process.cancel_timer(timer, async: true, info: false)

  @doc false
  # Where a parked run wakes, on any message. Whatever woke it is read and let go
  # before it looks, so word that comes as it looks wakes it again: a decision on its
  # proposal (`nudge/2`), the `:DOWN` of the lock's holder it waits for, a thread
  # stream commit, or its recheck/cap timer. It walks on once that came, ending its
  # process with `{:shutdown, {:ran, {run, answer}}}` for its Live, and parks again
  # otherwise. A run that ended meanwhile (cancelled) just ends.
  def parked(flow_id, run_id, wait) do
    woken = drain(wait, false)

    case wait do
      {:proposal, id} ->
        case decision(flow_id, run_id, id) do
          :waits -> park(flow_id, run_id, wait)
          {:ok, _} -> exit({:shutdown, {:ran, walk_again(flow_id, run_id)}})
          {:error, _} -> exit(:normal)
        end

      {:lock, _} when woken ->
        exit({:shutdown, {:ran, walk_again(flow_id, run_id)}})

      {:lock, _} ->
        park(flow_id, run_id, wait)

      {:agent, id, state, timer} ->
        if Nodes.AgentRun.ready?(state) do
          cancel_wait(timer)
          exit({:shutdown, {:ran, walk_again(flow_id, run_id, %{id => state})}})
        else
          timer = if woken, do: arm_wait(state.deadline), else: timer
          park(flow_id, run_id, {:agent, id, state, timer})
        end

      {:for_each, id, state, deadline, timer} ->
        if Nodes.ForEach.ready?(state) do
          cancel_wait(timer)
          exit({:shutdown, {:ran, walk_again(flow_id, run_id, %{id => state})}})
        else
          timer = if woken, do: arm_wait(deadline), else: timer
          park(flow_id, run_id, {:for_each, id, state, deadline, timer})
        end
    end
  end

  defp drain({:lock, ref} = wait, woken) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> drain(wait, true)
      _ -> drain(wait, woken)
    after
      0 -> woken
    end
  end

  defp drain({:agent, _, _, {_timer, tag}} = wait, woken), do: drain_wait(wait, tag, woken)

  defp drain({:for_each, _, _, _, {_timer, tag}} = wait, woken),
    do: drain_wait(wait, tag, woken)

  defp drain(wait, woken) do
    receive do
      _ -> drain(wait, woken)
    after
      0 -> woken
    end
  end

  defp drain_wait(wait, tag, woken) do
    receive do
      {:flow_wait, ^tag} -> drain_wait(wait, tag, true)
      _ -> drain_wait(wait, tag, woken)
    after
      0 -> woken
    end
  end

  @doc """
  Wakes the run `run_id`, parked on a proposal, to read the decision just made on it.
  A run with no process waits for its flow's next `Live` to take it up again.
  """
  def nudge(flow_id, run_id) do
    for {pid, _} <- Registry.lookup(HalC2.Flows.Registry, {:run, flow_id, run_id}),
        do: send(pid, {:flow_decided, run_id})

    :ok
  rescue
    # The flows' processes are restarting, the registry with them: the take-over that
    # follows resumes the run, and reads the decision as it does.
    ArgumentError -> :ok
  end

  # What a resumed run walks on with (`restore/2`): the graph this run walks, whose
  # owner it runs as, its tool answer if set, and every output so far, whole.
  defp checkpoint(graph, acc),
    do: %{
      "graph" => %{"nodes" => graph.nodes, "edges" => graph.edges},
      "owner" => acc.owner,
      "answer" => acc.answer,
      "outputs" => acc.outputs
    }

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
    :exit, reason ->
      # A cancel that stopped the node's git ends the run here, not as a failed node.
      HalC2.Git.exit_if_stopped()
      {:error, "The node stopped: #{inspect(reason, limit: 5)}"}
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

    %{
      acc
      | status: Map.put(acc.status, node["id"], "failed"),
        failure: acc.failure || "#{label(node)}: #{message}"
    }
  end

  defp label(node),
    do: node["label"] || (NodeTypes.spec(node["type"]) || %{})["label"] || node["type"]

  # Shows the node running, but for one a resumed run finds waiting on its proposal:
  # it waits on, so a restart before it asks again still finds the run waiting.
  defp start_node(flow_id, run_id, id) do
    update(flow_id, run_id, fn run ->
      case run["nodes"][id] do
        %{"status" => "waiting", "proposal" => _} ->
          run

        _ ->
          fields = %{"status" => "running", "startedAt" => Entities.now()}
          Map.update!(run, "nodes", &Map.update(&1, id, fields, fn e -> Map.merge(e, fields) end))
      end
    end)
  end

  # Keeps the thread the node's agent starts on it, or lets it go (`thread_id` nil)
  # when it did not start.
  defp put_thread(flow_id, run_id, id, nil),
    do:
      update(
        flow_id,
        run_id,
        &update_in(&1, ["nodes", id], fn e -> Map.delete(e || %{}, "threadId") end)
      )

  defp put_thread(flow_id, run_id, id, thread_id),
    do: set_node(flow_id, run_id, id, %{"threadId" => thread_id})

  # Keeps the thread item `n` of a for each started on its node, under `itemThreads`,
  # or lets it go (`thread_id` nil) as the item ends: a cancel stops the turns still
  # going there, and none an item finished.
  defp item_thread(flow_id, run_id, id, n, thread_id) do
    update(flow_id, run_id, fn run ->
      update_in(run, ["nodes", id], fn entry ->
        entry = entry || %{}
        threads = entry["itemThreads"] || %{}

        threads =
          if thread_id,
            do: Map.put(threads, Integer.to_string(n), thread_id),
            else: Map.delete(threads, Integer.to_string(n))

        if threads == %{},
          do: Map.delete(entry, "itemThreads"),
          else: Map.put(entry, "itemThreads", threads)
      end)
    end)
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
          case fun.(run) do
            ^run -> {[], run}
            next -> {[{"flowRun", run_id, Patch.diff(run, next)}], next}
          end
      end
    end)
  end

  # --- ends from outside the run -------------------------------------------------------

  @doc "Ends a run that was cancelled: what was going is cancelled, what had not started skipped."
  def cancel(flow_id, run_id) do
    run = update(flow_id, run_id, &stopped(&1, "cancelled", "cancelled", nil))
    State.drop_checkpoint(flow_id, run_id)
    run
  end

  @doc "Ends a run whose task stopped before it ended it."
  def crashed(flow_id, run_id, reason) do
    message = "The run stopped: #{inspect(reason, limit: 5)}"
    run = update(flow_id, run_id, &stopped(&1, "failed", "failed", message))
    State.drop_checkpoint(flow_id, run_id)
    run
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
