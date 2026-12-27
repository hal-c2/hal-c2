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
  process parks with an empty stack (`parked/4`), so it holds nothing back of a
  release upgrade, and wakes to walk on from that checkpoint. A run waiting on
  another's lock, an agent's turn (`HalC2.Flows.Nodes.AgentRun`), or a for each's
  agent items (`HalC2.Flows.Nodes.ForEach`) parks the same way.

  A flow that does not keep its triggers' values (`keepTriggerValues` false) hands them
  to the nodes downstream as any other, but never writes them, nor what is built from
  them: the fired trigger's outputs are withheld, and so is every output of a node that
  read a withheld one, but those its type says cannot carry it
  (`c:HalC2.Flows.NodeType.own_outputs/0`). Its file marks each `"kept" => false`, its
  receipt lists them as `notKept`, and its checkpoint names them with what tells each
  again: the trigger output it carries, or a keyed digest of it (`digest/1`). What such
  a node says as it fails may hold the value too, so its receipt says only that it
  failed. The one text that shows is a proposal's, for as long as it waits: a person
  has to read it to decide.

  A parked run holds the withheld values in its process and has them back as it wakes.
  One resumed after a restart reads the trigger's again from where they came from
  (`c:HalC2.Flows.NodeType.reread/2`) and works out again what a node made of them where
  that changes nothing outside (`c:HalC2.Flows.NodeType.recompute/2`). It never runs a
  node a second time for its text. What stays lost fails the node that reads it, saying
  the flow does not keep it, as it does a tool answer that answered with one, rather
  than answer its caller empty.
  """

  alias HalC2.Flows
  alias HalC2.Flows.{Graph, Meter, NodeType, NodeTypes, Nodes, State}
  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState, Streams}

  require Logger

  @preview_bytes 2 * 1024
  @recheck 5_000
  @restarted "The MC restarted during this run."
  @not_kept "This flow does not keep its trigger's values, so the run no longer has the value this node reads. Turn on keeping them to take such a run up again."
  @why_hidden "This flow does not keep its trigger's values, so why is not shown."
  @not_shown "The node failed on a value this flow does not keep, so what it said is not shown. Turn on keeping its trigger's values to see why."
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
        guarded(flow_id, run_id, fn -> walk(flow_id, run_id, graph, node_id, payload) end)
    end
  end

  # Runs `fun`, the walk of a run or part of it. A task that crashes is logged with its
  # arguments, and its reason goes on the receipt (`crashed/3`), which either way can
  # hold the trigger's values: in a flow that does not keep them, only the kind of the
  # crash is logged, and the task ends with that alone.
  defp guarded(flow_id, run_id, fun) do
    if Flows.keeps_trigger_values?(Flows.get(flow_id)) do
      fun.()
    else
      try do
        fun.()
      catch
        :exit, reason when reason in [:normal, :shutdown] ->
          exit(reason)

        :exit, {:shutdown, _} = reason ->
          exit(reason)

        kind, reason ->
          what = with :error <- kind, do: inspect(Exception.normalize(:error, reason).__struct__)
          Logger.error("Flow #{flow_id}'s run #{run_id} stopped (#{what}).")
          exit({:shutdown, {:withheld, what}})
      end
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
    flow = Flows.get(flow_id) || %{}

    %{
      outputs: %{},
      status: %{},
      pending: %{},
      answer: nil,
      failure: nil,
      # Completed before a restart, but below a lock the resumed run could not take
      # again (`hold_again/4`): shown as they were, they feed nothing on.
      cut: MapSet.new(),
      owner: flow["owner"] || %{"type" => "user"},
      rank: order |> Enum.with_index() |> Map.new(),
      keep?: Flows.keeps_trigger_values?(flow),
      # The values the run does not keep, `{node, port}` (or `:answer`) to its origin: the
      # trigger output it carries, or `%{"digest" => digest}` for one a node built. And
      # those a resume could not get back.
      raw: %{},
      lost: MapSet.new(),
      # The fired trigger and what it reads its values again by (`reread/2`).
      trigger: nil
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
    guarded(flow_id, run_id, fn -> walk_again(flow_id, run_id) end)
  end

  # `held` is the values the run does not keep, as its parked process held them.
  defp walk_again(flow_id, run_id, pending \\ %{}, held \\ %{}) do
    case Streams.get(Flows.stream_id(flow_id), "flowRun", run_id) do
      %{"status" => status} = run when status in @ended ->
        {run, nil}

      %{"trigger" => %{"nodeId" => fired}} = run ->
        {graph, walk, outputs} = restore(flow_id, run_id, held)
        walk = %{walk | pending: pending}
        walked = rework(graph, settled(run, graph, outputs, walk))
        walked = answer_again(flow_id, run_id, graph, walked)
        walked = hold_again(flow_id, run_id, graph, walked)
        walk_on(flow_id, run_id, graph, {fired, nil}, walked)

      _ ->
        {nil, nil}
    end
  end

  # The graph the run started with, its walk and its nodes' outputs, from its
  # checkpoint, with the values it did not keep back in them (`refill/5`). A
  # run that waited before runs kept one walks the flow as it is now, with the outputs
  # its file kept.
  defp restore(flow_id, run_id, held) do
    case State.checkpoint(flow_id, run_id) do
      %{"graph" => %{"nodes" => nodes, "edges" => edges}, "outputs" => outputs} = kept ->
        graph = Graph.new(nodes, edges)

        walk = %{
          walk(flow_id, Graph.order(graph))
          | owner: kept["owner"],
            answer: kept["answer"]
        }

        {walk, outputs} = refill(kept["notKept"], graph, held, walk, outputs)
        {graph, walk, outputs}

      _ ->
        graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))
        kept = State.outputs(flow_id, run_id)

        outputs =
          Map.new(kept, fn {id, ports} ->
            {id, for({port, %{"value" => value}} <- ports, into: %{}, do: {port, value})}
          end)

        lost = for {id, ports} <- kept, {port, %{"kept" => false}} <- ports, do: {id, port}
        walk = walk(flow_id, Graph.order(graph))
        {graph, %{walk | lost: MapSet.new(lost)}, outputs}
    end
  end

  # Puts back the values a checkpoint left out (`checkpoint/2`): as the parked process
  # held them, else read again from the trigger (`reread/2`). What neither has is lost,
  # unless it can be worked out again (`rework/2`), and fails the node that reads it
  # (`step/6`).
  defp refill(nil, _graph, _held, walk, outputs), do: {walk, outputs}

  defp refill(not_kept, graph, held, walk, outputs) do
    raw =
      for {id, ports} <- not_kept["outputs"] || %{},
          {port, origin} <- ports,
          into: %{},
          do: {{id, port}, origin}

    raw = if not_kept["answer"], do: Map.put(raw, :answer, not_kept["answer"]), else: raw
    walk = %{walk | raw: raw, trigger: not_kept["trigger"]}

    again =
      if Enum.all?(Map.keys(raw), &Map.has_key?(held, &1)),
        do: %{},
        else: reread(graph, not_kept["trigger"])

    Enum.reduce(raw, {walk, outputs}, fn {key, origin}, {walk, outputs} ->
      case Map.fetch(held, key) do
        {:ok, value} -> put_raw(key, value, walk, outputs)
        :error when is_map_key(again, origin) -> put_raw(key, again[origin], walk, outputs)
        :error -> {%{walk | lost: MapSet.put(walk.lost, key)}, outputs}
      end
    end)
  end

  defp put_raw(:answer, value, walk, outputs), do: {%{walk | answer: value}, outputs}

  defp put_raw({id, port}, value, walk, outputs),
    do: {walk, Map.update(outputs, id, %{port => value}, &Map.put(&1, port, value))}

  # Works out again what the run's nodes built from the values it does not keep, in the
  # order they ran: a value lost that another output still carries (a proposal passing a
  # template's text on), else what the node's type answers for the same inputs with
  # nothing done outside (`NodeTypes.recompute/3`). Each only as it was (`digest/1`).
  defp rework(graph, acc) do
    acc =
      Enum.reduce(Graph.order(graph), acc, fn id, acc ->
        lost = for {^id, _} = key <- acc.lost, do: key

        case Enum.reduce(lost, acc, &carried_again/2) do
          %{status: %{^id => "completed"}} = acc -> built_again(graph, graph.nodes[id], lost, acc)
          acc -> acc
        end
      end)

    if MapSet.member?(acc.lost, :answer), do: carried_again(:answer, acc), else: acc
  end

  defp carried_again(key, acc) do
    origin = acc.raw[key]

    same =
      Enum.find(acc.raw, fn {other, from} ->
        origin != nil and from == origin and not MapSet.member?(acc.lost, other)
      end)

    if same, do: found(key, value(acc, elem(same, 0)), acc), else: acc
  end

  defp built_again(graph, node, lost, acc) do
    {inputs, sources} = inputs(graph, acc, node["id"])

    with [_ | _] = lost <- Enum.filter(lost, &MapSet.member?(acc.lost, &1)),
         false <- Enum.any?(sources, fn {_, from} -> lost?(acc, from) end),
         {:ok, outputs} <-
           safely(fn -> NodeTypes.recompute(node["type"], inputs, node["config"] || %{}) end) do
      for {_, port} = key <- lost,
          %{"digest" => digest} <- [acc.raw[key]],
          is_map_key(outputs, port),
          Plug.Crypto.secure_compare(digest, digest(outputs[port])),
          reduce: acc,
          do: (acc -> found(key, outputs[port], acc))
    else
      _ -> acc
    end
  end

  defp found(key, value, acc) do
    {acc, outputs} = put_raw(key, value, acc, acc.outputs)
    %{acc | outputs: outputs, lost: MapSet.delete(acc.lost, key)}
  end

  # A value the run holds, by its key in `raw`.
  defp value(acc, :answer), do: acc.answer
  defp value(acc, {id, port}), do: get_in(acc.outputs, [id, port])

  # The fired trigger's outputs read again from where they came from, each only as it
  # was when the trigger fired (`digests/1`): what reads otherwise now, as a turn's
  # answer gone or a later one under the same run id, is lost rather than taken for it.
  defp reread(graph, %{"nodeId" => id, "ref" => ref, "digests" => digests})
       when is_map(ref) and is_map(digests) do
    with %{"type" => type} = node <- graph.nodes[id],
         {:ok, outputs} when is_map(outputs) <-
           NodeTypes.reread(type, ref, node["config"] || %{}) do
      for {port, value} <- outputs,
          is_binary(digests[port]),
          Plug.Crypto.secure_compare(digests[port], digest(value)),
          into: %{},
          do: {port, value}
    else
      _ -> %{}
    end
  end

  defp reread(_graph, _trigger), do: %{}

  # A keyed digest of each of a fired trigger's outputs, which tells a value read again
  # from the one it fired with without keeping that value (as it does one worked out
  # again, `rework/2`): keyed, as a short value's
  # plain hash could be guessed back. The key is the MC's, kept in its secret store, so
  # it outlives a restart; without a store, one for this boot, and a value read again
  # after a restart is lost.
  defp digests(outputs), do: Map.new(outputs, fn {port, value} -> {port, digest(value)} end)

  defp digest(value),
    do:
      :crypto.mac(:hmac, :sha256, digest_key(), :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode64(padding: false)

  @digest_key "flow-trigger-digest-key"
  defp digest_key do
    home = HalC2.Paths.data_dir()

    case :persistent_term.get({__MODULE__, :digest_key, home}, nil) do
      nil ->
        key = load_digest_key()
        HalC2.PersistentTerm.put({__MODULE__, :digest_key, home}, key)
        key

      key ->
        key
    end
  end

  defp load_digest_key do
    case HalC2.Secrets.get_or_create(@digest_key, fn -> :crypto.strong_rand_bytes(32) end) do
      <<_::binary-size(32)>> = key -> key
      _ -> :crypto.strong_rand_bytes(32)
    end
  rescue
    _ -> :crypto.strong_rand_bytes(32)
  end

  # The tool answer a resumed run answers with, which neither `refill/5` nor `rework/2`
  # could get back when it was a value the run did not keep: its tool answer fails, as a node
  # that reads a value lost so does (`step/6`), so the caller is not answered empty.
  # The one that answered is the last of them to complete, as `put_answer/4` keeps.
  defp answer_again(flow_id, run_id, graph, acc) do
    answered =
      if MapSet.member?(acc.lost, :answer) do
        graph.nodes
        |> Map.values()
        |> Enum.filter(&(&1["type"] == "tool.answer" and acc.status[&1["id"]] == "completed"))
        |> Enum.max_by(&acc.rank[&1["id"]], fn -> nil end)
      end

    if answered, do: fail(flow_id, run_id, answered, @not_kept, acc), else: acc
  end

  # What the run's nodes did before it stopped, as a walk. The outputs of a lock that
  # completed and then failed or was skipped as a resumed run took its keys again stay
  # with it: they are what tells the next resume it was lost (`hold_again/4`).
  defp settled(run, graph, kept, walk) do
    for {id, %{"status" => shown} = entry} <- run["nodes"] || %{},
        Map.has_key?(graph.nodes, id),
        status = restored(shown, graph.nodes[id], kept[id], key_lost?(walk, id)),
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

  # A lock shown waiting whose output the run kept, or withheld (`refill/5`), had
  # completed: it waited to take its key again (`hold_again/4`) when
  # the MC stopped, and takes it again as before, or fails if the key is lost.
  defp restored("waiting", %{"type" => "lock"}, %{"key" => key}, _lost) when is_binary(key),
    do: "completed"

  defp restored("waiting", %{"type" => "lock"}, _kept, true), do: "completed"
  defp restored(status, _node, _kept, _lost), do: status

  defp key_lost?(walk, id), do: MapSet.member?(walk.lost, {id, "key"})

  # The keys the run's locks took before it stopped, taken again, in the order the run
  # took them: a restart let them go. A lock that finds its key held meanwhile shows
  # waiting, as it did the first time, and completed again once it holds it; one whose
  # wait would never end (`Nodes.Lock.hold/4`) fails. What it let through before then
  # stands, but feeds nothing on (`cut_below/3`), so nothing below it runs without
  # the key: a lock below it is not taken again, and shows skipped. A lock whose key was
  # a value the run did not keep, and could not get back (`rework/2`), cannot take it
  # again, so fails the same way. The cut is not kept: a later resume makes it
  # again from the locks it finds failed or skipped though they took a key, which only a
  # resume makes.
  defp hold_again(flow_id, run_id, graph, walked) do
    Enum.reduce(Graph.order(graph), walked, fn id, acc ->
      case {acc.status[id], graph.nodes[id], held_key(acc, id)} do
        {"completed", %{"type" => "lock"} = node, key} when is_binary(key) or key == :lost ->
          cond do
            MapSet.member?(acc.cut, id) -> skip(flow_id, run_id, id, acc)
            key == :lost -> cut_below(graph, id, fail(flow_id, run_id, node, @not_kept, acc))
            true -> take_again(flow_id, run_id, graph, node, key, acc)
          end

        {status, %{"type" => "lock"}, key}
        when status in ~w(failed skipped) and (is_binary(key) or key == :lost) ->
          cut_below(graph, id, acc)

        _ ->
          acc
      end
    end)
  end

  # The key a lock took, `:lost` when a resume could not get it back, else nil.
  defp held_key(acc, id) do
    case acc.outputs[id] do
      %{"key" => key} when is_binary(key) -> key
      _ -> if key_lost?(acc, id), do: :lost
    end
  end

  defp take_again(flow_id, run_id, graph, node, key, acc) do
    park = fn wait -> park(flow_id, run_id, node["id"], wait, saved(graph, acc)) end

    case Nodes.Lock.hold(key, waiting(flow_id, run_id, node["id"]), nil, park) do
      :ok ->
        set_node(flow_id, run_id, node["id"], %{"status" => "completed"})
        acc

      {:error, message} ->
        # The lock's own words name its key.
        message = if is_map_key(acc.raw, {node["id"], "key"}), do: @not_shown, else: message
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
    done = fed(graph, acc, id)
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
        {inputs, sources} = inputs(graph, acc, id)

        if Enum.any?(sources, fn {_, from} -> lost?(acc, from) end),
          do: fail(flow_id, run_id, node, @not_kept, acc),
          else: run_node(flow_id, run_id, graph, node, spec, {inputs, sources}, payload, acc)
    end
  end

  # The edges into the node that carry a value.
  defp fed(graph, acc, id),
    do: graph |> Graph.inputs(id) |> Enum.filter(&fed_by?(acc, graph, &1["from"]))

  # The node's inputs by port, and the output each reads: its first feeder that
  # completed, in the run's order.
  defp inputs(graph, acc, id) do
    sources =
      graph
      |> fed(acc, id)
      |> Enum.sort_by(&acc.rank[&1["from"]["nodeId"]], :desc)
      |> Map.new(&{&1["to"]["port"], &1["from"]})

    {Map.new(sources, fn {port, from} -> {port, value(acc, {from["nodeId"], from["port"]})} end),
     sources}
  end

  defp lost?(acc, %{"nodeId" => from, "port" => port}), do: MapSet.member?(acc.lost, {from, port})

  defp fed?(edges, port), do: Enum.any?(edges, &(&1["to"]["port"] == port))

  # An output feeds its edges once its node completed, and was not cut off below a
  # lock a resumed run lost (`hold_again/4`), if it carried a value (`supplied?/3`).
  defp fed_by?(acc, graph, %{"nodeId" => from} = output) do
    acc.status[from] == "completed" and not MapSet.member?(acc.cut, from) and
      supplied?(acc, graph, output)
  end

  # Whether a node's output carried a value: a branching node's only on the branches it
  # took, every other node's on all of them.
  defp supplied?(acc, graph, %{"nodeId" => from, "port" => port} = output) do
    Map.has_key?(acc.outputs[from] || %{}, port) or lost?(acc, output) or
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
      park: fn wait -> park(flow_id, run_id, id, wait, saved(graph, acc)) end,
      pending: pending,
      propose: fn text -> propose(flow_id, run_id, id, text, saved(graph, acc)) end,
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
    withheld? = spec["role"] == "source" or reads_withheld?(graph, acc, id)

    case safely(fn -> NodeTypes.run(node["type"], inputs, node["config"] || %{}, ctx) end) do
      {:ok, outputs} when is_map(outputs) ->
        raw = if withheld?, do: raw_ports(acc, spec, outputs, sources), else: %{}

        typed =
          for %{"id" => port, "type" => type} <- spec["outputs"],
              Map.has_key?(outputs, port),
              into: %{},
              do: {port, typed(type, outputs[port], Map.has_key?(raw, port))}

        # Outputs the run cannot keep fail the node: `flow.run.value` would read nothing.
        case keep(flow_id, run_id, id, typed) do
          :ok ->
            done =
              %{"status" => "completed", "endedAt" => Entities.now()}
              |> put_preview(spec, Map.drop(outputs, Map.keys(raw)))
              |> put_not_kept(spec, raw)

            set_node(flow_id, run_id, id, done, "running")

            %{
              acc
              | outputs: Map.put(acc.outputs, id, outputs),
                status: Map.put(acc.status, id, "completed"),
                raw:
                  Map.merge(acc.raw, Map.new(raw, fn {port, origin} -> {{id, port}, origin} end))
            }
            |> put_trigger(node, spec, outputs)
            |> put_answer(node, inputs, sources)

          {:error, message} ->
            fail(flow_id, run_id, node, message, acc)
        end

      {:error, message} ->
        message = if withheld? and not acc.keep?, do: @not_shown, else: message
        fail(flow_id, run_id, node, message, acc)
    end
  end

  # Whether the node read a value the run does not keep. The id of a thread whose agent
  # was given one is kept, but what the thread says may hold it, so a node that is handed
  # the thread read one too.
  defp reads_withheld?(graph, acc, id) do
    {_, sources} = inputs(graph, acc, id)

    Enum.any?(sources, fn {_, %{"nodeId" => from, "port" => port}} ->
      is_map_key(acc.raw, {from, port}) or
        (thread?(graph.nodes[from], port) and reads_withheld?(graph, acc, from))
    end)
  end

  defp thread?(node, port) do
    outputs = (NodeTypes.spec(node["type"]) || %{})["outputs"] || []
    Enum.any?(outputs, &(&1["id"] == port and &1["type"] == "thread"))
  end

  # The outputs the run does not keep of a node that read one, each to its origin: a
  # fired trigger's every one, and any other node's but what its type says cannot carry
  # them.
  defp raw_ports(%{keep?: true}, _spec, _outputs, _sources), do: %{}

  defp raw_ports(_acc, %{"role" => "source"}, outputs, _sources),
    do: Map.new(outputs, fn {port, _} -> {port, port} end)

  defp raw_ports(acc, spec, outputs, sources) do
    own = NodeTypes.own_outputs(spec["type"])

    carried =
      for {_, from} <- sources,
          origin = acc.raw[{from["nodeId"], from["port"]}],
          do: {get_in(acc.outputs, [from["nodeId"], from["port"]]), origin}

    for {port, value} when value != nil <- outputs, port not in own, into: %{} do
      case List.keyfind(carried, value, 0) do
        {_, origin} -> {port, origin}
        nil -> {port, %{"digest" => digest(value)}}
      end
    end
  end

  defp typed(type, _value, true), do: %{"type" => type, "kept" => false}
  defp typed(type, value, false), do: %{"type" => type, "value" => value}

  defp put_trigger(%{keep?: false} = acc, node, %{"role" => "source"}, outputs) do
    trigger = %{
      "nodeId" => node["id"],
      "ref" => NodeTypes.ref(node["type"], outputs),
      "digests" => digests(outputs)
    }

    %{acc | trigger: trigger}
  end

  defp put_trigger(acc, _node, _spec, _outputs), do: acc

  # A tool answer's value is what the run answers its caller with, and withheld when the
  # output it reads is.
  defp put_answer(acc, %{"type" => "tool.answer"}, inputs, sources) do
    raw =
      case sources["value"] do
        %{"nodeId" => from, "port" => port} -> acc.raw[{from, port}]
        _ -> nil
      end

    raw = if raw, do: Map.put(acc.raw, :answer, raw), else: Map.delete(acc.raw, :answer)
    %{acc | answer: inputs["value"], raw: raw}
  end

  defp put_answer(acc, _node, _inputs, _sources), do: acc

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
  # (`parked/4`), already is. The run gives up its flow's turn as it starts to wait
  # (`Live.waits/2`), so the flow's next run goes, and walks on once decided without
  # taking it back.
  defp propose(flow_id, run_id, id, text, {checkpoint, held}) do
    case decision(flow_id, run_id, id) do
      :waits ->
        with :ok <- State.put_checkpoint(flow_id, run_id, checkpoint) do
          set_node(flow_id, run_id, id, %{"status" => "waiting", "proposal" => text}, "waiting")
          Flows.Live.waits(flow_id, run_id)
          park(flow_id, run_id, {:proposal, id}, held)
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
  # empties its stack, into `parked/4`. That walks on, on the module's newest code,
  # from the checkpoint (`checkpoint/2`), the way a restart's resume does, and ends
  # the process with what the run came to.
  defp park(flow_id, run_id, id, ref, checkpoint) when is_reference(ref),
    do: park(flow_id, run_id, id, {:lock, ref}, checkpoint)

  defp park(flow_id, run_id, _id, {:lock, _} = wait, {checkpoint, held}) do
    case State.put_checkpoint(flow_id, run_id, checkpoint) do
      :ok -> park(flow_id, run_id, wait, held)
      # With nothing to walk on from, it waits where it is.
      {:error, _} -> :wait_here
    end
  end

  defp park(flow_id, run_id, id, {:agent, state}, {checkpoint, held}) do
    case State.put_checkpoint(flow_id, run_id, checkpoint) do
      :ok ->
        timer = arm_wait(state.deadline)
        park(flow_id, run_id, {:agent, id, state, timer}, held)

      {:error, _} ->
        :wait_here
    end
  end

  defp park(flow_id, run_id, id, {:for_each, state, deadline}, {checkpoint, held}) do
    case State.put_checkpoint(flow_id, run_id, checkpoint) do
      :ok ->
        timer = arm_wait(deadline)
        park(flow_id, run_id, {:for_each, id, state, deadline, timer}, held)

      {:error, _} ->
        :wait_here
    end
  end

  defp park(flow_id, run_id, wait, held),
    do: :proc_lib.hibernate(__MODULE__, :parked, [flow_id, run_id, wait, held])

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
  # otherwise. A run that ended meanwhile (cancelled) just ends. `held` is the values
  # the run does not keep (`held/1`), which it walks on with.
  def parked(flow_id, run_id, wait, held),
    do: guarded(flow_id, run_id, fn -> woke(flow_id, run_id, wait, held) end)

  defp woke(flow_id, run_id, wait, held) do
    woken = drain(wait, false)

    case wait do
      {:proposal, id} ->
        case decision(flow_id, run_id, id) do
          :waits -> park(flow_id, run_id, wait, held)
          {:ok, _} -> exit({:shutdown, {:ran, walk_again(flow_id, run_id, %{}, held)}})
          {:error, _} -> exit(:normal)
        end

      {:lock, _} when woken ->
        exit({:shutdown, {:ran, walk_again(flow_id, run_id, %{}, held)}})

      {:lock, _} ->
        park(flow_id, run_id, wait, held)

      {:agent, id, state, timer} ->
        if Nodes.AgentRun.ready?(state) do
          cancel_wait(timer)
          exit({:shutdown, {:ran, walk_again(flow_id, run_id, %{id => state}, held)}})
        else
          timer = if woken, do: arm_wait(state.deadline), else: timer
          park(flow_id, run_id, {:agent, id, state, timer}, held)
        end

      {:for_each, id, state, deadline, timer} ->
        if Nodes.ForEach.ready?(state) do
          cancel_wait(timer)
          exit({:shutdown, {:ran, walk_again(flow_id, run_id, %{id => state}, held)}})
        else
          timer = if woken, do: arm_wait(deadline), else: timer
          park(flow_id, run_id, {:for_each, id, state, deadline, timer}, held)
        end
    end
  end

  @doc false
  # A run parked before `held` was, on a release that upgrades past it.
  def parked(flow_id, run_id, wait), do: parked(flow_id, run_id, wait, %{})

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

  # What a parked run takes up again with: its checkpoint, and what it holds instead.
  defp saved(graph, acc), do: {checkpoint(graph, acc), held(acc)}

  # What a resumed run walks on with (`restore/3`): the graph this run walks, whose
  # owner it runs as, its tool answer if set, and every output so far, whole, but for
  # the values it does not keep, which `notKept` names instead (`refill/5`).
  defp checkpoint(graph, acc) do
    outputs =
      Enum.reduce(acc.raw, acc.outputs, fn
        {{id, port}, _}, outputs when is_map_key(outputs, id) ->
          Map.update!(outputs, id, &Map.delete(&1, port))

        _, outputs ->
          outputs
      end)

    %{
      "graph" => %{"nodes" => graph.nodes, "edges" => graph.edges},
      "owner" => acc.owner,
      "answer" => if(Map.has_key?(acc.raw, :answer), do: nil, else: acc.answer),
      "outputs" => outputs
    }
    |> put_not_kept(acc)
  end

  defp put_not_kept(checkpoint, %{raw: raw}) when raw == %{}, do: checkpoint

  defp put_not_kept(checkpoint, acc) do
    outputs =
      for {{id, port}, origin} <- acc.raw, reduce: %{} do
        outputs -> Map.update(outputs, id, %{port => origin}, &Map.put(&1, port, origin))
      end

    Map.put(checkpoint, "notKept", %{
      "outputs" => outputs,
      "answer" => acc.raw[:answer],
      "trigger" => acc.trigger
    })
  end

  # The values the run does not keep and still has, for its parked process.
  defp held(acc) do
    for {key, _} <- acc.raw,
        not MapSet.member?(acc.lost, key),
        into: %{},
        do: {key, value(acc, key)}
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
    :exit, reason ->
      # A cancel that stopped the node's git ends the run here, not as a failed node.
      HalC2.Git.exit_if_stopped()
      {:error, "The node stopped: #{inspect(reason, limit: 5)}"}

    :throw, value ->
      {:error, "The node threw #{inspect(value, limit: 5)}."}
  end

  # The node's outputs the run does not keep, for its entry on the receipt.
  defp put_not_kept(fields, _spec, raw) when raw == %{}, do: fields

  defp put_not_kept(fields, spec, raw),
    do:
      Map.put(fields, "notKept", for(%{"id" => p} <- spec["outputs"], is_map_key(raw, p), do: p))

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
          case decided(flow_id, fun.(run)) do
            ^run -> {[], run}
            next -> {[{"flowRun", run_id, Patch.diff(run, next)}], next}
          end
      end
    end)
  end

  # `run` without the text of its proposals that no longer wait, in a flow that does not
  # keep its trigger's values: it shows them only for a person to decide on.
  defp decided(flow_id, %{"nodes" => nodes} = run) do
    shown =
      for {id, %{"proposal" => _, "status" => status}} <- nodes, status != "waiting", do: id

    if shown == [] or Flows.keeps_trigger_values?(Flows.get(flow_id)),
      do: run,
      else: %{run | "nodes" => Enum.reduce(shown, nodes, &drop_proposal/2)}
  end

  defp drop_proposal(id, nodes), do: Map.update!(nodes, id, &Map.delete(&1, "proposal"))

  # --- ends from outside the run -------------------------------------------------------

  @doc "Ends a run that was cancelled: what was going is cancelled, what had not started skipped."
  def cancel(flow_id, run_id) do
    run = update(flow_id, run_id, &stopped(&1, "cancelled", "cancelled", nil))
    State.drop_checkpoint(flow_id, run_id)
    run
  end

  @doc "Ends a run whose task stopped before it ended it."
  def crashed(flow_id, run_id, reason) do
    message = "The run stopped: " <> why(reason, Flows.get(flow_id))
    run = update(flow_id, run_id, &stopped(&1, "failed", "failed", message))
    State.drop_checkpoint(flow_id, run_id)
    run
  end

  # A crash's reason can hold the values the run was given (`guarded/3`).
  defp why({:shutdown, {:withheld, what}}, _flow), do: "#{what}. #{@why_hidden}"

  defp why(reason, flow) do
    if is_atom(reason) or Flows.keeps_trigger_values?(flow),
      do: inspect(reason, limit: 5),
      else: @why_hidden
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
