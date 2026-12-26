defmodule HalC2.Flows.Nodes.ForEach do
  @moduledoc """
  Runs one node type once per item of a list, at most `limit` at a time, and hands on
  what each gave, in the list's order. The item goes into the type's `port` (its first
  input when that is not set), with the node's `config` as the type's settings, and
  each result is the type's `output` (its first output when not set). The first item,
  in the list's order, that fails fails the node, naming the item; the items not
  started by then do not start.

  For `agent.run` items under a run that can park (`ctx.park`), all active items are
  driven directly in the run's own process so the run parks with an empty stack while
  waiting on agent turns, holding nothing back of a release upgrade. Other node types
  run each item in a process of its own with the node's ctx, so what the run's ctx
  records goes on this node; an item that raises fails as its item, as a node would.
  The thread each item's agent starts goes on the node until the item ends
  (`ctx.item_thread`), so cancelling the run stops every turn still going. Its type
  cannot be a trigger, which only starts runs, nor a proposal: a run waits on one
  proposal of a node at a time. Nor a lock: its key would be held only while the item
  ran it, and a key the run holds already would have the item wait on its own run.
  Nor can it be a type that needs a grant (`c:HalC2.Flows.NodeType.needs/1`), which is
  granted to a node of its own.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.Flows.NodeTypes
  alias HalC2.Flows.Nodes.AgentRun

  @most 16
  @recheck 5_000

  @impl true
  def spec do
    spec(%{
      "type" => "forEach",
      "label" => "For each",
      "description" => "Runs a node once for each item of a list, a few at a time.",
      "category" => "control",
      "role" => "step",
      "inputs" => [input("items", "Items", "list")],
      "outputs" => [output("results", "Results", "list")],
      "config" => [
        setting("type", "Node type", "text", %{
          "description" => "The node type to run for each item, such as agent.run."
        }),
        setting("config", "Its settings", "object"),
        setting("port", "Item goes into", "text", %{
          "description" => "Its input the item goes into. Empty is its first."
        }),
        setting("output", "Result is", "text", %{
          "description" => "Its output each result is. Empty is its first."
        }),
        setting("limit", "At most at once", "number", %{"default" => 1})
      ]
    })
  end

  # A node just added has no type yet, and a plugin's type may be off as it is saved:
  # those fail as the node runs. What can never run here is refused as it is saved.
  @impl true
  def validate(config) do
    type = text(config, "type")

    cond do
      not is_integer(limit(config)) -> limit(config)
      type == nil or NodeTypes.spec(type) == nil -> :ok
      true -> with {:ok, _spec} <- inner(config), do: :ok
    end
  end

  @impl true
  def run(inputs, config, ctx) do
    case ctx[:pending] do
      %{} = state ->
        drive_agents(state, ctx)

      nil ->
        with {:ok, spec} <- inner(config),
             limit when is_integer(limit) <- limit(config),
             {:ok, port} <- port(spec, "inputs", config["port"]),
             {:ok, output} <- port(spec, "outputs", config["output"]) do
          items = items(inputs["items"])
          type = config["type"]
          inner_cfg = inner_config(config)

          if type == "agent.run" and is_function(ctx[:park], 1) do
            start_agents(items, inner_cfg, port, output, limit, ctx)
          else
            each(items, type, inner_cfg, port, output, limit, ctx)
          end
        end
    end
  end

  @doc false
  # Whether any active agent item's turn ended or hit its cap, so `HalC2.Flows.Run.parked/3`
  # wakes and advances the for each rather than hibernating again on streaming tokens.
  def ready?(%{active: active}), do: Enum.any?(Map.values(active), &AgentRun.ready?/1)

  @doc "A value as the items it holds: a list as it is, nothing as none, anything else as one."
  def items(nil), do: []
  def items(list) when is_list(list), do: list
  def items(value), do: [value]

  # --- parked agent.run driver ---------------------------------------------------------

  defp start_agents([], _config, _port, _output, _limit, _ctx),
    do: {:ok, %{"results" => []}}

  defp start_agents(items, config, port, output, limit, ctx) do
    state = %{
      remaining: Enum.with_index(items, 1) |> Enum.map(fn {item, n} -> {n, item} end),
      active: %{},
      done: %{},
      failed: nil,
      total: length(items),
      limit: limit,
      port: port,
      output: output,
      config: config
    }

    drive_agents(state, ctx)
  end

  defp drive_agents(state, ctx) do
    state =
      state
      |> advance_agents(ctx)
      |> stop_after_failure(ctx)
      |> launch_agents(ctx)
      |> stop_after_failure(ctx)

    cond do
      state.active != %{} ->
        deadline = state.active |> Map.values() |> Enum.map(& &1.deadline) |> Enum.min()

        case ctx.park.({:for_each, state, deadline}) do
          :wait_here ->
            __MODULE__.wait_agents_here(state, deadline)
            drive_agents(state, ctx)
        end

      state.failed != nil ->
        {n, message} = state.failed
        {:error, "Item #{n}: #{message}"}

      true ->
        {:ok, %{"results" => for(n <- 1..state.total, do: state.done[n])}}
    end
  end

  defp advance_agents(state, ctx) do
    state.active
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(state, fn {n, agent_state}, acc ->
      cond do
        earlier_failure?(acc.failed, n) ->
          acc

        not AgentRun.ready?(agent_state) ->
          acc

        true ->
          case safely_agent(fn -> AgentRun.advance(agent_state, item_ctx(ctx, n)) end) do
            {:ok, outputs} when is_map(outputs) ->
              clear_item_thread(ctx, n)

              %{
                acc
                | active: Map.delete(acc.active, n),
                  done: Map.put(acc.done, n, outputs[acc.output])
              }

            {:wait, next} ->
              %{acc | active: Map.put(acc.active, n, next)}

            {:error, message} when is_binary(message) ->
              AgentRun.unwatch(agent_state.thread_id)
              clear_item_thread(ctx, n)
              record_failure(%{acc | active: Map.delete(acc.active, n)}, n, message)

            other ->
              AgentRun.unwatch(agent_state.thread_id)
              clear_item_thread(ctx, n)

              record_failure(
                %{acc | active: Map.delete(acc.active, n)},
                n,
                "the node answered #{inspect(other, limit: 5)}."
              )
          end
      end
    end)
  end

  defp launch_agents(
         %{failed: nil, active: active, limit: limit, remaining: [{n, item} | rest]} = state,
         ctx
       )
       when map_size(active) < limit do
    state = %{state | remaining: rest}

    case safely_agent(fn ->
           AgentRun.begin(%{state.port => item}, state.config, item_ctx(ctx, n))
         end) do
      {:ok, outputs} when is_map(outputs) ->
        clear_item_thread(ctx, n)
        launch_agents(%{state | done: Map.put(state.done, n, outputs[state.output])}, ctx)

      {:wait, agent_state} ->
        launch_agents(%{state | active: Map.put(state.active, n, agent_state)}, ctx)

      {:error, message} when is_binary(message) ->
        clear_item_thread(ctx, n)
        record_failure(state, n, message)

      other ->
        clear_item_thread(ctx, n)
        record_failure(state, n, "the node answered #{inspect(other, limit: 5)}.")
    end
  end

  defp launch_agents(state, _ctx), do: state

  # Once item `fail_n` failed, no later item (`n > fail_n`) can change the first failure
  # in list order and no unstarted item starts. Active later items are stopped now; active
  # earlier items (`n < fail_n`) still finish so an earlier failure takes precedence.
  defp stop_after_failure(%{failed: nil} = state, _ctx), do: state

  defp stop_after_failure(%{failed: {fail_n, _}} = state, ctx) do
    {later, keep} =
      Enum.split_with(state.active, fn {n, _} -> n > fail_n end)

    Enum.each(later, fn {n, agent_state} ->
      AgentRun.unwatch(agent_state.thread_id)
      AgentRun.stop_turn(agent_state.thread_id, {ctx.run_id, "#{ctx.node_id}:#{n}"})
      clear_item_thread(ctx, n)
    end)

    %{state | active: Map.new(keep), remaining: []}
  end

  defp earlier_failure?({fail_n, _}, n), do: fail_n < n
  defp earlier_failure?(nil, _n), do: false

  defp record_failure(%{failed: nil} = state, n, message),
    do: %{state | failed: {n, message}}

  defp record_failure(%{failed: {fail_n, _}} = state, n, message) when n < fail_n,
    do: %{state | failed: {n, message}}

  defp record_failure(state, _n, _message), do: state

  defp clear_item_thread(ctx, n) do
    if put = ctx[:item_thread], do: put.(n, nil)
  end

  defp safely_agent(fun) do
    fun.()
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, "It stopped: #{inspect(reason, limit: 5)}"}
    :throw, value -> {:error, "It threw #{inspect(value, limit: 5)}."}
  end

  @doc false
  def wait_agents_here(state, deadline) do
    unless ready?(state) do
      delay = min(max(deadline - System.monotonic_time(:millisecond), 0), @recheck)

      receive do
        {:hal_c2_stream, _, _} -> __MODULE__.wait_agents_here(state, deadline)
      after
        delay -> __MODULE__.wait_agents_here(state, deadline)
      end
    end
  end

  # --- task stream for non-parked node types -------------------------------------------

  defp each(items, type, config, port, output, limit, ctx) do
    items
    |> Enum.with_index(1)
    |> Task.async_stream(
      fn {item, n} -> {n, item(type, %{port => item}, config, ctx, n)} end,
      max_concurrency: limit,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {_n, {:ok, outputs}}}, {:ok, acc} when is_map(outputs) ->
        {:cont, {:ok, [outputs[output] | acc]}}

      {:ok, {n, {:error, message}}}, _acc when is_binary(message) ->
        {:halt, {:error, "Item #{n}: #{message}"}}

      {:ok, {n, other}}, _acc ->
        {:halt, {:error, "Item #{n}: the node answered #{inspect(other, limit: 5)}."}}

      {:exit, reason}, _acc ->
        {:halt, {:error, "An item stopped: #{inspect(reason, limit: 5)}"}}
    end)
    |> case do
      {:ok, results} -> {:ok, %{"results" => Enum.reverse(results)}}
      error -> error
    end
  end

  # Runs item `n`, answering what it answered, or the error it raised or exited with:
  # one item's crash fails its item, not the run.
  defp item(type, inputs, config, ctx, n) do
    NodeTypes.run(type, inputs, config, item_ctx(ctx, n))
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason ->
      # The run's end stopping the item's git ends the item with it.
      HalC2.Git.exit_if_stopped()
      {:error, "It stopped: #{inspect(reason, limit: 5)}"}

    :throw, value ->
      {:error, "It threw #{inspect(value, limit: 5)}."}
  after
    clear_item_thread(ctx, n)
  end

  # An item's ctx names it under the node, so what keys on the node id (an agent's
  # thread command) is its own per item. The thread an item starts is kept by item
  # (`ctx.item_thread`), so one item's thread does not take the place of another's.
  defp item_ctx(ctx, n) do
    # An item's process cannot park on its own: for agent items the for each parks instead.
    item = Map.put(%{ctx | node_id: "#{ctx.node_id}:#{n}", trigger: nil}, :park, nil)

    case ctx[:item_thread] do
      nil -> item
      put -> Map.put(item, :thread, fn thread_id -> put.(n, thread_id) end)
    end
  end

  defp inner(config) do
    case text(config, "type") do
      nil ->
        {:error, "Choose the node type to run for each item."}

      type ->
        case NodeTypes.spec(type) do
          nil -> {:error, "There is no node type #{type} on this MC."}
          %{"role" => "source"} -> {:error, "A trigger only starts runs; choose a step."}
          %{"type" => "proposal"} -> {:error, "A run waits on one proposal of a node at a time."}
          %{"type" => "forEach"} -> {:error, "For each cannot run another for each."}
          %{"type" => "lock"} -> {:error, "A lock holds for the run; put it before the for each."}
          spec -> if needs_grant?(type), do: {:error, granted(spec)}, else: {:ok, spec}
        end
    end
  end

  defp needs_grant?(type) do
    module = NodeTypes.module(type)
    module != nil and function_exported?(module, :needs, 1)
  end

  defp granted(spec),
    do: "#{spec["label"]} needs a grant of its own; give it a node, not a for each."

  defp inner_config(config), do: if(is_map(config["config"]), do: config["config"], else: %{})

  defp limit(config) do
    case config["limit"] do
      nil -> 1
      n when is_integer(n) and n in 1..@most -> n
      n when is_float(n) and n == trunc(n) and n >= 1 and n <= @most -> trunc(n)
      _ -> {:error, "At most at once is a whole number from 1 to #{@most}."}
    end
  end

  defp port(spec, side, wanted) do
    ports = spec[side] || []

    case {text(%{"p" => wanted}, "p"), ports} do
      {nil, [first | _]} ->
        {:ok, first["id"]}

      {nil, []} when side == "outputs" ->
        {:ok, nil}

      {nil, []} ->
        {:error, "#{spec["label"]} takes no input to put an item into."}

      {id, _} ->
        if Enum.any?(ports, &(&1["id"] == id)), do: {:ok, id}, else: missing(spec, side, id)
    end
  end

  defp missing(spec, "inputs", id), do: {:error, "#{spec["label"]} has no input #{id}."}
  defp missing(spec, "outputs", id), do: {:error, "#{spec["label"]} has no output #{id}."}
end

defmodule HalC2.Flows.Nodes.Lock do
  @moduledoc """
  Lets one run at a time through per key: the run that took the key holds it until it
  ends, however it ends, and another run reaching a lock on that key, in this flow or
  any other on this MC or a connected cluster peer, waits until then, shown waiting.
  The key is the `key` template filled from the value (`issue-{{number}}`), and the
  value goes on as it came. The key has no default: one shared by every run on the MC
  is never what was meant, so a blank key is refused as it is saved, and a lock just
  added, with none yet, fails as it runs.

  The holder is the process the node runs in: the run's (`HalC2.Flows.Run`), or an
  item's under a for each, which then holds the key for that item. Keys live in each
  MC's registry (`HalC2.Flows.Locks`), so a holder that dies, killed or crashed, lets
  its keys go, and a peer MC that disconnects lets all of its keys go and wakes
  waiting monitors with `:noconnection`. A key outlives nothing: a run waiting on a
  proposal after a restart takes its keys again as it goes on (`hold/4`).

  When no cluster peers are connected (`Node.list() == []`), acquisition takes a local
  registry fast path with no cluster overhead. When cluster peers are connected,
  acquisition, wait recording, and deadlock detection serialize across `[node() |
  peers]` via `:global.trans/3` and inspect peer registries via `:erpc`, keeping
  cluster-wide mutual exclusion and detecting multi-node wait cycles.

  Runs that take keys in different orders can wait on each other: one holds `a` and
  wants `b` while the other holds `b` and wants `a`. A run about to wait records the
  key it waits for in its MC's registry (`{:waits, pid}`) and then follows who holds
  that key across the cluster, what that holder waits for, and so on; reaching itself,
  it fails its lock instead of waiting forever, naming the keys. Recording and looking
  are one atomic step (`:global.trans/3`), so no loop forms that its last run did not
  see: of runs closing one at once, exactly one, the last to look, fails, and the
  others wait on.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.Flows.Nodes.Template

  @impl true
  def spec do
    spec(%{
      "type" => "lock",
      "label" => "Lock",
      "description" => "Lets one run at a time through for each key, such as each issue.",
      "category" => "control",
      "role" => "step",
      "inputs" => [input("value", "Value", "any")],
      "outputs" => [output("value", "Value", "any"), output("key", "Key", "text")],
      "config" => [
        setting("key", "Key", "text", %{
          "description" => "What runs share the lock by, such as issue-{{number}}."
        })
      ]
    })
  end

  @impl true
  def validate(config) do
    case config["key"] do
      nil -> :ok
      key when is_binary(key) -> if blank?(key), do: {:error, no_key()}, else: :ok
      _ -> {:error, "The lock's key is text, such as issue-{{number}}."}
    end
  end

  # How long a waiting run sits in `await/3` before it calls in again by name. A run can
  # wait as long as another holds the key, so it wakes now and then to move to this
  # module's newest code, or it would hold back the next release upgrade.
  @wake 5_000
  @rpc_timeout 5_000

  @impl true
  def run(inputs, config, ctx) do
    with key when is_binary(key) <- config["key"],
         false <- blank?(key) do
      case key(key, inputs["value"]) do
        "" ->
          {:error, "The lock's key came out empty."}

        key ->
          with :ok <- hold(key, ctx.waiting, @wake, ctx[:park]),
               do: {:ok, %{"value" => inputs["value"], "key" => key}}
      end
    else
      _ -> {:error, no_key()}
    end
  end

  # What it let through and by which key; `HalC2.Flows.Run` takes the key itself again.
  @impl true
  def recompute(inputs, config),
    do: {:ok, %{"value" => inputs["value"], "key" => key(config["key"] || "", inputs["value"])}}

  defp key(template, value), do: String.trim(Template.render(template, value))

  defp blank?(key), do: String.trim(key) == ""

  defp no_key,
    do: "The lock needs a key that says what runs share it by, such as issue-{{number}}."

  @doc """
  Takes `key` for the calling process, waiting while another holds it (on this MC or a
  connected cluster peer); `waiting` is called once, as it starts to wait. A process
  holding it already holds it still. Answers `{:error, message}`, holding nothing
  more, when waiting would never end: the key's holder waits, through others perhaps
  across connected MCs, on a key the caller holds. `wake` is how often, in ms, a wait
  moves to new code (see `await/3`, defaults to 5s when omitted or nil). `park`, when
  given, is called with `{:lock, ref}` for the monitor on the key's holder instead of
  waiting here: the run's own process parks with no stack (`HalC2.Flows.Run`), and
  walks on, taking the key, once that holder goes. Should it answer, the wait goes on
  here.
  """
  def hold(key, waiting \\ fn -> :ok end, wake \\ @wake, park \\ nil) do
    wake = wake || @wake

    case Node.list() do
      [] -> hold_local(key, waiting, wake, park)
      peers -> hold_cluster(key, peers, waiting, wake, park)
    end
  end

  defp hold_local(key, waiting, wake, park) do
    case Registry.register(HalC2.Flows.Locks, key, nil) do
      {:ok, _} ->
        Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
        :ok

      {:error, {:already_registered, holder}} when holder == self() ->
        :ok

      {:error, {:already_registered, holder}} ->
        case wait_unless_looped(key) do
          nil -> wait_on_holder(key, holder, waiting, wake, park)
          keys -> {:error, looped(keys)}
        end
    end
  end

  defp hold_cluster(key, peers, waiting, wake, park) do
    if local_holder(key) == self() do
      :ok
    else
      case acquire_or_wait_cluster(key, peers) do
        :acquired -> :ok
        {:wait, holder} -> wait_on_holder(key, holder, waiting, wake, park)
        {:loop, keys} -> {:error, looped(keys)}
        {:error, message} -> {:error, message}
        :aborted -> {:error, cluster_lock_error(key, :aborted)}
      end
    end
  end

  defp wait_on_holder(key, holder, waiting, wake, park) do
    ref = Process.monitor(holder)
    waiting.()
    if park, do: park.({:lock, ref})
    __MODULE__.await(key, ref, wake)
  end

  @doc false
  # Serializes cluster-wide lock acquisition, wait recording, and deadlock detection
  # across all connected nodes so two MCs cannot acquire the same key or close a wait
  # cycle simultaneously without exactly one seeing the loop.
  def acquire_or_wait_cluster(key, peers, rpc \\ default_rpc()) do
    :global.trans(
      {{__MODULE__, :waits}, self()},
      fn ->
        current_peers = rpc.peers.()

        case cluster_holder(key, current_peers, rpc) do
          {:ok, nil} ->
            register_or_wait(key, current_peers, rpc)

          {:ok, holder} when holder == self() ->
            Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
            :acquired

          {:ok, holder} ->
            check_cluster_wait(key, holder, current_peers, rpc)

          {:error, reason} ->
            Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
            {:error, cluster_lock_error(key, reason)}
        end
      end,
      [node() | peers]
    )
  end

  defp default_rpc do
    %{
      peers: &Node.list/0,
      remote_holder: &remote_holder/2,
      waits_for: &waits_for/1
    }
  end

  defp register_or_wait(key, peers, rpc) do
    case Registry.register(HalC2.Flows.Locks, key, nil) do
      {:ok, _} ->
        Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
        :acquired

      {:error, {:already_registered, holder}} when holder == self() ->
        Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
        :acquired

      {:error, {:already_registered, holder}} ->
        check_cluster_wait(key, holder, peers, rpc)
    end
  end

  defp check_cluster_wait(key, holder, peers, rpc) do
    wait_for(key)

    case cluster_loop(key, peers, [], rpc) do
      {:loop, keys} ->
        Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
        {:loop, keys}

      {:error, reason} ->
        Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
        {:error, cluster_lock_error(key, reason)}

      :ok ->
        {:wait, holder}
    end
  end

  # Records that the caller waits for `key`, unless that closes a loop, whose keys it
  # answers. One run at a time on this MC, so two runs closing a loop at once do not
  # both see it: every wait recorded before has been looked past, and no loop stands.
  defp wait_unless_looped(key) do
    :global.trans(
      {{__MODULE__, :waits}, self()},
      fn ->
        wait_for(key)

        with keys when is_list(keys) <- loop(key) do
          Registry.unregister(HalC2.Flows.Locks, {:waits, self()})
          keys
        end
      end,
      [node()]
    )
  end

  @doc false
  # Waits for the holder `ref` monitors to go, then takes `key`. Each `wake` ms with no
  # word it calls itself again by name, keeping the one monitor, so the waiting process
  # runs the module's newest code and an upgrade can purge the old.
  def await(key, ref, wake) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> hold(key, fn -> :ok end, wake)
    after
      wake -> __MODULE__.await(key, ref, wake)
    end
  end

  # Records that the caller waits for `key`.
  defp wait_for(key) do
    case Registry.register(HalC2.Flows.Locks, {:waits, self()}, key) do
      {:ok, _} -> :ok
      {:error, _} -> Registry.update_value(HalC2.Flows.Locks, {:waits, self()}, fn _ -> key end)
    end
  end

  # The keys from `key` round to one the caller holds, each held by a process that
  # waits for the next, or nil when the chain ends at a process not waiting.
  defp loop(key, keys \\ []) do
    with holder when is_pid(holder) <- local_holder(key),
         false <- key in keys do
      if holder == self() and keys != [] do
        Enum.reverse([key | keys])
      else
        case local_waits(holder) do
          next when is_binary(next) -> loop(next, [key | keys])
          nil -> nil
        end
      end
    else
      _ -> nil
    end
  end

  defp cluster_loop(key, peers, keys, rpc) do
    if key in keys do
      :ok
    else
      case cluster_holder(key, peers, rpc) do
        {:ok, holder} when is_pid(holder) ->
          if holder == self() and keys != [] do
            {:loop, Enum.reverse([key | keys])}
          else
            case rpc.waits_for.(holder) do
              {:ok, next} when is_binary(next) -> cluster_loop(next, peers, [key | keys], rpc)
              {:ok, nil} -> :ok
              {:error, reason} -> {:error, reason}
            end
          end

        {:ok, nil} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp waits_for(pid) when node(pid) == node(), do: {:ok, local_waits(pid)}

  defp waits_for(pid) do
    {:ok, :erpc.call(node(pid), __MODULE__, :local_waits, [pid], @rpc_timeout)}
  catch
    kind, reason -> classify_waits_error(kind, reason)
  end

  @doc false
  def classify_waits_error(:error, {:erpc, :noconnection}), do: {:ok, nil}
  def classify_waits_error(:error, {:exception, :undef, _}), do: {:ok, nil}
  def classify_waits_error(:exit, {:exception, :noproc}), do: {:ok, nil}
  def classify_waits_error(:error, {:erpc, :noproc}), do: {:ok, nil}
  def classify_waits_error(:exit, :noproc), do: {:ok, nil}
  def classify_waits_error(_kind, reason), do: {:error, reason}

  defp cluster_holder(key, peers, rpc) do
    case local_holder(key) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> rpc.remote_holder.(key, peers)
    end
  end

  defp remote_holder(_key, []), do: {:ok, nil}

  defp remote_holder(key, peers) do
    peers
    |> :erpc.multicall(__MODULE__, :local_holder, [key], @rpc_timeout)
    |> classify_remote_holders()
  end

  @doc false
  def classify_remote_holders(results) when is_list(results) do
    Enum.reduce_while(results, {:ok, nil}, fn
      {:ok, pid}, _acc when is_pid(pid) ->
        {:halt, {:ok, pid}}

      {:ok, nil}, acc ->
        {:cont, acc}

      {:error, {:erpc, :noconnection}}, acc ->
        {:cont, acc}

      {:error, {:exception, :undef, _}}, acc ->
        {:cont, acc}

      {:exit, {:exception, :noproc}}, acc ->
        {:cont, acc}

      {:error, {:erpc, :noproc}}, acc ->
        {:cont, acc}

      {:error, reason}, {:ok, nil} ->
        {:cont, {:error, reason}}

      {:exit, reason}, {:ok, nil} ->
        {:cont, {:error, reason}}

      other, {:ok, nil} ->
        {:cont, {:error, other}}

      _other, {:error, _} = acc ->
        {:cont, acc}
    end)
  end

  defp cluster_lock_error(key, reason) do
    "Could not verify cluster lock for #{key}: #{inspect(reason)}."
  end

  defp looped([wanted | rest]) do
    mine = List.last(rest)
    between = Enum.drop(rest, -1)

    chain =
      Enum.map_join(between, "", fn key -> "for #{key}, whose holder waits " end)

    "Waiting for #{wanted} would never end: the run holding it waits #{chain}for #{mine}, " <>
      "which this run holds."
  end

  @doc "Who holds `key` now on this MC or a connected cluster peer, or nil."
  def holder(key) do
    case cluster_holder(key, Node.list(), default_rpc()) do
      {:ok, pid} -> pid
      {:error, _} -> nil
    end
  end

  @doc false
  def local_holder(key) do
    if Process.whereis(HalC2.Flows.Locks) do
      case Registry.lookup(HalC2.Flows.Locks, key) do
        [{pid, _}] -> pid
        [] -> nil
      end
    end
  end

  @doc false
  def local_waits(pid) do
    if Process.whereis(HalC2.Flows.Locks) do
      case Registry.lookup(HalC2.Flows.Locks, {:waits, pid}) do
        [{^pid, key}] -> key
        [] -> nil
      end
    end
  end
