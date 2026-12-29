defmodule HalC2.Flows do
  @moduledoc """
  Flows: graphs of typed nodes the user builds (`packages/contracts/src/flow.ts`).

  The `flows` stream holds one `flow` entity per flow, and `flow:<id>` that flow's
  `flowNode`, `flowEdge`, `flowGrant`, `flowRun` and `flowMeter` entities. Every edit is a
  `HalC2.Streams.transact/3` on the flow's stream, decided against
  `HalC2.Flows.Graph`'s rules, so clients follow flows as they follow Spaces.

  A flow that is on has a `HalC2.Flows.Live` that holds its triggers and runs it one
  run at a time; each run is a `HalC2.Flows.Run`.
  """

  alias HalC2.Flows.{
    Coordinator,
    Graph,
    Grants,
    Live,
    Meter,
    NodeTypes,
    Overrides,
    Run,
    Shipped,
    State
  }

  alias HalC2.Orchestration.Entities
  require Logger

  alias HalC2.{Patch, StreamState, Streams}

  @index "flows"

  def index, do: @index
  def stream_id(id), do: "flow:" <> id

  # --- flows -------------------------------------------------------------------------

  def list, do: StreamState.list(Streams.state(@index), "flow")

  @doc "The flow `id`, or nil."
  def get(id) when is_binary(id), do: Streams.get(@index, "flow", id)
  def get(_id), do: nil

  @doc """
  A new flow turned off. `id` and `at` are for a flow made in another one's place
  (a scheduled task becoming a flow keeps its task's id and creation time).
  """
  def create(name, id \\ nil, at \\ nil) do
    with {:ok, name} <- name(name) do
      at = at || Entities.now()

      flow = %{
        "id" => id || HalC2.Environment.uuid4(),
        "name" => name,
        "enabled" => false,
        "concurrency" => 1,
        "owner" => %{"type" => "user"},
        "held" => nil,
        "triggerError" => nil,
        "createdAt" => at,
        "updatedAt" => at
      }

      Streams.transact(@index, :flow, fn _state ->
        {[{"flow", flow["id"], Patch.diff(nil, flow)}], {:ok, flow}}
      end)
    end
  end

  def rename(id, name) do
    with {:ok, name} <- name(name),
         {:ok, flow} <- update_flow(id, &Map.put(&1, "name", name)) do
      HalC2.ScheduledTasks.refresh_flow(id)
      {:ok, flow}
    end
  end

  @doc """
  Turns a flow on or off. On, its `HalC2.Flows.Live` starts and arms its triggers; off,
  that cancels its run, drops what waited, disarms and stops. A flow whose Live cannot
  start stays on and says why (`triggerError`), and the GitHub poller starts it again
  each round (`HalC2.Flows.GitHubPoll`). One a webhook starts is not turned on where the
  machine's policy turns webhook tasks off.
  """
  def set_enabled(id, enabled) when is_boolean(enabled) do
    with :ok <- allowed(id, enabled),
         {:ok, flow} <- update_flow(id, &switch(&1, enabled)) do
      # The task list hears the switch before arming tells it the next run,
      # so a flow turned on never shows as off with its next run.
      # In the Live either way, so a flow turned off and on at once is left as
      # the last turn set it (`Live.sync/1`).
      if enabled do
        HalC2.ScheduledTasks.refresh_flow(id)

        # Armed, it has no start to complain of; the poller shows what it reads.
        message = with {:error, message} <- Live.sync(id), do: message, else: (_ -> nil)

        case flow["triggerError"] != message && set_trigger_error(id, message, flow["enabledId"]) do
          {:ok, shown} -> {:ok, shown}
          _ -> {:ok, flow}
        end
      else
        Live.sync(id)
        HalC2.ScheduledTasks.refresh_flow(id)
        {:ok, flow}
      end
    end
  end

  def set_enabled(_id, _enabled), do: invalid("enabled is true or false.")

  defp allowed(id, true) do
    with message when is_binary(message) <-
           HalC2.ManagedPolicy.Limits.switched_off("webhookTasks"),
         %{"enabled" => false} <- get(id),
         nodes = graph(Streams.state(stream_id(id))).nodes,
         true <- Enum.any?(nodes, fn {_id, node} -> is_map(node["config"]["webhook"]) end) do
      invalid(message)
    else
      _ -> :ok
    end
  end

  defp allowed(_id, false), do: :ok

  @doc """
  Sets whether the flow `id`'s runs keep the values their triggers passed on, and what
  their nodes built from them, in what they store (`HalC2.Flows.Run`). Absent, as on a flow made before
  the setting, they are kept.
  """
  def set_keep_trigger_values(id, keep) when is_boolean(keep),
    do: update_flow(id, &Map.put(&1, "keepTriggerValues", keep))

  def set_keep_trigger_values(_id, _keep), do: invalid("keepTriggerValues is true or false.")

  @doc "Whether the runs of `flow` keep its triggers' values."
  def keeps_trigger_values?(flow), do: not is_map(flow) or flow["keepTriggerValues"] != false

  @doc """
  What a run of `trigger`, or an error about it, says started it: the trigger's
  `summary`, or its node type's name in a flow that does not keep its triggers' values,
  whose summaries hold some of them (a person's name, a thread's title). `own_summary`
  marks one the MC worded with none.
  """
  def shown_summary(flow_id, trigger) when is_binary(flow_id) do
    node = graph(Streams.state(stream_id(flow_id))).nodes[trigger.node_id]
    shown_summary(get(flow_id), node, trigger)
  end

  @doc "`shown_summary/2` for a flow and its trigger's node as already read."
  def shown_summary(flow, node, trigger) do
    if trigger[:own_summary] || keeps_trigger_values?(flow),
      do: trigger.summary,
      else: (node && NodeTypes.spec(node["type"]))["label"] || "Its trigger"
  end

  # A flow turned off watches nothing, so it has nothing to say about it. One turned
  # on from off is stamped with when, which its GitHub triggers hear from however late
  # its Live arms them, and an id new to this turning on, so two within one second are
  # still two even if its Live never saw it go off (`HalC2.Flows.Live`).
  defp switch(flow, false), do: Map.merge(flow, %{"enabled" => false, "triggerError" => nil})
  defp switch(%{"enabled" => true} = flow, true), do: flow

  defp switch(flow, true) do
    Map.merge(flow, %{
      "enabled" => true,
      "enabledAt" => HalC2.Flows.GitHubPoll.now(),
      "enabledId" => Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    })
  end

  @doc """
  Deletes a flow with its nodes, edges, runs, files and receipts. A plugin's flow goes
  with its plugin; the user turns it off, or duplicates it to have one of their own.
  """
  def delete(id) do
    with {:ok, flow} <- fetch(id),
         :ok <- users(flow),
         do: drop(id)
  end

  @doc """
  Deletes the flow `id` whoever owns it, as `delete/1` does: what goes with a plugin
  that is gone (`HalC2.Flows.Shipped.prune/1`).
  """
  def drop(id) do
    with {:ok, _flow} <- fetch(id) do
      Live.stop(id)

      Streams.transact(stream_id(id), :flow, fn state ->
        changes =
          for kind <- ~w(flowNode flowEdge flowGrant flowRun flowMeter),
              {entity, _} <- StreamState.get(state, kind),
              do: {kind, entity, Patch.delete()}

        {changes, :ok}
      end)

      Streams.transact(@index, :flow, fn _ -> {[{"flow", id, Patch.delete()}], :ok} end)
      State.remove(id)
      HalC2.Plugins.forget_flow(id)

      # Its schedules' timer records go with it (a flow merely off keeps them).
      if Process.whereis(HalC2.ScheduledTasks) do
        for task <- HalC2.ScheduledTasks.flow_tasks(),
            task["flow"]["flowId"] == id,
            do: HalC2.ScheduledTasks.delete(%{"id" => task["id"]})

        HalC2.ScheduledTasks.refresh_flow(id)
      end

      for {key, _} <- HalC2.Store.metas(HalC2.Store.path(), Live.receipt_prefix(id)),
          do: HalC2.Store.delete_meta(key)

      HalC2.Store.delete_meta(Live.armed_key(id))

      {:ok, id}
    end
  end

  defp update_flow(id, fun) do
    Streams.transact(@index, :flow, fn state ->
      case StreamState.get(state, "flow")[id] do
        nil ->
          {[], not_found(id)}

        flow ->
          next = fun.(flow)

          if next == flow,
            do: {[], {:ok, flow}},
            else:
              (
                next = Map.put(next, "updatedAt", Entities.now())
                {[{"flow", id, Patch.diff(flow, next)}], {:ok, next}}
              )
      end
    end)
  end

  defp users(%{"owner" => %{"type" => "plugin", "pluginId" => plugin}}),
    do:
      invalid(
        "The plugin #{plugin} ships this flow, so it goes with the plugin. Turn it off instead."
      )

  defp users(_flow), do: :ok

  defp fetch(id) do
    case get(id) do
      nil -> not_found(id)
      flow -> {:ok, flow}
    end
  end

  defp name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> invalid("A flow needs a name.")
      name -> {:ok, name}
    end
  end

  defp name(_), do: invalid("A flow needs a name.")

  # --- nodes and edges ---------------------------------------------------------------

  @doc """
  The flow's nodes and edges as a `HalC2.Flows.Graph`: what runs and what an edit is
  checked against. A plugin's nodes and edges the user removed stay in the stream
  hidden (`HalC2.Flows.Overrides`), and are not in it.
  """
  def graph(state) do
    shown = fn entities ->
      for {id, e} <- entities, e["hidden"] != true, into: %{}, do: {id, e}
    end

    Graph.new(
      shown.(StreamState.get(state, "flowNode")),
      shown.(StreamState.get(state, "flowEdge"))
    )
  end

  @doc """
  Decides `fun.(state)` in the flow's stream, refusing a flow that does not exist, then
  holds the flow for the grants its nodes now lack (or lets it go once none is) and
  re-arms a flow that is on. A flow held for its plugin has its whole hold worked out
  again, so the edit that settles it lets the flow run (`HalC2.Flows.Shipped.settle/1`).
  """
  def transact(flow_id, fun) when is_binary(flow_id) do
    reply =
      Streams.transact(stream_id(flow_id), :flow, fn state ->
        if get(flow_id), do: Live.bind(state, fun.(state)), else: {[], not_found(flow_id)}
      end)

    with {:ok, _result} <- reply do
      case get(flow_id)["held"] do
        %{"code" => code} when code != "awaitingGrant" -> Shipped.settle(flow_id)
        _ -> settle_grants(flow_id)
      end

      Live.rearm(flow_id)
      # The scheduled tasks settings are a view over flows like this one.
      HalC2.ScheduledTasks.refresh_flow(flow_id)
    end

    reply
  end

  def transact(_flow_id, _fun), do: invalid("flowId is required.")

  @doc """
  Adds a node. A new schedule is held to the minute floor (`schedule_floor/3`)
  unless `floor: false` (a scheduled task's move carries the schedule it was
  saved with), and is never a webhook's unless `webhook: true`
  (`webhook_kind/4`).
  """
  def add_node(input, opts \\ [])

  def add_node(%{"flowId" => flow_id, "type" => type, "position" => position} = input, opts) do
    with :ok <- position(position),
         {:ok, spec} <- node_type(type),
         config =
           defaults(spec)
           |> Map.merge(clean(input["config"]))
           |> edited_schedule(type, clean(input["config"])),
         :ok <- NodeTypes.validate(type, config),
         :ok <- webhook_kind(type, nil, config, opts),
         :ok <-
           if(Keyword.get(opts, :floor, true), do: schedule_floor(type, nil, config), else: :ok) do
      node = %{
        "id" => HalC2.Environment.uuid4(),
        "flowId" => flow_id,
        "type" => type,
        "label" => input["label"],
        "config" => config,
        "position" => Map.take(position, ~w(x y)),
        "collapsed" => false,
        "origin" => "user",
        "overrides" => [],
        "hidden" => false
      }

      transact(flow_id, fn _state ->
        {[{"flowNode", node["id"], Patch.diff(nil, node)}], {:ok, node}}
      end)
    end
  end

  defp defaults(spec),
    do: for(%{"key" => k, "default" => v} <- spec["config"], v != nil, into: %{}, do: {k, v})

  defp clean(%{} = config), do: Map.reject(config, fn {_, v} -> v == nil end)
  defp clean(_), do: %{}

  @doc """
  Edits a node's config, label or collapsed state; a key set to nil is deleted. A
  schedule does not become a webhook's, or stop being one, unless `webhook: true`
  (`webhook_kind/4`).
  """
  def update_node(input, opts \\ [])

  def update_node(%{"flowId" => flow_id, "nodeId" => node_id} = input, opts) do
    transact(flow_id, fn state ->
      case graph(state).nodes[node_id] do
        nil ->
          {[], node_not_found(node_id)}

        node ->
          config =
            Enum.reduce(input["config"] || %{}, node["config"], fn
              {key, nil}, acc -> Map.delete(acc, key)
              {key, value}, acc -> Map.put(acc, key, value)
            end)
            |> edited_schedule(node["type"], input["config"] || %{})

          next =
            node
            |> Map.put("config", config)
            |> then(
              &if(Map.has_key?(input, "label"),
                do: Map.put(&1, "label", input["label"]),
                else: &1
              )
            )
            |> then(
              &if(is_boolean(input["collapsed"]),
                do: Map.put(&1, "collapsed", input["collapsed"]),
                else: &1
              )
            )
            |> then(
              &Overrides.record(
                node,
                &1,
                Enum.map(Map.keys(input["config"] || %{}), fn key -> Overrides.config_key(key) end) ++
                  Enum.filter(["label"], fn key -> Map.has_key?(input, key) end)
              )
            )

          with :ok <- NodeTypes.validate(node["type"], next["config"]),
               :ok <- webhook_kind(node["type"], node["config"], next["config"], opts),
               :ok <- schedule_floor(node["type"], node["config"] || %{}, next["config"]) do
            # An edit that changes nothing writes nothing (`Patch.diff/2` is `:unchanged`).
            if next == node,
              do: {[], {:ok, node}},
              else: {[{"flowNode", node_id, Patch.diff(node, next)}], {:ok, next}}
          else
            {:error, message} -> {[], {:error, message}}
          end
      end
    end)
  end

  def update_node(_input, _opts), do: invalid("flowId and nodeId are required.")

  def move_nodes(%{"flowId" => flow_id, "moves" => moves}) when is_list(moves) do
    if Enum.all?(moves, &(is_binary(&1["nodeId"]) and position(&1["position"]) == :ok)) do
      transact(flow_id, fn state ->
        nodes = graph(state).nodes

        case Enum.find(moves, &(nodes[&1["nodeId"]] == nil)) do
          nil ->
            changes =
              for %{"nodeId" => id, "position" => p} <- moves,
                  node = nodes[id],
                  next = Map.put(node, "position", Map.take(p, ~w(x y))),
                  next =
                    if(next != node, do: Overrides.record(node, next, ["position"]), else: next),
                  next != node,
                  do: {"flowNode", id, Patch.diff(node, next)}

            {changes, {:ok, %{}}}

          missing ->
            {[], node_not_found(missing["nodeId"])}
        end
      end)
    else
      invalid("Each move names a node and a position.")
    end
  end

  def move_nodes(_input), do: invalid("flowId and moves are required.")

  def remove_nodes(%{"flowId" => flow_id, "nodeIds" => ids}) when is_list(ids) do
    transact(flow_id, fn state ->
      graph = Shipped.full_graph(state)
      shown = graph(state).nodes
      ids = Enum.filter(ids, &Map.has_key?(shown, &1))
      gone = MapSet.new(ids)

      # A removed node's grants and meter go with it; a plugin's node shown again asks
      # anew and starts a fresh budget.
      grants =
        for {key, %{"nodeId" => node_id}} <- StreamState.get(state, "flowGrant"),
            MapSet.member?(gone, node_id),
            do: {"flowGrant", key, Patch.delete()}

      meters =
        for {node_id, _} <- StreamState.get(state, "flowMeter"),
            MapSet.member?(gone, node_id),
            do: {"flowMeter", node_id, Patch.delete()}

      {Shipped.changes(graph, Overrides.remove_nodes(graph, ids), flow_id) ++ grants ++ meters,
       {:ok, %{}}}
    end)
  end

  def remove_nodes(_input), do: invalid("flowId and nodeIds are required.")

  def connect(%{"flowId" => flow_id, "from" => from, "to" => to}) do
    edge = %{
      "id" => HalC2.Environment.uuid4(),
      "flowId" => flow_id,
      "from" => Map.take(from || %{}, ~w(nodeId port)),
      "to" => Map.take(to || %{}, ~w(nodeId port)),
      "origin" => "user",
      "hidden" => false
    }

    transact(flow_id, fn state ->
      case Graph.connect(graph(state), edge, &NodeTypes.spec/1) do
        {:ok, _graph, ^edge} ->
          {[{"flowEdge", edge["id"], Patch.diff(nil, edge)}], {:ok, edge}}

        {:ok, _graph, kept} ->
          {[], {:ok, kept}}

        {:error, reason} ->
          {[], refused(reason)}
      end
    end)
  end

  def connect(_input), do: invalid("flowId, from and to are required.")

  def disconnect(%{"flowId" => flow_id, "edgeIds" => ids}) when is_list(ids) do
    transact(flow_id, fn state ->
      graph = Shipped.full_graph(state)
      {Shipped.changes(graph, Overrides.disconnect(graph, ids), flow_id), {:ok, %{}}}
    end)
  end

  def disconnect(_input), do: invalid("flowId and edgeIds are required.")

  defp position(%{"x" => x, "y" => y}) when is_number(x) and is_number(y), do: :ok
  defp position(_), do: invalid("A position has a number x and y.")

  defp node_type(type) do
    case NodeTypes.spec(type) do
      nil ->
        {:error,
         %{
           "_tag" => "FlowNodeTypeUnknown",
           "message" => "There is no node type #{inspect(type)} on this MC.",
           "type" => to_string(type)
         }}

      spec ->
        {:ok, spec}
    end
  end

  @refusals %{
    cycle: "That edge would make a loop.",
    type: "Those ports carry different types.",
    port: "That port is not on the node, or is not on that side of it.",
    node: "That node is not in the flow."
  }

  defp refused(reason),
    do:
      {:error,
       %{
         "_tag" => "FlowEdgeRefused",
         "message" => @refusals[reason],
         "reason" => to_string(reason)
       }}

  # --- grants ------------------------------------------------------------------------

  @doc """
  Grants node `nodeId` `permission` with `scope` (`FlowGrantInput`), replacing what it
  had; a flow held only for that lets go. Only a permission the node's type asks for
  can be granted.
  """
  def grant(%{
        "flowId" => flow_id,
        "nodeId" => node_id,
        "permission" => permission,
        "scope" => scope
      })
      when is_binary(node_id) and is_binary(permission) and is_map(scope) do
    transact(flow_id, fn state ->
      with {:ok, node} <- grantable(state, node_id, permission) do
        key = grant_id(node_id, permission)
        previous = StreamState.get(state, "flowGrant")[key]

        grant = %{
          "id" => key,
          "flowId" => flow_id,
          "nodeId" => node["id"],
          "permission" => permission,
          "scope" => Grants.scope(scope),
          "grantedAt" => Entities.now()
        }

        if previous && previous["scope"] == grant["scope"],
          do: {[], {:ok, previous}},
          else: {[{"flowGrant", key, Patch.diff(previous, grant)}], {:ok, grant}}
      else
        error -> {[], error}
      end
    end)
  end

  def grant(_input), do: invalid("flowId, nodeId, permission and scope are required.")

  @doc "Takes back node `nodeId`'s `permission` (`FlowRevokeInput`); the flow is held again."
  def revoke(%{"flowId" => flow_id, "nodeId" => node_id, "permission" => permission})
      when is_binary(node_id) and is_binary(permission) do
    transact(flow_id, fn state ->
      key = grant_id(node_id, permission)

      if Map.has_key?(StreamState.get(state, "flowGrant"), key),
        do: {[{"flowGrant", key, Patch.delete()}], {:ok, %{}}},
        else: {[], {:ok, %{}}}
    end)
  end

  def revoke(_input), do: invalid("flowId, nodeId and permission are required.")

  @doc """
  Whether node `node_id` of the flow may use `value` of `name` under `permission` now,
  as its run asks before each thing it does (`HalC2.Flows.Grants.allowed?/5`).
  """
  def allowed?(flow_id, node_id, permission, name, value) do
    case Streams.get(stream_id(flow_id), "flowGrant", grant_id(node_id, permission)) do
      %{"scope" => scope} ->
        Grants.allowed?(%{{node_id, permission} => scope}, node_id, permission, name, value)

      _ ->
        false
    end
  end

  defp grant_id(node_id, permission), do: node_id <> ":" <> permission

  @doc """
  Takes one billed request for node `node_id` of the flow, in run `run_id`, from the
  node's meter under its type's `limits` (`HalC2.Flows.Meter.take/5`): `:ok`, or
  `{:error, why}` past the floor. Decided in the flow's stream, so it holds across the
  requests of a batch, the flow's runs and a restart.
  """
  def bill(flow_id, node_id, run_id, limits, asked?) do
    Streams.transact(stream_id(flow_id), :flow, fn state ->
      meter = StreamState.get(state, "flowMeter")[node_id]
      kept = meter && Map.delete(meter, "nodeId")

      case Meter.take(kept, limits, run_id, Meter.now(), asked?) do
        {:ok, next} ->
          next = Map.put(next, "nodeId", node_id)
          {[{"flowMeter", node_id, Patch.diff(meter, next)}], :ok}

        {:error, _} = refused ->
          {[], refused}
      end
    end)
  end

  defp grantable(state, node_id, permission) do
    with %{} = node <- graph(state).nodes[node_id] || node_not_found(node_id) do
      if permission in ((NodeTypes.spec(node["type"]) || %{})["permissions"] || []),
        do: {:ok, node},
        else: invalid("That node does not ask for #{permission}.")
    end
  end

  # Holds the flow `awaitingGrant` while a node needs what no grant covers, and lets go
  # of that hold once nothing is missing; another hold stays. Decided in the flow's
  # stream, so holds follow its edits in order.
  defp settle_grants(flow_id) do
    Streams.transact(stream_id(flow_id), :flow, fn state ->
      hold = grant_hold(state)

      update_flow(flow_id, fn
        %{"held" => %{"code" => code}} = flow when code != "awaitingGrant" -> flow
        flow -> Map.put(flow, "held", hold)
      end)

      {[], :ok}
    end)
  end

  @doc """
  The hold a flow with `state` waits on for its grants (`FlowHold` with `missing`), or
  nil when its nodes have every grant they need.
  """
  def grant_hold(state) do
    nodes = graph(state).nodes

    needs =
      for {node_id, node} <- nodes,
          module = NodeTypes.module(node["type"]),
          module && function_exported?(module, :needs, 1),
          {permission, scope} <- module.needs(node["config"] || %{}),
          scope = Grants.scope(scope),
          scope != %{},
          into: %{},
          do: {{node_id, permission}, scope}

    grants =
      for {_, %{"nodeId" => node_id, "permission" => permission, "scope" => scope}} <-
            StreamState.get(state, "flowGrant"),
          into: %{},
          do: {{node_id, permission}, scope}

    consent = fn node_id, permission, scope ->
      node = nodes[node_id]
      NodeTypes.module(node["type"]).consent(node["label"], permission, scope)
    end

    missing = Grants.missing(needs, grants)

    with %{} = hold <- Grants.hold(missing, consent) do
      Map.put(
        hold,
        "missing",
        for {node_id, permission, scope} <- missing do
          %{
            "nodeId" => node_id,
            "permission" => permission,
            "scope" => scope,
            "consent" => consent.(node_id, permission, scope)
          }
          |> put_limit(NodeTypes.spec(nodes[node_id]["type"]))
        end
      )
    end
  end

  # The floor of a node that bills by the request, beside the consent it is granted with.
  defp put_limit(need, spec) do
    case Meter.sentence((spec || %{})["limits"]) do
      nil -> need
      sentence -> Map.put(need, "limit", sentence)
    end
  end

  # --- runs --------------------------------------------------------------------------

  @doc """
  Runs the flow now: the trigger `nodeId` names, or else its manual triggers, or else
  each of its triggers, given `inputs` as its event. Answers the run's id (the last
  one's when several triggers fire).
  """
  def run_now(%{"flowId" => flow_id} = input) do
    with {:ok, flow} <- fetch(flow_id),
         :ok <- not_held(flow) do
      graph = graph(Streams.state(stream_id(flow_id)))
      sources = sources(graph)

      fired =
        cond do
          id = input["nodeId"] -> Enum.filter(sources, &(&1["id"] == id))
          manual = Enum.filter(sources, &(&1["type"] == "trigger.manual")) |> nonempty() -> manual
          true -> sources
        end

      case fired do
        [] ->
          {:error,
           %{"_tag" => "FlowNotFound", "message" => "The flow has no trigger to run it by."}}

        nodes ->
          inputs = if is_map(input["inputs"]), do: input["inputs"], else: %{}

          nodes
          |> Enum.map(fn node ->
            Live.fire(flow_id, %{
              node_id: node["id"],
              payload: inputs,
              key: "manual:" <> HalC2.Environment.uuid4(),
              summary: "Run by hand",
              own_summary: true,
              coalesce: true,
              by_hand: true
            })
          end)
          |> List.last()
          |> case do
            {:ok, run_id} -> {:ok, %{"runId" => run_id}}
            other -> other
          end
      end
    end
  end

  def run_now(_input), do: invalid("flowId is required.")

  defp nonempty([]), do: nil
  defp nonempty(list), do: list

  defp sources(graph) do
    graph.nodes
    |> Map.values()
    |> Enum.filter(&(NodeTypes.spec(&1["type"])["role"] == "source"))
    |> Enum.sort_by(&{&1["position"]["y"], &1["position"]["x"], &1["id"]})
  end

  defp not_held(%{"held" => nil}), do: :ok

  defp not_held(%{"held" => hold}),
    do: {:error, %{"_tag" => "FlowHeld", "message" => hold["reason"], "hold" => hold}}

  def cancel_run(%{"flowId" => flow_id, "runId" => run_id}) do
    with {:ok, _} <- fetch(flow_id),
         %{} <- Streams.get(stream_id(flow_id), "flowRun", run_id) || run_not_found(run_id),
         do: Live.cancel(flow_id, run_id)
  end

  def cancel_run(_input), do: invalid("flowId and runId are required.")

  @doc """
  Decides the proposal the run's node waits on (`Run.decide/4`), and makes sure the
  flow has a `Live` to take the run on, as one that was off when the MC started may not.
  A Live that cannot start leaves the decision kept: the next boot takes the run up.
  """
  def decide_run(%{
        "flowId" => flow_id,
        "runId" => run_id,
        "nodeId" => node_id,
        "decision" => decision
      })
      when decision in ~w(approved rejected) do
    with {:ok, _} <- fetch(flow_id),
         %{} <- Streams.get(stream_id(flow_id), "flowRun", run_id) || run_not_found(run_id) do
      case Run.decide(flow_id, run_id, node_id, decision) do
        {:ok, _} ->
          # A run parked on the proposal wakes to read it; one with no process waits
          # for the flow's Live to take it up again.
          Run.nudge(flow_id, run_id)
          require Logger

          try do
            Live.ensure(flow_id)
          catch
            :exit, {:not_started, message} -> Logger.warning("#{flow_id}: #{message}")
            :exit, reason -> Logger.warning("#{flow_id}: #{inspect(reason, limit: 5)}")
          end

          {:ok, %{}}

        {:error, message} ->
          invalid(message)
      end
    end
  end

  def decide_run(_input),
    do: invalid("flowId, runId, nodeId and a decision, approved or rejected, are required.")

  def run_value(%{"flowId" => flow_id, "runId" => run_id, "nodeId" => node_id, "port" => port}) do
    with {:ok, _} <- fetch(flow_id),
         %{} <- Streams.get(stream_id(flow_id), "flowRun", run_id) || run_not_found(run_id) do
      case State.output(flow_id, run_id, node_id, port) do
        %{"type" => _, "value" => _} = value ->
          {:ok, value}

        %{"kept" => false} ->
          {:error,
           %{
             "_tag" => "FlowNotFound",
             "message" =>
               "This flow does not keep its trigger's values, so the run kept none here."
           }}

        _ ->
          {:error,
           %{"_tag" => "FlowNotFound", "message" => "That run kept no value for that port."}}
      end
    end
  end

  def run_value(_input), do: invalid("flowId, runId, nodeId and port are required.")

  @doc "The flow as a Mermaid flowchart."
  def mermaid(flow_id) do
    with {:ok, _} <- fetch(flow_id) do
      graph = graph(Streams.state(stream_id(flow_id)))

      ids =
        graph |> Graph.order() |> Enum.with_index(1) |> Map.new(fn {id, i} -> {id, "n#{i}"} end)

      nodes =
        for id <- Graph.order(graph) do
          node = graph.nodes[id]
          label = node["label"] || (NodeTypes.spec(node["type"]) || %{})["label"] || node["type"]
          ~s(  #{ids[id]}["#{escape(label)}"])
        end

      edges =
        graph.edges
        |> Map.values()
        |> Enum.filter(&(ids[&1["from"]["nodeId"]] && ids[&1["to"]["nodeId"]]))
        |> Enum.sort_by(&{ids[&1["from"]["nodeId"]], ids[&1["to"]["nodeId"]], &1["to"]["port"]})
        |> Enum.map(fn e ->
          label = escape("#{e["from"]["port"]} → #{e["to"]["port"]}")
          ~s(  #{ids[e["from"]["nodeId"]]} -->|"#{label}"| #{ids[e["to"]["nodeId"]]})
        end)

      {:ok, %{"text" => Enum.join(["flowchart LR" | nodes ++ edges], "\n")}}
    end
  end

  defp escape(text), do: text |> String.replace("\"", "#quot;") |> String.replace("\n", " ")

  @doc """
  Says why a flow's trigger cannot be watched just now (GitHub unreachable,
  its plugin off), or clears that with nil (`HalC2.Flows.GitHubPoll`). It
  rides the `flow` entity beside `held`, so every client following the flow
  sees it; unlike a hold the flow stays armed, ready for the poll that
  clears it. A flow that is gone is left alone, and one turned off (which
  cleared it) is not given one by a poll that read it as it went off; given
  the `enabledId` of the turning on it is about, one turned on again since is
  neither given one nor cleared.
  """
  def set_trigger_error(id, message, enabled_id \\ nil) do
    put = fn flow ->
      if (enabled_id != nil and flow["enabledId"] != enabled_id) or
           (message != nil and flow["enabled"] != true),
         do: flow,
         else: Map.put(flow, "triggerError", message)
    end

    case update_flow(id, put) do
      {:ok, flow} ->
        HalC2.ScheduledTasks.refresh_flow(id)
        {:ok, flow}

      _ ->
        :ok
    end
  end

  # --- triggers ----------------------------------------------------------------------

  @doc "Starts the flows whose Slack triggers hear `event` (`HalC2.Slack.Bot`)."
  def slack_event(event) do
    for {flow_id, node_id, config} <- Live.armed(:slack),
        HalC2.Flows.Nodes.Slack.hears?(config, event) do
      fire_claimed(
        flow_id,
        %{
          node_id: node_id,
          payload: event,
          key: "slack:#{event["channel"]}:#{event["ts"]}",
          summary: "#{event["userName"] || event["user"] || "Someone"} in #{event["channel"]}",
          coalesce: false
        },
        :slack
      )
    end

    :ok
  end

  @doc """
  Starts the flows whose alert triggers are on with the alert `HalC2.Push` decided
  (`%{"type" => "alert", "due", "activity", "sentAt"}`). Each run's receipt is keyed
  by the alerts it carries, so an evaluation the MC hands over twice starts one run.
  An alert with nothing due (an activity card on its own) starts no flow.
  """
  def alert_event(%{"due" => [_ | _] = due} = event) do
    key = "alert:" <> Enum.map_join(due, ",", & &1["id"])
    first = hd(due)

    for {flow_id, node_id, _config} <- Live.armed(:alert) do
      fire_claimed(
        flow_id,
        %{
          node_id: node_id,
          payload: event,
          key: key,
          summary: "#{first["title"] || "An agent"} (#{first["kind"]})",
          coalesce: false
        },
        :alert
      )
    end

    :ok
  end

  def alert_event(_event), do: :ok

  @doc false
  def fire_claimed(flow_id, trigger, source, opts \\ []) do
    peers = Keyword.get_lazy(opts, :peers, &Node.list/0)
    fire_fn = Keyword.get(opts, :fire, &Live.fire/2)
    claim_fn = Keyword.get(opts, :claim, &Coordinator.claim/2)
    release_fn = Keyword.get(opts, :release, &Coordinator.release/1)

    if peers == [] do
      fire_fn.(flow_id, trigger)
    else
      claim_key = "flow:#{flow_id}:#{trigger.key}"

      case claim_fn.(claim_key, %{
             source: source,
             flow_id: flow_id,
             node_id: trigger.node_id
           }) do
        :ok ->
          fire_claimed_live(flow_id, trigger, claim_key, fire_fn, release_fn)

        {:error, {:already_claimed, _}} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "Could not coordinate #{source} trigger for flow #{flow_id} (#{trigger.key}): #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp fire_claimed_live(flow_id, trigger, claim_key, fire_fn, release_fn) do
    case fire_fn.(flow_id, trigger) do
      {:ok, _} = ok ->
        ok

      other ->
        release_fn.(claim_key)
        other
    end
  catch
    :exit, reason ->
      release_fn.(claim_key)

      Logger.warning(
        "Flow #{flow_id} exited before taking trigger #{trigger.key}: #{Live.exit_text(reason)}"
      )

      {:error, {:exit, reason}}
  end

  @doc """
  Starts the flows whose turn triggers hear `run_id` of `thread_id` end with `status`
  (`HalC2.Orchestration.TurnWriter`). Does nothing when no `trigger.turn` node is armed.

  Options: `:armed`, the `Live.activations(:turn)` read just after the end committed
  (read now when absent), the only activations the end may start; `:answer`, the
  turn's answer when its caller knows it (a run that never started has none), read
  from the thread otherwise; `:finished_at`.
  """
  def turn_finished(thread_id, run_id, status, opts \\ [])

  def turn_finished(thread_id, run_id, status, opts)
      when is_binary(thread_id) and is_binary(run_id) and is_binary(status) and is_list(opts) do
    case Keyword.get_lazy(opts, :armed, fn -> Live.activations(:turn) end) do
      [] ->
        :ok

      armed ->
        event = turn_event(Streams.state(thread_id), thread_id, run_id, status, opts)
        dispatch_turn_event(armed, event, thread_id, run_id)
    end
  end

  def turn_finished(_thread_id, _run_id, _status, _opts), do: :ok

  @doc """
  The event a turn trigger hears as run `run_id` of `thread_id` ends with `status`, read
  from the thread's `stream` (`turn_finished/4`, and `HalC2.Flows.Nodes.Turn.reread/2`
  again later). `opts` as `turn_finished/4` takes them.
  """
  def turn_event(stream, thread_id, run_id, status, opts \\ []) do
    thread = StreamState.get(stream, "thread")[thread_id] || %{}
    run = StreamState.get(stream, "run")[run_id] || %{}
    {origin_flow_ids, from_flow?} = run_flow_origin(stream, run, thread_id, :infinity)

    %{
      "type" => "turn.finished",
      "threadId" => thread_id,
      "runId" => run_id,
      "projectId" => thread["projectId"],
      "threadTitle" => thread["title"],
      "status" => status,
      "text" => Keyword.get_lazy(opts, :answer, fn -> turn_answer(stream, run_id) end),
      "finishedAt" => opts[:finished_at] || run["completedAt"] || Entities.now()
    }
    |> put_flow_origin(origin_flow_ids, from_flow?)
  end

  @doc """
  Starts the flows whose turn triggers hear `event` (`HalC2.Flows.Nodes.Turn`), of
  the activations in `:armed` (`turn_finished/4`).
  """
  def turn_event(event, opts \\ [])

  def turn_event(%{"runId" => run_id, "threadId" => thread_id} = event, opts)
      when is_binary(run_id) and is_binary(thread_id) and is_list(opts) do
    opts
    |> Keyword.get_lazy(:armed, fn -> Live.activations(:turn) end)
    |> dispatch_turn_event(event, thread_id, run_id)
  end

  def turn_event(_event, _opts), do: :ok

  defp dispatch_turn_event(armed, event, thread_id, run_id) do
    status = event["status"] || "ended"
    where = event["threadTitle"] || thread_id

    for {flow_id, node_id, config, _id} = activation <- armed,
        HalC2.Flows.Nodes.Turn.hears?(config, event, flow_id) do
      fire_trigger(flow_id, %{
        node_id: node_id,
        activation: {{:activation, :turn}, activation},
        payload: event,
        key: "turn:#{node_id}:#{run_id}",
        summary: "Turn #{status} in #{where}",
        coalesce: false
      })
    end

    :telemetry.execute([:hal_c2, :flows, :trigger_dispatched], %{}, %{
      kind: :turn,
      thread_id: thread_id,
      run_id: run_id,
      event: event
    })

    :ok
  end

  @doc """
  Starts the flows whose page triggers hear `event` (`HalC2.Flows.Nodes.Page`), of
  the activations in `:armed`: the `Live.activations(:page)` read just after the
  change committed (`HalC2.Space`), read now when absent.
  """
  def page_event(event, opts \\ [])

  def page_event(%{"pageId" => page_id, "spaceId" => space_id, "kind" => kind} = event, opts)
      when is_binary(page_id) and is_binary(space_id) and is_binary(kind) and is_list(opts) do
    case Keyword.get_lazy(opts, :armed, fn -> Live.activations(:page) end) do
      [] -> :ok
      armed -> dispatch_page_event(armed, with_page_flow_origin(event), page_id, kind)
    end
  end

  def page_event(_event, _opts), do: :ok

  defp dispatch_page_event(armed, event, page_id, kind) do
    revision = event["revision"] || event["changedAt"] || ""
    title = event["title"] || page_id

    for {flow_id, node_id, config, _id} = activation <- armed,
        HalC2.Flows.Nodes.Page.hears?(config, event, flow_id) do
      fire_trigger(flow_id, %{
        node_id: node_id,
        activation: {{:activation, :page}, activation},
        payload: event,
        key: "page:#{node_id}:#{page_id}:#{revision}",
        summary: "Page #{kind}: #{title}",
        coalesce: false
      })
    end

    :telemetry.execute([:hal_c2, :flows, :trigger_dispatched], %{}, %{
      kind: :page,
      space_id: event["spaceId"],
      page_id: page_id,
      event_kind: kind,
      event: event
    })

    :ok
  end

  defp fire_trigger(flow_id, trigger) do
    Live.fire(flow_id, trigger)
  catch
    :exit, _ -> :ok
  end

  @doc false
  # The answer run `run_id` ended with in a thread's `stream` (`Plugins.Host.turn_answer/3`).
  def turn_answer(stream, run_id) do
    stream
    |> StreamState.run_rows([run_id])
    |> Enum.reduce(nil, fn
      {"message", _id, %{"role" => "assistant"} = message}, _acc -> message
      _, acc -> acc
    end)
    |> case do
      nil -> ""
      message -> message["text"] || ""
    end
  end

  @max_origin_depth 16
  @active_run_statuses ~w(preparing starting running waiting)

  @doc """
  Where `run` of `thread_id` came from: `{flow_ids, from_flow?}`, the flows (or
  scheduled tasks) it carries on the work of, oldest first, and whether a flow started
  it at all (a flow's turn whose flow is unknown has no ids). A wake answering several
  flows' notices carries on each of them (`HalC2.Orchestration.Wake`).

  It is read from `run`'s thread first, then up its thread's ancestors, each another
  stream's read. With `timeout:` that walk up has that long (ms) to answer, and past
  it, or failing, the run is taken as nobody's flow's, `{[], false}`: a stream deciding
  a command passes it, so a stalled ancestor cannot hold the stream.
  """
  def run_origin(stream, run, thread_id \\ nil, opts \\ []),
    do: run_flow_origin(stream, run, thread_id, Keyword.get(opts, :timeout, :infinity))

  @doc """
  The provenance a message continuing work of `origin` (`run_origin/3`) carries:
  `flowId` names the first flow, `flowIds` every one when there are several, and
  `fromFlow` says a flow started it. Flows read it back from the message
  (`run_origin/3`) rather than walking back through the runs it continues.
  """
  def origin_fields({[first | rest] = flow_ids, true}) do
    fields = %{"flowId" => first, "fromFlow" => true}
    if rest == [], do: fields, else: Map.put(fields, "flowIds", flow_ids)
  end

  def origin_fields({[], true}), do: %{"fromFlow" => true}
  def origin_fields(_origin), do: %{}

  defp run_flow_origin(stream, %{} = run, thread_id, timeout) do
    tid = thread_id || run["threadId"]

    case within_thread_run_origin(stream, run, MapSet.new(), @max_origin_depth) do
      {_origin, true} = found ->
        found

      {[], false} ->
        # Only the lineage goes to the walk, not the stream it is read from.
        with true <- is_binary(tid),
             %{} = lineage <- followed_lineage(stream, tid) do
          within_time(
            fn -> follow_lineage(lineage, tid, MapSet.new([tid]), @max_origin_depth) end,
            timeout
          )
        else
          _ -> {[], false}
        end
    end
  end

  defp run_flow_origin(_stream, _run, _thread_id, _timeout), do: {[], false}

  # `walk`'s origin, given `timeout` to answer; nobody's flow's past it or failing,
  # even when its answer lands as it is shut down. `stop` shuts the walk's task down
  # (tests hold it there).
  @doc false
  def within_time(walk, timeout, stop \\ &Task.shutdown(&1, :brutal_kill))

  def within_time(walk, :infinity, _stop), do: walk.()

  def within_time(walk, timeout, stop) do
    task =
      Task.async(fn ->
        try do
          walk.()
        catch
          _kind, _reason -> {[], false}
        end
      end)

    case Task.yield(task, timeout) do
      {:ok, found} ->
        found

      nil ->
        stop.(task)
        {[], false}

      {:exit, _reason} ->
        {[], false}
    end
  end

  defp resolve_run_origin(_stream, _run, _thread_id, _visited, depth) when depth <= 0,
    do: {[], false}

  defp resolve_run_origin(stream, %{} = run, thread_id, visited, depth) do
    case within_thread_run_origin(stream, run, MapSet.new(), @max_origin_depth) do
      {_origin, true} = found -> found
      {[], false} -> ancestor_flow_origin(stream, thread_id, visited, depth)
    end
  end

  defp within_thread_run_origin(_stream, _run, _seen, depth) when depth <= 0, do: {[], false}

  defp within_thread_run_origin(stream, %{} = run, seen, depth) do
    run_id = run["id"]

    if is_binary(run_id) and MapSet.member?(seen, run_id) do
      {[], false}
    else
      seen = if is_binary(run_id), do: MapSet.put(seen, run_id), else: seen
      message = run_user_message(stream, run)

      case direct_run_origin(run, message) do
        {_origin, true} = found -> found
        {[], false} -> follow_continued_run(stream, run, message, seen, depth)
      end
    end
  end

  defp within_thread_run_origin(_stream, _run, _seen, _depth), do: {[], false}

  defp run_user_message(stream, %{"userMessageId" => id}) when is_binary(id),
    do: StreamState.fetch(stream, "message", id)

  defp run_user_message(_stream, _run), do: nil

  defp direct_run_origin(%{"userMessageId" => id}, message) when is_binary(id),
    do: message_flow_origin(message, id)

  defp direct_run_origin(_run, _message), do: {[], false}

  # The runs a continuation turn continues. A delegated completion may deliver the
  # results of tasks that different runs started, and a wake may answer notices of
  # work different runs started, so it continues each of them: it carries on every
  # flow any of them came from, and is a flow's if any of them is (the same tie-break
  # as `HalC2.Mcp.Tools.Pages`): a flow never hears its own results as an ordinary turn.
  defp follow_continued_run(stream, run, message, seen, depth) do
    runs = StreamState.get(stream, "run")

    stream
    |> continued_run_ids(run, message)
    |> Enum.uniq()
    |> Enum.reduce({[], false}, fn parent_run_id, {flow_ids, from_flow?} ->
      case runs[parent_run_id] do
        %{} = parent_run ->
          {more, more_from_flow?} = within_thread_run_origin(stream, parent_run, seen, depth - 1)
          {Enum.uniq(flow_ids ++ more), from_flow? or more_from_flow?}

        _ ->
          {flow_ids, from_flow?}
      end
    end)
  end

  defp continued_run_ids(stream, run, message) do
    message_map = if is_map(message), do: message, else: %{}
    completion = message_map["delegatedCompletion"]

    continued =
      case completion do
        %{"parentRunId" => parent_run_id} ->
          [parent_run_id | task_run_ids(stream, completion["taskIds"])]

        _ ->
          case run["usageLimitContinuationOfRunId"] ||
                 message_map["usageLimitContinuationOfRunId"] ||
                 message_map["resumedRunId"] do
            continued when is_binary(continued) ->
              [continued]

            _ ->
              case wake_origin_run_ids(message_map) do
                [] -> [restart_continuation_run_id(run)]
                ids -> ids
              end
          end
      end

    case Enum.filter(continued, &is_binary/1) do
      [] -> delegated_notification_run_ids(stream, message_map)
      ids -> ids
    end
  end

  # The runs a wake's message answers (`HalC2.Orchestration.Wake`): `originRunIds` when
  # it answers several, else its one `originRunId`.
  defp wake_origin_run_ids(%{"originRunIds" => [_ | _] = ids}), do: Enum.filter(ids, &is_binary/1)
  defp wake_origin_run_ids(%{"originRunId" => id}) when is_binary(id), do: [id]
  defp wake_origin_run_ids(_message), do: []

  defp restart_continuation_run_id(%{"userMessageId" => "message:restart-continuation:" <> id})
       when id != "",
       do: id

  defp restart_continuation_run_id(_run), do: nil

  defp delegated_notification_run_ids(stream, %{
         "notification" => %{"source" => %{"kind" => "delegated_task", "taskIds" => task_ids}}
       }),
       do: task_run_ids(stream, task_ids)

  defp delegated_notification_run_ids(_stream, _message), do: []

  defp task_run_ids(stream, task_ids) when is_list(task_ids) do
    subagents = StreamState.get(stream, "subagent")
    runs = StreamState.get(stream, "run")

    task_ids
    |> Enum.map(&subagent_run_id(subagents, runs, &1))
    |> Enum.filter(&is_binary/1)
  end

  defp task_run_ids(_stream, _task_ids), do: []

  defp subagent_run_id(subagents, runs, task_id) when is_binary(task_id) do
    with %{} = sub <- subagents[task_id],
         run_id when is_binary(run_id) <- sub["resumedRunId"] || sub["runId"],
         %{} <- runs[run_id] do
      run_id
    else
      _ -> nil
    end
  end

  defp subagent_run_id(_subagents, _runs, _task_id), do: nil

  defp ancestor_flow_origin(_stream, _thread_id, _visited, depth) when depth <= 1,
    do: {[], false}

  defp ancestor_flow_origin(stream, thread_id, visited, depth) when is_binary(thread_id) do
    case followed_lineage(stream, thread_id) do
      %{} = lineage -> follow_lineage(lineage, thread_id, visited, depth)
      nil -> {[], false}
    end
  end

  defp ancestor_flow_origin(_stream, _thread_id, _visited, _depth), do: {[], false}

  # The lineage a thread's origin is followed up: a subagent's, or one that names none.
  defp followed_lineage(stream, thread_id) do
    case StreamState.get(stream, "thread")[thread_id] do
      %{"lineage" => %{} = lineage} ->
        if lineage["relationshipToParent"] in ["subagent", nil], do: lineage

      _ ->
        nil
    end
  end

  defp follow_lineage(lineage, child_id, visited, depth) do
    parent_id = lineage["parentThreadId"]
    root_id = lineage["rootThreadId"]

    cond do
      is_binary(parent_id) and not MapSet.member?(visited, parent_id) ->
        parent_origin(parent_id, root_id, child_id, visited, depth)

      is_binary(root_id) and not MapSet.member?(visited, root_id) ->
        thread_flow_origin(root_id, visited, depth - 1)

      true ->
        {[], false}
    end
  end

  defp parent_origin(parent_id, root_id, child_id, visited, depth) do
    parent_stream = safe_stream_state(parent_id)
    visited = MapSet.put(visited, parent_id)

    case spawning_subagent_run(parent_stream, child_id) do
      {:ok, %{} = parent_run} ->
        resolve_run_origin(parent_stream, parent_run, parent_id, visited, depth - 1)

      :none ->
        fallback_parent_origin(parent_stream, parent_id, root_id, visited, depth)
    end
  end

  defp fallback_parent_origin(parent_stream, parent_id, root_id, visited, depth) do
    case latest_run(parent_stream) do
      %{} = parent_run ->
        resolve_run_origin(parent_stream, parent_run, parent_id, visited, depth - 1)

      _ ->
        cond do
          is_map(StreamState.get(parent_stream, "thread")[parent_id]) ->
            ancestor_flow_origin(parent_stream, parent_id, visited, depth - 1)

          is_binary(root_id) and not MapSet.member?(visited, root_id) ->
            thread_flow_origin(root_id, visited, depth - 1)

          true ->
            {[], false}
        end
    end
  end

  defp spawning_subagent_run(parent_stream, child_id) do
    parent_stream
    |> StreamState.list("subagent")
    |> Enum.find(&(&1["childThreadId"] == child_id))
    |> case do
      %{} = sub ->
        runs = StreamState.get(parent_stream, "run")
        run_id = sub["resumedRunId"] || sub["runId"]

        case is_binary(run_id) && runs[run_id] do
          %{} = run -> {:ok, run}
          _ -> :none
        end

      _ ->
        :none
    end
  end

  defp thread_flow_origin(thread_id, visited \\ MapSet.new(), depth \\ @max_origin_depth)

  defp thread_flow_origin(_thread_id, _visited, depth) when depth <= 0, do: {[], false}

  defp thread_flow_origin(thread_id, visited, depth) when is_binary(thread_id) do
    if MapSet.member?(visited, thread_id) do
      {[], false}
    else
      stream = safe_stream_state(thread_id)
      visited = MapSet.put(visited, thread_id)

      case latest_run(stream) do
        %{} = run -> resolve_run_origin(stream, run, thread_id, visited, depth)
        _ -> ancestor_flow_origin(stream, thread_id, visited, depth)
      end
    end
  end

  defp thread_flow_origin(_thread_id, _visited, _depth), do: {[], false}

  defp latest_run(stream) do
    runs = StreamState.list(stream, "run")

    newest_run(Enum.filter(runs, &(&1["status"] in @active_run_statuses))) ||
      newest_run(
        Enum.reject(
          runs,
          &(&1["status"] == "queued" or HalC2.Projection.Shell.held_never_started?(&1) or
              HalC2.Projection.Shell.cancelled_unstarted?(&1))
        )
      ) ||
      HalC2.Projection.Shell.latest_run(runs) ||
      newest_run(runs)
  end

  defp newest_run([]), do: nil

  defp newest_run(runs) do
    runs
    |> Enum.reverse()
    |> Enum.max_by(
      &{&1["ordinal"] || 0, &1["requestedAt"] || &1["createdAt"] || "", &1["id"] || ""}
    )
  end

  defp safe_stream_state(thread_id) do
    Streams.state(thread_id)
  catch
    :exit, _ -> StreamState.new()
  end

  defp message_flow_origin(%{} = message, id) do
    flow_ids =
      [message["flowId"] || message["scheduledTaskId"] | List.wrap(message["flowIds"])]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    {flow_ids, flow_ids != [] or message["fromFlow"] == true or flow_message_id?(id)}
  end

  defp message_flow_origin(_message, id), do: {[], flow_message_id?(id)}

  defp with_page_flow_origin(%{"originFlowId" => id} = event) when is_binary(id), do: event
  defp with_page_flow_origin(%{"fromFlow" => true} = event), do: event

  # An agent's change reads its thread (and its ancestors) for the flow it is for. A
  # stalled thread must not hold the delivery until the activations it was armed for
  # are gone, so past `:page_origin_timeout` (ms) the change is nobody's flow's.
  defp with_page_flow_origin(
         %{"author" => %{"type" => "agent", "threadId" => thread_id} = author} = event
       )
       when is_binary(thread_id) do
    {origin, from_flow?} =
      within_time(
        fn -> author_flow_origin(thread_id, author["runId"]) end,
        Application.get_env(:hal_c2, :page_origin_timeout, 1_000)
      )

    put_flow_origin(event, origin, from_flow?)
  end

  defp with_page_flow_origin(event), do: event

  defp author_flow_origin(thread_id, run_id) when is_binary(run_id),
    do: run_id_flow_origin(thread_id, run_id)

  defp author_flow_origin(thread_id, _run_id), do: thread_flow_origin(thread_id)

  defp run_id_flow_origin(thread_id, run_id) do
    stream = safe_stream_state(thread_id)

    case StreamState.fetch(stream, "run", run_id) do
      %{} = run -> run_flow_origin(stream, run, thread_id, :infinity)
      _ -> thread_flow_origin(thread_id)
    end
  end

  # `originFlowId` names the first flow the event came from, `originFlowIds` every one
  # (a wake may answer several flows' notices); the triggers test membership.
  defp put_flow_origin(event, [first | _] = flow_ids, true),
    do:
      Map.merge(event, %{"fromFlow" => true, "originFlowId" => first, "originFlowIds" => flow_ids})

  defp put_flow_origin(event, [], true), do: Map.put(event, "fromFlow", true)

  defp put_flow_origin(event, _origin, _from_flow?), do: event

  defp flow_message_id?("flow-prompt:" <> _), do: true
  defp flow_message_id?("flow-report:" <> _), do: true
  defp flow_message_id?("flow-message:" <> _), do: true
  defp flow_message_id?(_), do: false

  @doc """
  The tools the flows that are on offer agents (`HalC2.Mcp`): one per name, the one
  `call_tool/2` runs when two flows offer the same name.
  """
  def tools do
    for {_flow_id, _node_id, config} <- offered(),
        do: HalC2.Flows.Nodes.McpTool.tool(config)
  end

  defp offered do
    Live.armed(:mcp)
    |> Enum.sort_by(fn {flow_id, node_id, _} -> {flow_id, node_id} end)
    |> Enum.uniq_by(fn {_, _, config} -> HalC2.Flows.Nodes.McpTool.name(config) end)
  end

  # `HalC2.Pump` matches messages by tag, so a flow tool wait consumes
  # `:hal_c2_flow_call` and `:DOWN` messages arriving in the waiting process's mailbox;
  # callers (Bandit MCP connections and direct MCP callers) do not multiplex unrelated
  # flow calls or monitors on it.
  @flow_call_tags %{hal_c2_flow_call: true, DOWN: true}

  # Lookups a tool call makes before it answers that its tool kept changing under it.
  @tool_tries 3

  @doc """
  Runs the flow that offers the tool `name` with `arguments` and answers what its
  tool answer took, or nil when no flow that is on offers it.
  """
  def call_tool(name, arguments, tries \\ @tool_tries),
    do: call_tool_on(name, arguments, tries, nil)

  # A call refused as `:rearmed` looks its name up again on the flow it matched
  # (`flow`) alone: another flow offering the same name never takes its arguments.
  defp call_tool_on(name, arguments, tries, flow) do
    case find_tool(name, flow) do
      nil ->
        nil

      {flow_id, _node_id, _config} = registration ->
        case Live.call(flow_id, tool_trigger(registration, name, arguments)) do
          {:error, :rearmed} when tries > 1 -> call_tool_on(name, arguments, tries - 1, flow_id)
          answer -> format_tool_answer(answer)
        end
    end
  end

  @doc false
  def begin_call_tool(name, arguments, tries \\ @tool_tries),
    do: begin_call_tool_on(name, arguments, tries, nil)

  defp begin_call_tool_on(name, arguments, tries, flow) do
    case find_tool(name, flow) do
      nil ->
        nil

      {flow_id, _node_id, _config} = registration ->
        ref = make_ref()
        trigger = tool_trigger(registration, name, arguments)

        case Live.begin_call(flow_id, trigger, ref, self()) do
          {:waiting, live_pid} ->
            mon = Process.monitor(live_pid)
            {:receive, @flow_call_tags, :infinity, %{ref: ref, mon: mon}}

          {:error, :rearmed} when tries > 1 ->
            begin_call_tool_on(name, arguments, tries - 1, flow_id)

          {:error, _} = err ->
            {:done, format_tool_answer(err)}
        end
    end
  end

  @doc false
  def step_call_tool(%{ref: ref, mon: mon}, {:message, {:hal_c2_flow_call, ref, fired}}) do
    Process.demonitor(mon, [:flush])
    {:done, format_tool_answer(fired)}
  end

  def step_call_tool(%{ref: ref, mon: mon}, {:message, {:DOWN, mon, :process, _pid, reason}}) do
    receive do
      {:hal_c2_flow_call, ^ref, fired} ->
        {:done, format_tool_answer(fired)}
    after
      0 ->
        {:done, {:error, "flow_failed", "The flow stopped during this run (#{inspect(reason)})."}}
    end
  end

  def step_call_tool(%{ref: _, mon: _} = state, {:message, _other}),
    do: {:receive, @flow_call_tags, :infinity, state}

  # The registration that offers the tool `name`, `{flowId, nodeId, config}`, or nil;
  # with `flow`, only when that flow's is the one offered.
  defp find_tool(name, flow) do
    Enum.find(offered(), fn {flow_id, _, config} ->
      HalC2.Flows.Nodes.McpTool.name(config) == name and flow in [nil, flow_id]
    end)
  end

  # A call carries the registration it matched (`:mcp`): one its flow's Live has since
  # armed again without, as a tool renamed while the Live rebuilt, is refused as
  # `:rearmed`, and the call looks its name up again on that flow, so it reaches the
  # tool that flow now offers by that name or none. One its Live queued behind another
  # run is held to that registration until it starts (`HalC2.Flows.Run.execute/5`).
  defp tool_trigger({_flow_id, node_id, _config} = registration, name, arguments) do
    %{
      node_id: node_id,
      mcp: registration,
      payload: if(is_map(arguments), do: arguments, else: %{}),
      key: "mcp:" <> HalC2.Environment.uuid4(),
      summary: "An agent called #{name}",
      own_summary: true,
      coalesce: false
    }
  end

  defp format_tool_answer({:ok, %{"status" => "completed"}, answer}),
    do: {:ok, %{"answer" => answer}}

  defp format_tool_answer({:ok, run, _}),
    do: {:error, "flow_failed", run["error"] || "The flow's run #{run["status"]}."}

  defp format_tool_answer({:error, %{"message" => message}}),
    do: {:error, "flow_failed", message}

  defp format_tool_answer({:error, reason}),
    do: {:error, "flow_failed", inspect(reason)}

  @doc """
  Fires a flow's schedule trigger from its timer record (`HalC2.ScheduledTasks`) and
  answers once the run ends: `{:ok, run_id}` for a completed run (nil when another MC of
  the cluster has it), else why not (the
  timer records any other answer as a failed run, so a scheduled task's history says
  how its prompt fared, not merely that its run queued). The timer only fires a
  schedule it armed, which arming only a flow that is on does; a timer run someone
  asked for by hand (a scheduled task's "run now") fires a paused flow too.

  Flows that are down (not started yet, or restarting) answer `{:error, :not_started}`,
  whether the run finds them down as it starts or they go down before its flow's
  `Live` takes it (`Live.take/2`), as does a run whose `Live` alone stopped before
  taking it: the run never began, and the timer holds the record until it can fire
  it again rather than count a failed run. A `Live` that stops after taking the run
  still fails it, so no run goes twice.

  `tell`, `{pid, message}`, is sent the message once the run is taken: from then on
  `fire_key` starts no other run, whatever stops.
  """
  def scheduled(task, fire_key, tell \\ nil)

  def scheduled(%{"flow" => %{"flowId" => flow_id, "nodeId" => node_id}} = task, fire_key, tell) do
    # A webhook delivery's prompt, filled in from its request, rides in the event.
    {payload, summary} =
      case task["webhookPrompt"] do
        prompt when is_binary(prompt) ->
          {%{"firedAt" => Entities.now(), "prompt" => prompt}, "On a webhook request"}

        _ ->
          {%{"firedAt" => Entities.now()}, "On schedule"}
      end

    by_hand = String.ends_with?(fire_key, ":manual")

    claim_key =
      if Node.list() != [] do
        schedule_claim_key(flow_id, node_id, task, fire_key, by_hand)
      end

    trigger = %{
      node_id: node_id,
      payload: payload,
      key: "schedule:" <> fire_key,
      summary: summary,
      own_summary: true,
      coalesce: true,
      by_hand: by_hand,
      tell: tell
    }

    with :ok <- started(),
         {:ok, flow} <- fetch(flow_id),
         :ok <- not_held(flow),
         {:ok, %{"status" => "completed"} = run, _answer} <-
           take_claimed(claim_key, flow_id, node_id, trigger) do
      {:ok, run["id"]}
    else
      :already_claimed ->
        {:ok, nil}

      # The key already started its run: a fire delivered twice answers that run.
      {:ok, run_id} when is_binary(run_id) ->
        {:ok, run_id}

      {:ok, run, _answer} ->
        {:error, node_error(run) || "The flow's run #{run["status"]}."}

      {:error, :not_started} ->
        {:error, :not_started}

      {:error, %{"message" => message}} ->
        {:error, message}

      {:error, {:cluster_claim, reason}} ->
        {:error, "Could not coordinate scheduled run across cluster: #{inspect(reason)}"}
    end
  catch
    # The flows' supervisor of Lives went away between the check and the start of the
    # flow's Live: no Live took the run.
    :exit, {_reason, {GenServer, :call, [HalC2.Flows.Lives | _]}} -> {:error, :not_started}
  end

  def scheduled(_task, _fire_key, _tell), do: {:error, "The task names no flow."}

  @doc false
  def schedule_claim_key(_flow_id, _node_id, _task, _fire_key, true), do: nil

  def schedule_claim_key(flow_id, node_id, task, fire_key, false) do
    webhook? =
      is_binary(task["webhookPrompt"]) or
        match?(%{"type" => "webhook"}, task["schedule"]) or
        String.contains?(fire_key, ":webhook:")

    if webhook? do
      case task["webhookKey"] do
        key when is_binary(key) and key != "" ->
          "flow:#{flow_id}:webhook:#{node_id}:#{key}"

        _ ->
          nil
      end
    else
      case schedule_slot(task) do
        slot when is_binary(slot) -> "flow:#{flow_id}:schedule:#{node_id}:#{slot}"
        nil -> nil
      end
    end
  end

  defp schedule_slot(task) do
    raw =
      task["nextRunAt"] ||
        case task["schedule"] do
          %{"type" => "once", "runAt" => run_at} -> run_at
          _ -> nil
        end

    case parse_unix_ms(raw) do
      nil -> nil
      unix_ms -> format_schedule_slot(task["schedule"], unix_ms)
    end
  end

  defp format_schedule_slot(schedule, unix_ms) do
    case interval_schedule_ms(schedule) do
      ms when is_integer(ms) and ms > 0 -> "interval:#{ms}:#{div(unix_ms, ms)}"
      nil -> Integer.to_string(unix_ms)
    end
  end

  defp interval_schedule_ms(%{"type" => "interval", "everyMs" => ms})
       when is_integer(ms) and ms > 0,
       do: ms

  defp interval_schedule_ms(%{"type" => "interval", "everyMinutes" => mins})
       when is_number(mins) and mins > 0 do
    ms = round(mins * 60_000)
    if ms > 0, do: ms
  end

  defp interval_schedule_ms(_), do: nil

  defp parse_unix_ms(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_unix_ms(_), do: nil

  @doc false
  def take_claimed(nil, flow_id, _node_id, trigger), do: Live.take(flow_id, trigger)

  def take_claimed(claim_key, flow_id, node_id, trigger) do
    case Coordinator.claim(claim_key, %{source: :schedule, flow_id: flow_id, node_id: node_id}) do
      :ok -> take_with_claim(claim_key, flow_id, trigger)
      {:error, {:already_claimed, _}} -> :already_claimed
      {:error, reason} -> {:error, {:cluster_claim, reason}}
    end
  end

  defp take_with_claim(claim_key, flow_id, trigger) do
    case Live.take(flow_id, trigger) do
      {:error, :not_started} = err ->
        Coordinator.release(claim_key)
        err

      {:error, %{"message" => _}} = err ->
        Coordinator.release(claim_key)
        err

      other ->
        other
    end
  catch
    :exit, {_reason, {GenServer, :call, [HalC2.Flows.Lives | _]}} = reason ->
      Coordinator.release(claim_key)
      exit(reason)

    :exit, {:not_started, _} = reason ->
      Coordinator.release(claim_key)
      exit(reason)
  end

  # A run's failed node's own message, without the label the run's error
  # carries: a scheduled task's history reads the error's message, as it
  # always has ("Thread not found.", not who hit it).
  defp node_error(run) do
    failed =
      (run["nodes"] || %{})
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.find_value(fn
        {_id, %{"status" => "failed", "error" => error}} -> error
        _ -> nil
      end)

    failed || run["error"]
  end

  @doc """
  Whether flows can take a run: `:ok` once their processes are up, `{:error,
  :not_started}` before they start and while they restart. The scheduled tasks'
  timer arms a flow's record on the same answer.
  """
  def started do
    if Process.whereis(HalC2.Flows.Lives), do: :ok, else: {:error, :not_started}
  end

  # --- boot --------------------------------------------------------------------------

  @doc """
  Fails what a stop cut off: every run of every flow still queued, running or waiting
  ends failed, saying `reason` (by default, that the MC restarted). Run as the MC starts
  flows, and again whenever the processes they run in restart, before any starts again.
  A run waiting on a proposal (`Run.proposal_waits?/1`) is left to wait: its flow's
  `Live` takes it up again.
  """
  def fail_cut_off(reason \\ nil) do
    cut_off =
      if reason, do: &HalC2.Flows.Run.cut_off(&1, reason), else: &HalC2.Flows.Run.cut_off/1

    for flow <- list() do
      Streams.transact(stream_id(flow["id"]), :flow, fn state ->
        changes =
          for run <- StreamState.list(state, "flowRun"),
              run["status"] in ~w(queued running waiting),
              not Run.proposal_waits?(run),
              do: {"flowRun", run["id"], Patch.diff(run, cut_off.(run))}

        {changes, :ok}
      end)
    end

    :ok
  end

  @doc """
  Deletes the flows of plugins removed while the MC was down, starts the flows that are
  on, and drops timer records no flow's schedule stands behind any more. Scheduled
  tasks an older MC saved become flows first (`migrate_scheduled_tasks/0`), so they
  start — and are aimed — as the flows they now are.
  """
  def boot do
    migrate_scheduled_tasks()

    # The plugins' scan ran before flows started, so it pruned nothing. With no plugin
    # host here (a test's), nothing is pruned.
    case HalC2.Plugins.installed() do
      nil -> :ok
      installed -> Shipped.prune(installed)
    end

    # The running plugins' flows, and every flow's hold, before any is armed.
    Shipped.refresh()
    # A flow that cannot start leaves the rest to start; the GitHub poller starts
    # every flow that is on without a Live again, and shows why on the flow.
    # A flow that is off still takes up the runs it left waiting on a proposal.
    for flow <- list(), flow["enabled"] or proposal_waits?(flow["id"]) do
      try do
        Live.ensure(flow["id"])
      catch
        :exit, {:not_started, message} -> Logger.warning("#{flow["id"]}: #{message}")
      end
    end

    # An MC without its timer (a test's) has no records to drop.
    if Process.whereis(HalC2.ScheduledTasks) do
      prune_timer_records()
      HalC2.ScheduledTasks.refresh_all()
    end

    :ok
  end

  defp proposal_waits?(flow_id),
    do:
      Enum.any?(
        StreamState.list(Streams.state(stream_id(flow_id)), "flowRun"),
        &Run.proposal_waits?/1
      )

  # A timer record stands while its flow has the schedule node it names, turned off
  # with a flow that is off; a record whose flow or node is gone goes. For an off,
  # unheld flow, disabling goes through `prune_disable/1` so a record still marked
  # `flowEnablePending` (owned by `finish_interrupted_moves/0` for the next boot) stays
  # enabled, checked inside `HalC2.ScheduledTasks` against live state.
  defp prune_timer_records do
    for task <- HalC2.ScheduledTasks.flow_tasks() do
      %{"flowId" => flow_id, "nodeId" => node_id} = task["flow"]
      flow = get(flow_id)
      node = flow && graph(Streams.state(stream_id(flow_id))).nodes[node_id]

      cond do
        node == nil or node["type"] != "trigger.schedule" ->
          HalC2.ScheduledTasks.delete(%{"id" => task["id"]})

        flow["held"] != nil and task["enabled"] ->
          HalC2.ScheduledTasks.set_enabled(%{"id" => task["id"], "enabled" => false})

        not flow["enabled"] and task["enabled"] ->
          HalC2.ScheduledTasks.prune_disable(task["id"])

        true ->
          :ok
      end
    end
  end

  @doc """
  Makes a flow of every scheduled task saved before scheduled tasks were flows: a
  schedule trigger sending its prompt (`agent.send`), with the task's id, title,
  schedule, destination and launch settings. Done once per task — its record becomes
  the trigger's timer record with its next run and history kept
  (`HalC2.ScheduledTasks.migrated/3`), so nothing fires early, late or twice for the
  move. A task whose flow is already there (an MC stopped mid-move) is finished, not
  remade. One that cannot be made is logged and left for the next start.
  """
  def migrate_scheduled_tasks do
    if Process.whereis(HalC2.ScheduledTasks) do
      for task <- HalC2.ScheduledTasks.prompt_tasks() do
        try do
          migrate_scheduled_task(task)
        rescue
          error ->
            require Logger

            Logger.error(
              "scheduled task #{task["id"]} did not become a flow: #{Exception.message(error)}"
            )
        catch
          :exit, reason ->
            require Logger
            Logger.error("scheduled task #{task["id"]} did not become a flow: #{inspect(reason)}")
        end
      end

      finish_interrupted_moves()
    end

    :ok
  end

  # A move converts a task's record before it turns its flow on, leaving
  # `flowEnablePending` on the record until the flow is armed
  # (`HalC2.ScheduledTasks`). A record still carrying it, still enabled,
  # whose flow is off and unheld is a move an MC stop cut in two: turn the
  # flow on, as the move was about to, so the task keeps the state it was
  # saved with. Nothing else reads the mark — a task paused since has no
  # mark (arming cleared it) or a record that is off, and stays paused. One
  # that cannot be turned on is logged and left, marked, for the next start.
  defp finish_interrupted_moves do
    for task <- HalC2.ScheduledTasks.flow_tasks(),
        task["flowEnablePending"] == true,
        task["enabled"] == true,
        %{"flowId" => flow_id} = task["flow"],
        flow = get(flow_id),
        flow != nil,
        flow["enabled"] == false,
        flow["held"] == nil do
      try do
        set_enabled(flow_id, true)
      rescue
        error ->
          require Logger

          Logger.error(
            "scheduled task #{flow_id} was not turned back on after its move: #{Exception.message(error)}"
          )
      catch
        :exit, reason ->
          require Logger

          Logger.error(
            "scheduled task #{flow_id} was not turned back on after its move: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  defp migrate_scheduled_task(task) do
    id = task["id"]

    flow =
      case get(id) do
        nil ->
          {:ok, flow} = create(task["title"] || "Scheduled task", id, task["createdAt"])
          flow

        flow ->
          flow
      end

    nodes = graph(Streams.state(stream_id(id))).nodes

    schedule_node =
      Enum.find(Map.values(nodes), &(&1["type"] == "trigger.schedule")) ||
        add_migrated_node(id, "trigger.schedule", 0, schedule_config(task["schedule"]))

    send_node =
      Enum.find(
        Map.values(nodes),
        &(&1["type"] == "agent.send" and (&1["config"] || %{})["scheduledTask"] == true)
      ) || add_migrated_node(id, "agent.send", 300, send_config(task))

    {:ok, _} =
      connect(%{
        "flowId" => id,
        "from" => %{"nodeId" => schedule_node["id"], "port" => "event"},
        "to" => %{"nodeId" => send_node["id"], "port" => "event"}
      })

    # The record becomes the trigger's timer record before the flow is turned on, so
    # arming it builds on its next run and history rather than aiming afresh.
    :ok =
      HalC2.ScheduledTasks.migrated(
        id,
        Live.task_id(id, schedule_node["id"]),
        schedule_node["id"]
      )

    if task["enabled"] and not flow["enabled"], do: set_enabled(id, true)
    :ok
  end

  defp add_migrated_node(flow_id, type, x, config) do
    {:ok, node} =
      add_node(
        %{
          "flowId" => flow_id,
          "type" => type,
          "position" => %{"x" => x, "y" => 0},
          "config" => config
        },
        floor: false,
        webhook: true
      )

    node
  end

  # A schedule trigger's config for a scheduled task's schedule. The nils clear the
  # other kind's keys on an update (`update_node/1` deletes a key set to nil);
  # `add_node/1` drops them on a creation.
  @doc "A schedule trigger's config for a scheduled task's schedule."
  def schedule_config(%{"type" => "fixed_time", "timeOfDay" => time} = schedule) do
    %{
      "timeOfDay" => time,
      "weekdays" => List.wrap(schedule["weekdays"]),
      "everyMinutes" => nil,
      "everyMs" => nil,
      "runAt" => nil,
      "webhook" => nil
    }
  end

  def schedule_config(%{"type" => "interval", "everyMs" => ms}) when is_integer(ms) do
    %{
      "everyMs" => ms,
      "everyMinutes" => ms / 60_000,
      "timeOfDay" => nil,
      "weekdays" => nil,
      "runAt" => nil,
      "webhook" => nil
    }
  end

  def schedule_config(%{"type" => "once", "runAt" => run_at}) do
    %{
      "runAt" => run_at,
      "timeOfDay" => nil,
      "weekdays" => nil,
      "everyMinutes" => nil,
      "everyMs" => nil,
      "webhook" => nil
    }
  end

  # A webhook's settings; the signature's secret is the task's, never the node's.
  def schedule_config(%{"type" => "webhook"} = schedule) do
    signature = schedule["signature"]

    %{
      "webhook" => %{
        "signature" => signature && Map.take(signature, ~w(header encoding prefix)),
        "filters" => schedule["filters"] || [],
        "dedupe" => schedule["dedupe"] || %{}
      },
      "timeOfDay" => nil,
      "weekdays" => nil,
      "everyMinutes" => nil,
      "everyMs" => nil,
      "runAt" => nil
    }
  end

  def schedule_config(_schedule), do: %{"everyMinutes" => 60, "webhook" => nil}

  # A task-backed schedule holds its interval as both `everyMs` and
  # `everyMinutes` (`schedule_config/1` writes the pair, and the read prefers
  # the milliseconds, which is how a legacy count under the minute floor
  # reads back). An edit that sets only the minutes the editor exposes must
  # not leave the stale millisecond count in charge, and one that sets only
  # milliseconds refreshes the minutes beside it, as a task save writes them.
  # A run time is kept in the one form the RPC path stores and every client's
  # contract reads (`canonical_run_at/1`): Elixir also reads `2099-06-01
  # 09:00:00Z`, which the clients would not.
  defp edited_schedule(config, "trigger.schedule", changes) do
    config =
      case config["runAt"] do
        run_at when is_binary(run_at) ->
          Map.put(config, "runAt", HalC2.Flows.Nodes.Schedule.canonical_run_at(run_at))

        _ ->
          config
      end

    cond do
      changes["everyMinutes"] != nil and changes["everyMs"] == nil ->
        Map.delete(config, "everyMs")

      is_integer(changes["everyMs"]) and changes["everyMinutes"] == nil ->
        Map.put(config, "everyMinutes", changes["everyMs"] / 60_000)

      true ->
        config
    end
  end

  defp edited_schedule(config, _type, _changes), do: config

  # The minute floor every schedule keeps (`HalC2.ScheduledTasks` refuses to
  # arm a new or changed interval under it): such an interval is refused
  # here, where the editor sees the refusal, instead of saving a node whose
  # timer then never exists. A schedule an older MC saved under the floor
  # may still be saved while it is the node's schedule unchanged, as its
  # rearming is allowed, so an edit is judged against the node it replaces
  # (`previous`, nil for a new node) — which `validate/1` alone cannot see.
  defp schedule_floor("trigger.schedule", previous, config) do
    schedule = HalC2.Flows.Nodes.Schedule.schedule(config)

    unchanged =
      previous != nil and schedule == HalC2.Flows.Nodes.Schedule.schedule(previous)

    case schedule do
      %{"type" => "interval", "everyMs" => ms}
      when is_integer(ms) and ms < 60_000 and not unchanged ->
        {:error, "The schedule's interval must be at least a minute."}

      _ ->
        :ok
    end
  end

  defp schedule_floor(_type, _previous, _config), do: :ok

  # A schedule becomes a webhook's, or stops being one, only through its scheduled
  # task's settings (`HalC2.ScheduledTasks.upsert/1`, which passes `webhook: true`):
  # they make and drop the task's URL token and signing secret with it, which an
  # edit of the node alone would leave behind or never make.
  defp webhook_kind("trigger.schedule", previous, config, opts) do
    if opts[:webhook] == true or is_map((previous || %{})["webhook"]) == is_map(config["webhook"]),
      do: :ok,
      else:
        {:error,
         "A schedule becomes a webhook, or stops being one, in its scheduled task's settings."}
  end

  defp webhook_kind(_type, _previous, _config, _opts), do: :ok

  @doc "A prompt-sending node's config for a scheduled task's destination and launch."
  def send_config(task) do
    %{
      "scheduledTask" => true,
      "prompt" => task["prompt"],
      "projectId" => task["projectId"],
      "threadId" => task["threadId"],
      "title" => task["title"],
      "workspaceStrategy" => task["workspaceStrategy"],
      "modelSelection" => task["modelSelection"],
      "runtimeMode" => task["runtimeMode"],
      "interactionMode" => task["interactionMode"],
      "createdBy" => task["createdBy"] || "user",
      "creationSource" => task["creationSource"] || "web"
    }
  end

  # --- errors ------------------------------------------------------------------------

  def not_found(id),
    do: {:error, %{"_tag" => "FlowNotFound", "message" => "There is no flow #{id}."}}

  defp node_not_found(id),
    do: {:error, %{"_tag" => "FlowNotFound", "message" => "There is no node #{id} in the flow."}}

  defp run_not_found(id),
    do: {:error, %{"_tag" => "FlowNotFound", "message" => "There is no run #{id} of the flow."}}

  defp invalid(message), do: {:error, message}
end
