defmodule HalC2.Test.FlowClusterHelper do
  @moduledoc false

  alias HalC2.{Flows, Patch, StreamState, Streams}
  alias HalC2.Flows.{Coordinator, GitHubPoll, Live}
  alias HalC2.Flows.Nodes.Lock

  @doc """
  Spawns a process on this node that holds `key` until it receives `:release`.
  Sends `{:held, tag, pid}` to `parent` once acquired, or `{:failed, tag, reason}`.
  """
  def spawn_holder(key, parent, tag) do
    spawn(fn ->
      case Lock.hold(key) do
        :ok ->
          send(parent, {:held, tag, self()})

          receive do
            :release -> :ok
          end

        other ->
          send(parent, {:failed, tag, other})
      end
    end)
  end

  @doc """
  Spawns a process on this node that acquires `key`, reporting `{:waiting, tag, pid}`
  if it has to wait and `{:acquired, tag, pid, result}` once `Lock.hold/2` returns.
  Once acquired, holds the lock until receiving `:release`.
  """
  def spawn_waiter(key, parent, tag) do
    spawn(fn ->
      result = Lock.hold(key, fn -> send(parent, {:waiting, tag, self()}) end, 50)
      send(parent, {:acquired, tag, self(), result})

      if result == :ok do
        receive do
          :release -> :ok
        end
      end
    end)
  end

  @doc """
  Spawns a process that acquires `first_key`, notifies `parent` with `{:ready, tag, pid}`,
  waits for `:acquire_second`, then attempts `Lock.hold(second_key)` and sends
  `{:second_result, tag, pid, result}` to `parent`. Keeps running until `:release`.
  """
  def spawn_two_lock_worker(first_key, second_key, parent, tag) do
    spawn(fn ->
      :ok = Lock.hold(first_key)
      send(parent, {:ready, tag, self()})

      receive do
        :acquire_second -> :ok
      end

      result = Lock.hold(second_key, fn -> send(parent, {:waiting, tag, self()}) end, 50)
      send(parent, {:second_result, tag, self(), result})

      receive do
        :release -> :ok
      end
    end)
  end

  @doc "Runs `count` concurrent `Coordinator.claim/2` calls for `key` on this node."
  def race_claims(key, count) do
    1..count
    |> Task.async_stream(
      fn i -> Coordinator.claim(key, %{node: node(), worker: i}) end,
      max_concurrency: count,
      timeout: 15_000
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  @doc "Installs a fake GitHub API and fixed clock on this node reporting asks to `notify`."
  def install_fake_github(notify, joined_unix, issues_by_repo, opts \\ []) do
    events_by_issue = Keyword.get(opts, :events_by_issue, %{})
    issues_by_number = Keyword.get(opts, :issues_by_number, %{})
    use_etag = Keyword.get(opts, :etag, false)
    error = Keyword.get(opts, :error)

    Application.put_env(:hal_c2, :flow_github_clock, fn -> DateTime.from_unix!(joined_unix) end)

    Application.put_env(:hal_c2, :flow_github_api, fn repo, endpoint, etag ->
      send(notify, {:github_poll, node(), repo["key"], endpoint})

      cond do
        error != nil ->
          {:error, error}

        String.contains?(endpoint, "/issues/comments?") ->
          {:ok, []}

        String.contains?(endpoint, "/events?") ->
          fake_issue_events(events_by_issue, repo["key"], endpoint)

        String.contains?(endpoint, "/issues?") ->
          fake_issues_list(issues_by_repo, repo["key"], etag, use_etag)

        Regex.match?(~r{/issues/\d+$}, endpoint) ->
          fake_single_issue(issues_by_number, repo["key"], endpoint)

        true ->
          {:ok, []}
      end
    end)

    :ok
  end

  defp fake_issue_events(events_by_issue, repo_key, endpoint) do
    case Regex.run(~r{/issues/(\d+)/events}, endpoint) do
      [_, number_str] ->
        number = String.to_integer(number_str)

        value =
          if is_pid(events_by_issue) do
            Agent.get(events_by_issue, &Map.get(&1, {repo_key, number}, []))
          else
            Map.get(events_by_issue, {repo_key, number}, [])
          end

        case value do
          {:error, _} = err -> err
          list -> {:ok, list}
        end

      _ ->
        {:ok, []}
    end
  end

  defp fake_issues_list(issues_by_repo, repo_key, etag, use_etag) do
    issues =
      if is_pid(issues_by_repo) do
        Agent.get(issues_by_repo, &Map.get(&1, repo_key, []))
      else
        Map.get(issues_by_repo, repo_key, [])
      end

    if use_etag do
      tag = "\"#{:erlang.phash2(issues)}\""
      if etag == tag, do: :not_modified, else: {:ok, issues, tag}
    else
      {:ok, issues}
    end
  end

  defp fake_single_issue(issues_by_number, repo_key, endpoint) do
    [_, number_str] = Regex.run(~r{/issues/(\d+)$}, endpoint)
    number = String.to_integer(number_str)

    case Map.get(issues_by_number, {repo_key, number}) do
      nil -> {:error, "404 Not Found"}
      issue -> {:ok, issue}
    end
  end

  @doc "Creates and enables a flow with a GitHub trigger watching `repo` (e.g. `acme/widgets`)."
  def arm_github_flow(name, repo, events \\ ["opened"], opts \\ []) do
    {:ok, %{"id" => flow_id}} = Flows.create(name)

    config =
      case Keyword.get(opts, :every_minutes) do
        nil -> %{"repository" => repo, "events" => events}
        mins -> %{"repository" => repo, "events" => events, "everyMinutes" => mins}
      end

    {:ok, trig} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.github",
        "position" => %{"x" => 0, "y" => 0},
        "config" => config
      })

    {:ok, writer} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "state.write",
        "position" => %{"x" => 300, "y" => 0}
      })

    {:ok, _edge} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trig["id"], "port" => "text"},
        "to" => %{"nodeId" => writer["id"], "port" => "value"}
      })

    {:ok, _enabled} = Flows.set_enabled(flow_id, true)
    flow_id
  end

  @doc """
  Creates and enables a flow with explicit `flow_id` and `node_id` so two MCs can
  hold the exact same flow identity (as with shipped/synced flows).
  """
  def arm_shared_github_flow(flow_id, node_id, name, repo, events \\ ["opened"]) do
    {:ok, _} = Flows.create(name, flow_id)
    writer_id = "#{node_id}-writer"

    trig = %{
      "id" => node_id,
      "flowId" => flow_id,
      "type" => "trigger.github",
      "label" => nil,
      "config" => %{"repository" => repo, "events" => events, "everyMinutes" => 1},
      "position" => %{"x" => 0, "y" => 0},
      "collapsed" => false,
      "origin" => "user",
      "overrides" => [],
      "hidden" => false
    }

    writer = %{
      "id" => writer_id,
      "flowId" => flow_id,
      "type" => "state.write",
      "label" => nil,
      "config" => %{"key" => "shared"},
      "position" => %{"x" => 300, "y" => 0},
      "collapsed" => false,
      "origin" => "user",
      "overrides" => [],
      "hidden" => false
    }

    {:ok, :ok} =
      Flows.transact(flow_id, fn _state ->
        {[
           {"flowNode", node_id, Patch.diff(nil, trig)},
           {"flowNode", writer_id, Patch.diff(nil, writer)}
         ], {:ok, :ok}}
      end)

    {:ok, _edge} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => node_id, "port" => "text"},
        "to" => %{"nodeId" => writer_id, "port" => "value"}
      })

    {:ok, _enabled} = Flows.set_enabled(flow_id, true)
    flow_id
  end

  @doc """
  Creates and enables a flow with explicit `flow_id` and `trigger.schedule` `node_id`
  wired to `state.write`.
  """
  def arm_schedule_flow(flow_id, node_id, name) do
    {:ok, _} = Flows.create(name, flow_id)
    writer_id = "#{node_id}-writer"

    trig = %{
      "id" => node_id,
      "flowId" => flow_id,
      "type" => "trigger.schedule",
      "label" => nil,
      "config" => %{
        "schedule" => %{"type" => "fixed_time", "timeOfDay" => "09:00", "weekdays" => []}
      },
      "position" => %{"x" => 0, "y" => 0},
      "collapsed" => false,
      "origin" => "user",
      "overrides" => [],
      "hidden" => false
    }

    writer = %{
      "id" => writer_id,
      "flowId" => flow_id,
      "type" => "state.write",
      "label" => nil,
      "config" => %{"key" => "scheduled"},
      "position" => %{"x" => 300, "y" => 0},
      "collapsed" => false,
      "origin" => "user",
      "overrides" => [],
      "hidden" => false
    }

    {:ok, :ok} =
      Flows.transact(flow_id, fn _state ->
        {[
           {"flowNode", node_id, Patch.diff(nil, trig)},
           {"flowNode", writer_id, Patch.diff(nil, writer)}
         ], {:ok, :ok}}
      end)

    {:ok, _edge} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => node_id, "port" => "event"},
        "to" => %{"nodeId" => writer_id, "port" => "value"}
      })

    {:ok, _enabled} = Flows.set_enabled(flow_id, true)
    flow_id
  end

  @doc "Calls `Flows.scheduled(task, fire_key)` on this node."
  def fire_scheduled(task, fire_key), do: Flows.scheduled(task, fire_key)

  @doc "Returns `Flows.get(flow_id)[\"triggerError\"]` on this node."
  def flow_trigger_error(flow_id), do: Flows.get(flow_id)["triggerError"]

  @doc "Creates and enables a flow with a manual trigger feeding a lock node on `key`."
  def create_lock_flow(name, key) do
    {:ok, %{"id" => flow_id}} = Flows.create(name)

    {:ok, trig} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.manual",
        "position" => %{"x" => 0, "y" => 0}
      })

    {:ok, lock} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "lock",
        "position" => %{"x" => 300, "y" => 0},
        "config" => %{"key" => key}
      })

    {:ok, _edge} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trig["id"], "port" => "event"},
        "to" => %{"nodeId" => lock["id"], "port" => "value"}
      })

    {:ok, _enabled} = Flows.set_enabled(flow_id, true)
    {flow_id, trig["id"], lock["id"]}
  end

  @doc "Starts a manual run on `{flow_id, trigger_id}` and returns its run id."
  def start_manual_run(flow_id, trigger_id) do
    {:ok, %{"runId" => run_id}} =
      Flows.run_now(%{"flowId" => flow_id, "nodeId" => trigger_id, "inputs" => %{}})

    run_id
  end

  @doc "Lists flowRun entities for `flow_id`."
  def runs(flow_id) do
    StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")
  end

  @doc "Reads a single flowRun entity."
  def get_run(flow_id, run_id) do
    Streams.get(Flows.stream_id(flow_id), "flowRun", run_id)
  end

  @doc "Returns `GitHubPoll.leader(repo_key)` on this node."
  def github_leader(repo_key), do: GitHubPoll.leader(repo_key)

  @doc "Triggers `GitHubPoll.poll_now/0` on this node."
  def github_poll_now, do: GitHubPoll.poll_now()

  @doc "Returns `Live.armed(:github)` on this node."
  def armed_github, do: Live.armed(:github)

  @doc "Returns the first `trigger.github` node id for `flow_id`."
  def github_trigger_node(flow_id) do
    Flows.graph(Streams.state(Flows.stream_id(flow_id))).nodes
    |> Map.values()
    |> Enum.find(&(&1["type"] == "trigger.github"))
    |> Map.fetch!("id")
  end

  @doc "Suspends `flow_id`'s Live, starts an async node edit waiting on `:rearm`, and holds until resumed."
  def hold_rearm(flow_id, node_id, config, parent) do
    spawn(fn ->
      [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
      :ok = :sys.suspend(live)
      :erlang.trace(live, true, [:receive])

      edit =
        Task.async(fn ->
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => node_id,
            "config" => config
          })
        end)

      receive do
        {:trace, ^live, :receive, {:"$gen_call", _, :rearm}} -> :ok
      after
        5_000 -> exit(:rearm_timeout)
      end

      :erlang.trace(live, false, [:receive])
      send(parent, {:rearm_held, self()})

      receive do
        {:resume, from} ->
          :ok = :sys.resume(live)
          {:ok, _} = Task.await(edit, 5_000)
          send(from, :rearm_resumed)
      after
        10_000 ->
          :sys.resume(live)
      end
    end)
  end

  @doc "Returns `GitHubPoll`'s in-memory watch cursor for `repo_key`."
  def github_watch(repo_key) do
    :sys.get_state(GitHubPoll).watches[repo_key]
  end

  @doc "Backdates `GitHubPoll`'s `polled[repo_key]` by `delta_ms` milliseconds."
  def backdate_github_polled(repo_key, delta_ms) do
    ts = System.monotonic_time(:millisecond) - delta_ms

    :sys.replace_state(GitHubPoll, fn state ->
      %{state | polled: Map.put(state.polled, repo_key, ts)}
    end)

    :ok
  end

  @doc "Sends `:tick` to `GitHubPoll` and waits until it has been processed."
  def github_tick do
    send(Process.whereis(GitHubPoll), :tick)
    _ = :sys.get_state(GitHubPoll)
    :ok
  end

  @doc "Disables `flow_id` on this node."
  def disable_flow(flow_id) do
    {:ok, _} = Flows.set_enabled(flow_id, false)
    :ok
  end

  @doc "Reads `HalC2.Flows.State.read(flow_id)` on this node."
  def flow_state(flow_id), do: HalC2.Flows.State.read(flow_id)
end