end

defmodule HalC2.Flows.Nodes.Filter do
  @moduledoc """
  Passes on what matches: of a list, the items that do, and anything else as it is
  when it matches. An item matches when its `field` (a path such as `labels` or
  `user.login`; empty is the item itself) is `equals`, as text, or is a list holding
  it. With `equals` empty, an item matches when its field is there and not false or
  empty. A filter that keeps nothing hands nothing on, so what it feeds is skipped.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "filter",
      "label" => "Filter",
      "description" => "Passes on only what matches, such as the issues with a label.",
      "category" => "transform",
      "role" => "step",
      "inputs" => [input("value", "Value", "any")],
      "outputs" => [output("kept", "Kept", "any")],
      "config" => [
        setting("field", "Field", "text", %{
          "description" =>
            "What to look at, such as labels or user.login. Empty is the whole item."
        }),
        setting("equals", "Equals", "text", %{
          "description" => "Keep what equals this, or holds it. Empty keeps what has the field."
        })
      ]
    })
  end

  @impl true
  def branches?, do: true

  @impl true
  def run(inputs, config, _ctx) do
    path = String.split(text(config, "field", ""), ".", trim: true)
    wanted = text(config, "equals")

    case inputs["value"] do
      list when is_list(list) ->
        case Enum.filter(list, &matches?(&1, path, wanted)) do
          [] -> {:ok, %{}}
          kept -> {:ok, %{"kept" => kept}}
        end

      value ->
        if matches?(value, path, wanted), do: {:ok, %{"kept" => value}}, else: {:ok, %{}}
    end
  end

  @impl true
  def recompute(inputs, config), do: run(inputs, config, %{})

  @doc "Whether `item`'s field at `path` is `wanted` or holds it (`wanted` nil: is there at all)."
  def matches?(item, path, wanted), do: at(item, path) |> found?(wanted)

  # A path through a list goes into each of its items: `{:each, values}`, which is
  # found when one of them is.
  defp at(value, []), do: value
  defp at(%{} = map, [key | rest]), do: at(map[key], rest)
  defp at(list, path) when is_list(list), do: {:each, Enum.map(list, &at(&1, path))}
  defp at(_value, _path), do: nil

  defp found?({:each, values}, wanted), do: Enum.any?(values, &found?(&1, wanted))

  defp found?(list, wanted) when is_list(list),
    do: if(wanted, do: Enum.any?(list, &found?(&1, wanted)), else: list != [])

  defp found?(value, nil), do: value not in [nil, false, ""]
  defp found?(value, wanted), do: value != nil and to_text(value) == wanted
end
