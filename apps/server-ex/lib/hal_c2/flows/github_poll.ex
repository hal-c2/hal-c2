defmodule HalC2.Flows.GitHubPoll do
  @moduledoc """
  Watches GitHub for the flows whose `trigger.github` nodes are armed and
  starts them on what is new (`HalC2.Flows.GitHubEvents`).

  Each repository is one watch, looked at once per round however many flows
  watch it, on the shortest interval any of them asks for. When connected to
  cluster peers, deterministic leader election (`HalC2.Flows.Coordinator.leader/2`)
  over the MCs that have a repository armed picks one MC to poll it, and
  `:net_kernel.monitor_nodes(true)` re-evaluates leadership on peer join or
  disconnect so a surviving MC fails over immediately when a leader goes down. A
  look reads two feeds, the issues and pull requests and the comments, each
  sorted by when GitHub last changed a row, oldest first, from the feed's cursor.
  Opening an item, commenting on it and putting a label on it all change it, so
  when some node hears labels the look also asks each item it found changed for
  its issue events, where a label put on shows. Every ask goes through the one
  way the MC runs `gh` (`HalC2.GitHub.gh/3`), so it passes the rate-limit gate
  that keeps a tenth of the quota for what the user asks for. A feed's first ask
  carries the ETag of the last one when that one answered the whole feed: the ask
  stays the same while nothing changes, and a 304 costs no quota, so a quiet
  repository costs one 304 a feed. The MC's pull-request sync answers only the
  pull requests a thread is linked to, so nothing there can be reused.

  A feed's cursor (`at`) is the newest change it read. A look asks from
  `@overlap_s` before it, as GitHub can show a change a little after a newer
  one, and skips the rows read before as they were (`seen`, those in that
  window: an item's labels are part of how it was, so a label put on in the
  second it was read makes it new again). Each ask reads from a second before
  where it means to, as GitHub's `since` may leave out that second, and each
  next ask in a look starts from the last row's change time rather than a page
  number, so rows changed or deleted meanwhile move none past it. A page all
  changed in one second is followed by its next page, where a row deleted above
  moves one onto a page already read, so a look that paged through a second
  reads those pages again from the last to the first: a row still there can then
  only move onto a page it has yet to read (`pages/5`). A look reads at most
  `@max_pages` pages of rows it had not read, and asks at most `@event_pages`
  pages of issue events: the items whose events are still to read wait in the
  feed's `"pending"` with where to go on from (`labels/4`), first on the next
  look, while the cursor moves on. The items new in the newest second a look
  read have their events read once more by the next, as a label can come and go
  within that second without the item changing again. What a row holds is new
  when it happened at or after where the look reads from, or, after a look that
  did not reach the end, where that one read from (`from`): an old item changed
  again is not opened again, and nothing a feed has passed is told twice.

  Who listens is what `HalC2.Flows.Live` armed: each node with the moment it
  was armed, read from the registry after GitHub answered, so a node armed
  during a look is in it from its own moment. Every flow that is on but has no
  Live running (the flows starting, a Live that crashed or could not start) is
  started first. The cursor moves only once every node watching the repository,
  in a flow that is on and not held as it stands after the look, heard the look
  under an arm of the flow's current turning on and with its current settings
  (`all_heard?/2`): one armed again meanwhile, edited, not yet armed, or whose
  flow could not start hears it on a later look. A flow that cannot start says
  so, and the flows beside it hear at most `@max_pages` pages past the cursor
  until it starts or is turned off. A look whose events were not all taken (a
  Live that did not answer, a comment's item GitHub would not send) keeps the
  cursor too, and the next look delivers them again under the same receipt
  keys, so nothing starts twice. An item whose events GitHub would not send
  stays pending and the flows say why, while the cursor moves on. The watches are
  kept in the store's meta (`flow-github:<host>/<owner>/<name>`), so a restart
  resumes from the cursor, and a watch goes once no arm names its repository.

  A repository that cannot be read says why on every flow watching it
  (`triggerError` on its `flow` entity) until a look of it succeeds; a flow
  watching several shows the first that fails. While the github plugin is off
  (`HalC2.PullRequests.host_plugin_on?/1`) that is what the flow says instead
  of a `gh` run.

  In tests `:flow_github_api` in the app env stands in for GitHub: a fun of the
  repository (`%{"host", "owner", "name"}`), the REST endpoint asked and the
  ETag it is asked with (or nil), answering `{:ok, decoded JSON}`,
  `{:ok, decoded JSON, etag}`, `:not_modified` or `{:error, reason}`. `:flow_github_clock`
  is a fun answering the time now (a `DateTime`), `:flow_github_poll_ms` how
  often the poller wakes to look for a repository that is due, and
  `:flow_github_per_page` how many rows a page asks for (100), so a property
  can page through a few rows.
  """

  use GenServer

  require Logger

  alias HalC2.Flows
  alias HalC2.Flows.{Coordinator, GitHubEvents, Live, Nodes}
  alias HalC2.{PullRequests, Store, Streams}

  @prefix "flow-github:"
  @feeds ["issues", "comments"]
  @max_pages 5
  @event_pages 20
  # GitHub can show a change a little after a newer one; a look asks from this
  # far behind its cursor, and `seen` drops the rows it read before.
  @overlap_s 600
  @peer_timeout_ms 5_000
  @unreadable "GitHub answered something HAL-C2 could not read."
  @not_found "GitHub has no such repository, or this machine's gh sign-in cannot see it."

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "The time a node armed now listens from (ISO 8601, to the second)."
  def now do
    clock = Application.get_env(:hal_c2, :flow_github_clock)
    time = if is_function(clock, 0), do: clock.(), else: DateTime.utc_now()
    time |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  @doc "Looks at every watched repository once now, due or not, and waits for it."
  def poll_now do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :poll_now, 120_000)
    end
  end

  @doc """
  The cluster node elected to poll `repo_key` right now, or `nil` when no
  connected MC has `repo_key` armed.
  """
  def leader(repo_key) when is_binary(repo_key) do
    local = if repo_key in armed_repositories(), do: [node()], else: []

    peers =
      peer_watches(%{repo_key => true})
      |> Map.get(repo_key, [])
      |> Enum.map(&elem(&1, 0))

    Coordinator.leader(repo_key, local ++ peers)
  end

  @doc false
  # Repository keys armed on this MC right now, read directly from `HalC2.Flows.Triggers`
  # so concurrent peer polls never deadlock on this GenServer.
  def armed_repositories do
    if Application.get_env(:hal_c2, :auto_actions, true) and
         Process.whereis(HalC2.Flows.Triggers) do
      watchers() |> Map.keys()
    else
      []
    end
  end

  @doc false
  # Per-repository watch summary on this MC, read directly from `HalC2.Flows.Triggers`
  # so concurrent peer polls never deadlock on this GenServer.
  def armed_watch_info do
    if Application.get_env(:hal_c2, :auto_actions, true) and
         Process.whereis(HalC2.Flows.Triggers) do
      Map.new(watchers(), fn {key, %{watching: watching} = found} ->
        floor =
          watching
          |> Enum.map(fn {_, _, _, {_, since, _}} -> GitHubEvents.unix(since) end)
          |> Enum.min()

        hears_labelled =
          Enum.any?(watching, fn {_, _, config, _} ->
            Nodes.GitHub.hears_kind?(config, "labelled")
          end)

        hears_comments =
          Enum.any?(watching, fn {_, _, config, _} ->
            Nodes.GitHub.hears_kind?(config, "commented")
          end)

        hears_pushed =
          Enum.any?(watching, fn {_, _, config, _} ->
            Nodes.GitHub.hears_kind?(config, "pushed")
          end)

        {key,
         %{
           floor: floor,
           every_ms: interval(found),
           hears_labelled: hears_labelled,
           hears_comments: hears_comments,
           hears_pushed: hears_pushed
         }}
      end)
    else
      %{}
    end
  end

  @doc false
  # Delivers events polled by a repository's elected leader to matching flows armed on
  # this MC. Shared-identity flows deduplicate via `Coordinator.claim/2`; distinct
  # flows on this MC fire without extra GitHub API calls.
  def deliver_peer_events(%{"key" => key} = repo, events) when is_list(events) do
    if Application.get_env(:hal_c2, :auto_actions, true) and
         Process.whereis(HalC2.Flows.Triggers) do
      failed = wake()
      listeners = (watchers()[key] || %{watching: []}).watching

      case deliver_to_peer_listeners(repo, listeners, events) do
        :ok -> confirm_peer_heard(key, listeners, failed)
        other -> other
      end
    else
      :ok
    end
  end

  defp deliver_to_peer_listeners(repo, listeners, events) do
    Enum.reduce_while(events, :ok, fn event, :ok ->
      hearing =
        for {_, _, config, {_, since, _}} = entry <- listeners,
            GitHubEvents.heard_since?(event, since),
            Nodes.GitHub.hears_kind?(config, event["kind"]),
            do: entry

      case fire_all(repo, event, hearing) do
        :ok -> {:cont, :ok}
        failed -> {:halt, failed}
      end
    end)
  end

  defp confirm_peer_heard(key, listeners, failed) do
    cond do
      all_heard?(key, listeners) -> :ok
      message = wake_error_for_repo(key, failed) -> {:error, message}
      true -> :rearmed
    end
  end

  defp wake_error_for_repo(_key, failed) when map_size(failed) == 0, do: nil

  defp wake_error_for_repo(key, failed) do
    Enum.find_value(Flows.list(), fn flow ->
      if flow["enabled"] == true and flow["held"] == nil and
           Map.has_key?(failed, flow["id"]) and flow_watches_repo?(flow["id"], key) do
        failed[flow["id"]]
      end
    end)
  end

  defp flow_watches_repo?(flow_id, key) do
    Flows.graph(Streams.state(Flows.stream_id(flow_id))).nodes
    |> Map.values()
    |> Enum.any?(fn node ->
      node["type"] == "trigger.github" and
        Nodes.GitHub.repository(node["config"] || %{})["key"] == key
    end)
  end

  @doc false
  # Applies a watch cursor replicated from a repository's elected leader so failover
  # resumes from the leader's position without replaying already-processed events.
  def sync_watch(key, %{} = watch) when is_binary(key) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:sync_watch, key, watch})
    end
  end

  # --- server -------------------------------------------------------------------------

  @impl true
  def init(:ok) do
    :ok = :net_kernel.monitor_nodes(true)

    watches =
      for {meta, text} <- Store.metas(Store.path(), @prefix),
          {:ok, %{} = watch} <- [JSON.decode(text)],
          into: %{},
          do: {String.replace_prefix(meta, @prefix, ""), watch}

    # A first look soon, so a flow just turned on hears what follows from the
    # start rather than a whole wake later. An app env that sets the wake
    # (tests stilling the clock) sets this one too.
    first = Application.get_env(:hal_c2, :flow_github_poll_ms, 1_000)
    Process.send_after(self(), :tick, first)
    {:ok, %{watches: watches, polled: %{}, etags: %{}, errors: %{}, leading: MapSet.new()}}
  end

  @impl true
  def code_change(_old, state, _extra) do
    unless Map.has_key?(state, :leading), do: :ok = :net_kernel.monitor_nodes(true)
    {:ok, Map.put_new(state, :leading, MapSet.new())}
  end

  @impl true
  def handle_call(:poll_now, _from, state) do
    {:reply, :ok, poll(state, fn _key, _every_ms -> true end)}
  end

  @impl true
  def handle_cast({:sync_watch, key, %{} = watch}, state) do
    if Map.has_key?(watchers(), key) and watch_not_older?(state.watches[key], watch) do
      if state.watches[key] != watch do
        Store.put_meta(@prefix <> key, JSON.encode!(watch))
      end

      errors = Map.delete(state.errors, key)

      next = %{
        state
        | watches: Map.put(state.watches, key, watch),
          etags: Map.delete(state.etags, key),
          leading: MapSet.delete(state.leading, key),
          errors: errors
      }

      {:noreply, if(errors != state.errors, do: show(next, %{}), else: next)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, Application.get_env(:hal_c2, :flow_github_poll_ms, 60_000))
    now = System.monotonic_time(:millisecond)

    # An MC started with `HAL_C2_MC_NO_AUTO_ACTIONS` (a scratch copy of real data)
    # looks only when asked (`poll_now/0`), so nothing it reads starts an agent.
    if Application.get_env(:hal_c2, :auto_actions, true),
      do:
        {:noreply,
         poll(state, fn key, every_ms ->
           state.polled[key] == nil or now - state.polled[key] >= every_ms
         end)},
      else: {:noreply, state}
  end

  def handle_info({:nodedown, _node}, state) do
    if Application.get_env(:hal_c2, :auto_actions, true) do
      # Fail over immediately for any repository this MC newly leads without
      # re-polling repositories it was already leading.
      {:noreply, poll(state, fn key, _every_ms -> not MapSet.member?(state.leading, key) end)}
    else
      {:noreply, refresh_leadership(state)}
    end
  end

  def handle_info({:nodeup, _node}, state) do
    {:noreply, refresh_leadership(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The armed GitHub triggers by the repository they watch:
  # `%{key => %{repo:, watching: [{flow_id, node_id, config, arm}]}}`.
  defp watchers do
    Enum.reduce(Live.armed(:github), %{}, fn {_flow, _node, config, _arm} = entry, acc ->
      case Nodes.GitHub.repository(config) do
        nil ->
          acc

        repo ->
          Map.update(acc, repo["key"], %{repo: repo, watching: [entry]}, fn found ->
            %{found | watching: found.watching ++ [entry]}
          end)
      end
    end)
  end

  defp interval(found) do
    found.watching
    |> Enum.map(fn {_, _, config, _} -> Nodes.GitHub.every_ms(config) end)
    |> Enum.min()
  end

  defp poll(state, due?),
    do: HalC2.CommandTurns.background(fn -> poll_watched(state, due?) end)

  defp poll_watched(state, due?) do
    state = forget_unarmed(state)
    failed = wake()
    watching = watchers()
    peers_by_repo = peer_watches(watching)

    {state, leading} =
      Enum.reduce(watching, {state, MapSet.new()}, fn {key, found}, {state, leading} ->
        repo_peers = Map.get(peers_by_repo, key, [])
        candidates = [node() | Enum.map(repo_peers, &elem(&1, 0))]

        if Coordinator.leader?(key, candidates) do
          {state, polled?} = poll_repo(state, key, found, repo_peers, due?)

          leading =
            if polled? or MapSet.member?(state.leading, key),
              do: MapSet.put(leading, key),
              else: leading

          {state, leading}
        else
          {%{state | errors: Map.delete(state.errors, key)}, leading}
        end
      end)

    show(%{state | leading: leading}, failed)
  end

  defp poll_repo(state, key, found, repo_peers, due?) do
    peer_every_ms =
      for {_peer, %{every_ms: ms}} <- repo_peers, is_integer(ms) and ms > 0, do: ms

    effective_every_ms = Enum.min([interval(found) | peer_every_ms])

    if due?.(key, effective_every_ms) do
      polled = Map.put(state.polled, key, System.monotonic_time(:millisecond))
      {look(%{state | polled: polled}, key, found, repo_peers), true}
    else
      {state, false}
    end
  end

  defp refresh_leadership(state) do
    watching = watchers()
    peers_by_repo = peer_watches(watching)

    {leading, errors} =
      Enum.reduce(watching, {state.leading, state.errors}, fn {key, _found}, {leading, errors} ->
        candidates = [node() | Enum.map(Map.get(peers_by_repo, key, []), &elem(&1, 0))]

        if Coordinator.leader?(key, candidates) do
          {leading, errors}
        else
          {MapSet.delete(leading, key), Map.delete(errors, key)}
        end
      end)

    next = %{state | leading: leading, errors: errors}
    if errors != state.errors, do: show(next, %{}), else: next
  end

  # Connected peers that have each repository armed, keyed by repository key,
  # carrying each peer's earliest arm floor and event-kind interest.
  # Standalone MCs (`Node.list() == []`) or MCs with no armed GitHub triggers
  # skip all cluster traffic.
  defp peer_watches(watching) when map_size(watching) == 0, do: %{}

  defp peer_watches(_watching) do
    case Node.list() do
      [] ->
        %{}

      peers ->
        results = :erpc.multicall(peers, __MODULE__, :armed_watch_info, [], @peer_timeout_ms)

        Enum.zip(peers, results)
        |> Enum.reduce(%{}, &collect_peer_watch/2)
    end
  end

  defp collect_peer_watch({peer, {:ok, %{} = info}}, acc) do
    Enum.reduce(info, acc, fn {key, meta}, inner ->
      Map.update(inner, key, [{peer, meta}], &[{peer, meta} | &1])
    end)
  end

  defp collect_peer_watch({peer, {:error, {:exception, :undef, _}}}, acc) do
    case :erpc.call(peer, __MODULE__, :armed_repositories, [], @peer_timeout_ms) do
      keys when is_list(keys) ->
        Enum.reduce(keys, acc, fn key, inner ->
          Map.update(inner, key, [{peer, %{}}], &[{peer, %{}} | &1])
        end)

      _ ->
        acc
    end
  catch
    _, _ -> acc
  end

  defp collect_peer_watch(_other, acc), do: acc

  defp watch_not_older?(nil, _incoming), do: true

  defp watch_not_older?(current, incoming) do
    Enum.all?(@feeds, fn feed ->
      (get_in(incoming, [feed, "at"]) || 0) >= (get_in(current, [feed, "at"]) || 0)
    end)
  end

  # A watch whose repository no arm names any more goes, with its cursor and
  # ETags: whoever watches it next starts from when they were armed.
  defp forget_unarmed(state) do
    named = MapSet.new(arms(), fn {_flow, _node, key, _id} -> key end)
    gone = state.watches |> Map.keys() |> Enum.reject(&MapSet.member?(named, &1))
    Enum.each(gone, &Store.delete_meta(@prefix <> &1))

    %{
      state
      | watches: Map.drop(state.watches, gone),
        etags: Map.drop(state.etags, gone),
        polled: Map.drop(state.polled, gone),
        errors: Map.drop(state.errors, gone),
        leading: MapSet.difference(state.leading, MapSet.new(gone))
    }
  end

  # The arm records (`HalC2.Flows.Live`) of the flows that are on:
  # `{flowId, nodeId, repositoryKey, record}`. An off flow's record left by a Live that
  # could not drop it holds back nothing; its flow's next Live drops it.
  defp arms do
    for flow <- Flows.list(),
        flow["enabled"] == true,
        flow_id = flow["id"],
        prefix = Live.arm_prefix(flow_id),
        {meta, text} <- Store.metas(Store.path(), prefix),
        node_id = String.replace_prefix(meta, prefix, ""),
        node_id != "",
        {:ok, %{"key" => key} = arm} <- [JSON.decode(text)],
        do: {flow_id, node_id, key, arm}
  end

  # Every flow that is on with no Live (the flows still starting, a Live that crashed
  # or could not start) is started: it arms its triggers, the GitHub ones from their
  # records' moment. Answers why each that could not start did not, by flow id;
  # every round tries again.
  defp wake do
    for flow <- Flows.list(),
        flow["enabled"] == true,
        not Live.running?(flow["id"]),
        reduce: %{} do
      failed ->
        try do
          Live.ensure(flow["id"])
          failed
        catch
          :exit, {:not_started, message} -> Map.put(failed, flow["id"], message)
          :exit, _ -> failed
        end
    end
  end

  # Whether every node watching `key` in a flow that is on and not held, as the flow
  # and its graph stand now, heard the look: through an arm record of the flow's
  # current turning on, under that record's arm and the node's settings now. A node
  # not yet armed, armed again, edited, or whose flow could not start hears it on a
  # later look, so the cursor waits for it.
  defp all_heard?(key, listeners) do
    heard =
      MapSet.new(listeners, fn {flow, node, config, {_, _, id}} -> {flow, node, id, config} end)

    records = Map.new(arms(), fn {flow, node, _key, record} -> {{flow, node}, record} end)

    for flow <- Flows.list(),
        flow["enabled"] == true and flow["held"] == nil,
        node <- Map.values(Flows.graph(Streams.state(Flows.stream_id(flow["id"]))).nodes),
        node["type"] == "trigger.github",
        config = node["config"] || %{},
        Nodes.GitHub.repository(config)["key"] == key,
        reduce: true do
      ok ->
        record = records[{flow["id"], node["id"]}] || %{}

        ok and record["enabledId"] == flow["enabledId"] and
          {flow["id"], node["id"], record["id"], config} in heard
    end
  end

  # Each flow that is on shows why it could not start, or else the first error
  # among the repositories it watches, or none. What a flow shows is read from the
  # flow, as turning it on or off sets or clears it behind the poller's back.
  defp show(state, failed) do
    errors =
      for {flow_id, _, key, _} <- Enum.sort_by(arms(), &elem(&1, 2)),
          state.errors[key] != nil,
          reduce: %{},
          do: (acc -> Map.put_new(acc, flow_id, state.errors[key]))

    for flow <- Flows.list(),
        flow["enabled"] == true,
        wanted <- [failed[flow["id"]] || errors[flow["id"]]],
        flow["triggerError"] != wanted,
        do: Flows.set_trigger_error(flow["id"], wanted)

    state
  end

  defp look(state, key, %{repo: repo, watching: watching}, repo_peers) do
    local_floors = Enum.map(watching, fn {_, _, _, {_, since, _}} -> GitHubEvents.unix(since) end)
    peer_floors = for {_peer, %{floor: f}} <- repo_peers, is_integer(f), do: f
    floor = Enum.min(local_floors ++ peer_floors)
    peer_nodes = Enum.map(repo_peers, &elem(&1, 0))
    peer_hears_labelled? = Enum.any?(repo_peers, fn {_p, m} -> m[:hears_labelled] == true end)
    peer_hears_comments? = Enum.any?(repo_peers, fn {_p, m} -> m[:hears_comments] == true end)
    peer_hears_pushed? = Enum.any?(repo_peers, fn {_p, m} -> m[:hears_pushed] == true end)

    repository = repo["owner"] <> "/" <> repo["name"]

    with :on <- plugin(),
         {:ok, read} <- read(repo, state.watches[key] || %{}, floor, state.etags[key]),
         # Who listens now, not when the look began: a node armed while GitHub
         # answered hears from its own moment, and one disarmed hears nothing.
         listeners = (watchers()[key] || %{watching: []}).watching,
         {labels, issues, missed} =
           labels(repo, repository, listeners, read["issues"], peer_hears_labelled?),
         {pushes, issues, push_missed} =
           pushes(repo, repository, listeners, issues, peer_hears_pushed?),
         missed = missed || push_missed,
         read = %{read | "issues" => issues},
         comments = read["comments"],
         events =
           GitHubEvents.derive(
             for(row <- issues.opened, do: item(row, repository)),
             for(
               row <- comments.new,
               made(row) >= comments.low,
               do: GitHubEvents.comment(row, repository)
             ),
             labels,
             Enum.map(issues.rows, &item(&1, repository)),
             pushes
           ),
         {:ok, enriched_events} <-
           deliver(repo, listeners, events, peer_hears_comments?, peer_hears_labelled?) do
      {synced_peers, peer_failed?} = fan_out_events(peer_nodes, repo, enriched_events)

      errors =
        if missed, do: Map.put(state.errors, key, missed), else: Map.delete(state.errors, key)

      state = %{state | errors: errors}

      if not peer_failed? and all_heard?(key, listeners) do
        watch = Map.new(@feeds, &{&1, read[&1].next})
        etags = Map.new(@feeds, &{&1, read[&1].tag})
        if state.watches[key] != watch, do: Store.put_meta(@prefix <> key, JSON.encode!(watch))
        replicate_watch(synced_peers, key, watch)

        %{
          state
          | watches: Map.put(state.watches, key, watch),
            etags: Map.put(state.etags, key, etags)
        }
      else
        state
      end
    else
      # A node armed again while it was read: the next look reads for it anew.
      :rearmed -> state
      {:error, message} -> %{state | errors: Map.put(state.errors, key, message)}
    end
  end

  defp fan_out_events([], _repo, _events), do: {[], false}
  defp fan_out_events(peers, _repo, []), do: {peers, false}

  defp fan_out_events(peers, repo, events) do
    results =
      :erpc.multicall(peers, __MODULE__, :deliver_peer_events, [repo, events], @peer_timeout_ms)

    reduce_fan_out_results(peers, results, repo["key"])
  end

  @doc false
  def reduce_fan_out_results(peers, results, repo_key) do
    {synced, failed?} =
      Enum.zip(peers, results)
      |> Enum.reduce({[], false}, fn
        {peer, {:ok, :ok}}, {synced, failed?} ->
          {[peer | synced], failed?}

        {_peer, {:error, {:erpc, :noconnection}}}, acc ->
          acc

        {_peer, {:error, {:exception, :undef, _}}}, acc ->
          acc

        {peer, other}, {synced, _failed?} ->
          Logger.warning(
            "Failed to fan out GitHub events for #{repo_key} to #{peer}: #{inspect(other)}"
          )

          {synced, true}
      end)

    {Enum.reverse(synced), failed?}
  end

  defp replicate_watch([], _key, _watch), do: :ok

  defp replicate_watch(peers, key, watch) do
    results = :erpc.multicall(peers, __MODULE__, :sync_watch, [key, watch], @peer_timeout_ms)

    Enum.zip(peers, results)
    |> Enum.each(fn
      {_peer, {:ok, :ok}} ->
        :ok

      {_peer, {:error, {:erpc, :noconnection}}} ->
        :ok

      {peer, other} ->
        Logger.warning(
          "Failed to replicate GitHub watch cursor for #{key} to #{peer}: #{inspect(other)}"
        )
    end)

    :ok
  end

  defp item(row, repository), do: GitHubEvents.item(row, repository)
  defp made(row), do: GitHubEvents.unix(row["created_at"]) || 0

  @doc """
  Before when each watched or armed repository's feeds can deliver nothing again, in
  unix seconds by repository key and feed (`%{"issues" => t, "comments" => t}`): nil
  for an armed one whose feeds have no cursor yet. A GitHub receipt written before its
  feed's time is of an event no later look delivers again, so it may go
  (`HalC2.Flows.Live`); one after it is still needed, however old, while looks keep
  failing on the same events or have not reached them.
  """
  def checked do
    watched =
      for {meta, text} <- Store.metas(Store.path(), @prefix),
          {:ok, %{} = watch} <- [JSON.decode(text)],
          into: %{},
          do: {String.replace_prefix(meta, @prefix, ""), Map.new(@feeds, &{&1, past(watch[&1])})}

    Enum.reduce(arms(), watched, fn {_, _, key, _}, acc -> Map.put_new(acc, key, nil) end)
  end

  # Where the feed's next look takes events from, its pending items' floors
  # included, less `@overlap_s` again for GitHub's clock and the MC's to differ.
  defp past(%{"at" => at} = feed) when is_integer(at) do
    from = if is_integer(feed["from"]), do: feed["from"], else: at - @overlap_s

    floors =
      for([_, _, floor] <- feed["pending"] || [], do: floor) ++
        for([_, floor] <- feed["pushPending"] || [], do: floor)

    Enum.min([from | floors]) - @overlap_s
  end

  defp past(_feed), do: nil

  # Each event to each node armed before it whose settings hear it, until one is
  # not taken. A comment's item GitHub did not send with the look is asked for on
  # its own, once, and only when some node would hear the comment.
  defp deliver(repo, listeners, events, peer_hears_comments?, peer_hears_labelled?) do
    Enum.reduce_while(events, {:ok, %{}, []}, fn event, {:ok, items, enriched} ->
      hearing =
        for {_, _, config, {_, since, _}} = entry <- listeners,
            GitHubEvents.heard_since?(event, since),
            Nodes.GitHub.hears_kind?(config, event["kind"]),
            do: entry

      enrich? =
        hearing != [] or
          (peer_hears_comments? and event["kind"] == "commented") or
          (peer_hears_labelled? and event["kind"] == "labelled")

      with {:ok, event, items} <- whole(repo, event, enrich?, items),
           :ok <- fire_all(repo, event, hearing) do
        {:cont, {:ok, items, [event | enriched]}}
      else
        failed -> {:halt, failed}
      end
    end)
    |> case do
      {:ok, _items, enriched} -> {:ok, Enum.reverse(enriched)}
      failed -> failed
    end
  end

  defp fire_all(repo, event, hearing) do
    Enum.reduce_while(hearing, :ok, fn {flow_id, node_id, config, arm}, :ok ->
      trigger = %{
        node_id: node_id,
        payload: event,
        key: Nodes.GitHub.key(node_id, repo, event),
        arm: arm,
        summary: Nodes.GitHub.text(event),
        coalesce: false
      }

      case Nodes.GitHub.hears?(config, event) && fire(flow_id, trigger) do
        failed when failed not in [false, :ok] -> {:halt, failed}
        _ -> {:cont, :ok}
      end
    end)
  end

  defp whole(_repo, event, false, items), do: {:ok, event, items}

  defp whole(_repo, %{"item" => %{"kind" => kind}} = event, _, items) when kind != nil,
    do: {:ok, event, items}

  defp whole(repo, %{"number" => number} = event, true, items) when is_integer(number) do
    found =
      case items do
        %{^number => item} ->
          {:ok, item}

        _ ->
          case api(repo, "repos/#{repo["owner"]}/#{repo["name"]}/issues/#{number}", nil) do
            {:ok, %{} = raw, _etag} -> {:ok, GitHubEvents.item(raw, event["repository"])}
            {:error, reason} -> {:error, reason}
            _other -> {:error, @unreadable}
          end
      end

    case found do
      {:ok, item} ->
        {:ok, GitHubEvents.with_item(event, item), Map.put(items, number, item)}

      {:error, reason} ->
        {:error,
         "Could not read ##{number} in #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}
    end
  end

  defp whole(_repo, event, _listeners, items), do: {:ok, event, items}

  # Taken: a run started, its receipt already there, or the flow refused it as
  # off or held. Not taken: its node was armed again, or the Live did not answer.
  # When cluster peers are connected, claim the event cluster-wide outside `Live`
  # so a transient leadership overlap cannot fire the same flow twice.
  defp fire(flow_id, trigger) do
    if Node.list() == [] do
      fire_live(flow_id, trigger, nil)
    else
      claim_key = "flow:#{flow_id}:#{trigger.key}"

      case Coordinator.claim(claim_key, %{flow_id: flow_id, node_id: trigger.node_id}) do
        :ok ->
          fire_live(flow_id, trigger, claim_key)

        {:error, {:already_claimed, _}} ->
          :ok

        {:error, reason} ->
          {:error,
           "Could not coordinate \"#{Flows.shown_summary(flow_id, trigger)}\" across cluster: #{inspect(reason)}"}
      end
    end
  end

  defp fire_live(flow_id, trigger, claim_key) do
    case Live.fire(flow_id, trigger) do
      {:ok, _run} ->
        :ok

      {:error, :rearmed} ->
        if claim_key, do: Coordinator.release(claim_key)
        :rearmed

      {:error, _off} ->
        if claim_key, do: Coordinator.release(claim_key)
        :ok
    end
  catch
    :exit, reason ->
      if claim_key, do: Coordinator.release(claim_key)

      {:error,
       "Could not start the flow for \"#{Flows.shown_summary(flow_id, trigger)}\": #{Live.exit_text(reason)}"}
  end

  # GitHub Enterprise as much as github.com is the github plugin's `gh`.
  defp plugin do
    if PullRequests.host_plugin_on?("github") do
      :on
    else
      {:error, "the GitHub plugin is turned off. Turn it on in Settings › Plugins."}
    end
  end

  # --- GitHub ---------------------------------------------------------------------------

  # Both feeds of one look: `{:ok, %{feed => read}}`, each read
  # `%{rows:, new:, opened:, low:, next:, tag:}`: every row read, one a change; those
  # no look read as they are; of those, the items opened at or after `low` that no
  # look read since they opened (one read again holds labels put on since, not
  # what it opened with); the time from which what they hold is new; the feed's
  # cursor once they are taken; and the ETag of its first ask.
  defp read(repo, watch, floor, etags) do
    Enum.reduce_while(@feeds, {:ok, %{}}, fn name, {:ok, read} ->
      case read_feed(repo, name, watch[name] || %{}, floor, (etags || %{})[name]) do
        {:ok, feed} ->
          {:cont, {:ok, Map.put(read, name, feed)}}

        {:error, reason} ->
          {:halt,
           {:error, "Could not read #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}}
      end
    end)
  end

  defp read_feed(repo, name, feed, floor, etag) do
    cursor = feed["at"] || floor
    start = cursor - @overlap_s
    seen = MapSet.new(feed["seen"] || [], &List.to_tuple/1)
    first = endpoint(repo, name, start - 1, 1)
    known = with {^first, tag} <- etag, do: tag, else: (_ -> nil)
    walk = %{repo: repo, name: name, seen: seen, known: known}
    low = feed["from"] || start
    feed = %{name: name, cursor: cursor, low: low, seen: seen, feed: feed}

    case pages(walk, start - 1, 1, @max_pages, {[], MapSet.new()}) do
      :not_modified ->
        {:ok, %{rows: [], new: [], opened: [], low: low, next: feed.feed, tag: etag, feed: feed}}

      {:ok, rows, whole?, tag} ->
        {:ok, settle(feed, rows, whole?, tag && {first, tag})}

      {:error, _} = error ->
        error
    end
  end

  # What a feed's rows, as read in order, come to (`read/4`).
  defp settle(feed, rows, whole?, tag) do
    %{name: name, cursor: cursor, low: low, seen: seen} = feed
    new = Enum.reject(rows, &MapSet.member?(seen, change(name, &1)))
    at = Enum.max([cursor | Enum.map(rows, &changed/1)])

    # The next look asks from a second before its window.
    kept =
      rows
      |> Enum.map(&change(name, &1))
      |> MapSet.new()
      |> MapSet.union(seen)
      |> Enum.filter(&(elem(&1, 1) >= at - @overlap_s - 1))
      |> Enum.sort()
      |> Enum.map(&Tuple.to_list/1)

    next = %{
      "at" => at,
      "seen" => kept,
      "from" => if(whole?, do: nil, else: low)
    }

    opened =
      for row <- new,
          made(row) >= low,
          not Enum.any?(seen, &(elem(&1, 0) == row["number"] and elem(&1, 1) >= made(row))),
          do: row

    %{rows: rows, new: new, opened: opened, low: low, next: next, tag: tag, feed: feed}
  end

  # The pages asked from `since` (unix, a second before what is wanted, as GitHub's
  # `since` may leave out that second): `{:ok, rows, read to the end?, etag}`,
  # the ETag only when the first page was the whole feed, or `:not_modified` when it
  # is the one read before. After a full page the next ask starts from its last
  # row's change, or with the page all changed in that second, asks the page after
  # it. A page holding only rows read before costs nothing of the `left` a look may
  # read, so a window full of them never keeps a feed from moving on.
  #
  # Paged by number, a second's rows move up a place when one above them goes
  # between asks, so one can move onto a page already read. Once a run of numbered
  # pages reaches past its second, its pages are read again from the last to the
  # first (`back/5`): rows only move up, so each still there is on the page read
  # next or one read later. A run cut short by `left` reads none again, as the
  # cursor stays at or behind its second and the next look reads it whole.
  defp pages(walk, since, page, left, {rows, taken}) do
    first? = rows == []

    case api(walk.repo, endpoint(walk.repo, walk.name, since, page), if(first?, do: walk.known)) do
      :not_modified when first? ->
        :not_modified

      {:ok, answer, tag} when is_list(answer) ->
        {rows, taken, fresh} = take(walk, answer, rows, taken)

        left =
          if Enum.any?(fresh, &(change(walk.name, &1) not in walk.seen)), do: left - 1, else: left

        whole? = length(answer) < per_page()
        last = answer |> List.last() |> changed()
        on? = not whole? and last - 1 <= since

        with {:ok, rows, taken} <- back(walk, since, if(on?, do: 0, else: page - 1), rows, taken) do
          cond do
            whole? -> {:ok, rows, true, if(first?, do: tag)}
            left == 0 -> {:ok, rows, false, nil}
            on? -> pages(walk, since, page + 1, left, {rows, taken})
            true -> pages(walk, last - 1, 1, left, {rows, taken})
          end
        end

      {:error, _} = error ->
        error

      _other ->
        {:error, @unreadable}
    end
  end

  # The pages from `since` again, `page` down to the first (`pages/5`).
  defp back(_walk, _since, page, rows, taken) when page < 1, do: {:ok, rows, taken}

  defp back(walk, since, page, rows, taken) do
    case api(walk.repo, endpoint(walk.repo, walk.name, since, page), nil) do
      {:ok, answer, _tag} when is_list(answer) ->
        {rows, taken, _fresh} = take(walk, answer, rows, taken)
        back(walk, since, page - 1, rows, taken)

      {:error, _} = error ->
        error

      _other ->
        {:error, @unreadable}
    end
  end

  # The rows of `answer` this look had not read yet, added to those it had.
  defp take(walk, answer, rows, taken) do
    fresh = Enum.reject(answer, &MapSet.member?(taken, change(walk.name, &1)))
    {rows ++ fresh, MapSet.union(taken, MapSet.new(fresh, &change(walk.name, &1))), fresh}
  end

  defp endpoint(repo, name, since, page) do
    feed = if name == "issues", do: "issues?state=all&", else: "issues/comments?"
    since = since |> DateTime.from_unix!() |> DateTime.to_iso8601() |> URI.encode_www_form()

    "repos/#{repo["owner"]}/#{repo["name"]}/#{feed}sort=updated&direction=asc" <>
      "&per_page=#{per_page()}&since=#{since}" <> if(page > 1, do: "&page=#{page}", else: "")
  end

  defp per_page, do: Application.get_env(:hal_c2, :flow_github_per_page, 100)

  # A row as read: an item with its labels, so one labelled in the second it was
  # read is read anew; a comment by its id.
  defp change("issues", row),
    do: {row["number"], changed(row), :erlang.phash2(Enum.sort(item(row, nil)["labels"]))}

  defp change(_feed, row), do: {row["id"], changed(row)}
  defp changed(row), do: GitHubEvents.unix(row["updated_at"]) || 0

  # The labels put on the items a look read anew, when some node hears labels:
  # `{labels, issues, the first item that could not be read or nil}`. GitHub lists an
  # item's issue events without a `since`, so each is read to its end, `@event_pages`
  # pages a look at most. What is left to read is the feed's `"pending"`, each
  # `[number, page, floor]`, the floor the time from which its labels are new: an item
  # read in part goes on from its page, one GitHub refused is tried again from where
  # it was, and one not reached waits, each first on the next look, while the cursor
  # moves on. A label put on and taken off in the second the look read its item
  # leaves the item as it was read, so the items new in the newest second a look read
  # are read once more by the next, for labels from that second.
  defp labels(repo, repository, listeners, issues, peer_hears_labelled?) do
    if peer_hears_labelled? or
         Enum.any?(listeners, fn {_, _, config, _} ->
           Nodes.GitHub.hears_kind?(config, "labelled")
         end) do
      pending = issues.feed.feed["pending"] || []
      waiting = MapSet.new(pending, &hd/1)
      new = issues.new |> Enum.map(& &1["number"]) |> Enum.uniq() |> Enum.reject(&(&1 in waiting))
      items = Map.new(Enum.reverse(issues.rows), &{&1["number"], item(&1, repository)})
      item = &(items[&1] || GitHubEvents.bare(repository, &1))
      todo = pending ++ for(n <- new, do: [n, 1, issues.low])
      {found, left, missed} = scan(repo, item, todo, @event_pages, {[], [], nil})

      top = issues.rows |> Enum.map(&changed/1) |> Enum.max(fn -> nil end)
      left_numbers = MapSet.new(left, &hd/1)

      again =
        for row <- issues.new,
            changed(row) == top,
            row["number"] not in left_numbers,
            uniq: true,
            do: [row["number"], 1, top]

      {found, put(issues, %{"pending" => left ++ again}), missed}
    else
      {[], %{issues | next: Map.delete(issues.next, "pending")}, nil}
    end
  end

  defp put(issues, fields), do: %{issues | next: Map.merge(issues.next, fields)}

  # Pull request head commits that moved since the last look, when some node here or
  # on a peer hears `pushed`: `{pushes, issues, first failure or nil}`. The heads of the
  # pull requests open when `pushed` came to be heard are read first (`baseline/4`),
  # so a later comment or label on one is not taken for a push: a pull request with
  # no head saved was opened since, and its first head is recorded without firing.
  # Only pull requests changed since the cursor (and any waiting retry in
  # `pushPending`) are read, bounded to `@event_pages` reads per look, the baseline's
  # pages included; a closed pull request drops its saved head.
  defp pushes(repo, repository, listeners, issues, peer_hears_pushed?) do
    if peer_hears_pushed? or
         Enum.any?(listeners, fn {_, _, config, _} ->
           Nodes.GitHub.hears_kind?(config, "pushed")
         end) do
      feed = issues.feed.feed
      pending = feed["pushPending"] || []
      waiting = MapSet.new(pending, &hd/1)
      by_number = Map.new(issues.rows, &{&1["number"], item(&1, repository)})

      new_prs =
        for row <- issues.new,
            is_map(row["pull_request"]),
            uniq: true,
            do: row["number"]

      todo = pending ++ for(n <- new_prs, n not in waiting, do: [n, issues.low])

      {heads, page, left, base_missed} =
        baseline(repo, feed["heads"], feed["headsPage"], @event_pages)

      {found, heads, kept, missed} =
        scan_pushes(repo, repository, by_number, todo, left, {[], heads, [], nil})

      next =
        issues.next
        |> Map.put("heads", heads)
        |> put_or_drop("headsPage", page, page == nil)
        |> put_or_drop("pushPending", kept, kept == [])

      {Enum.reverse(found), %{issues | next: next}, base_missed || missed}
    else
      {[], %{issues | next: Map.drop(issues.next, ["heads", "headsPage", "pushPending"])}, nil}
    end
  end

  # The saved heads once the open pull requests' are read in: `{heads, page or nil,
  # reads left, failure or nil}`. Read once, when no heads are saved, a page of open
  # pull requests a read; a baseline cut short by `left` or a read GitHub refused goes
  # on from its `page` on the next look.
  defp baseline(_repo, heads, nil, left) when is_map(heads), do: {heads, nil, left, nil}
  defp baseline(repo, heads, page, left), do: base_pages(repo, heads || %{}, page || 1, left)

  defp base_pages(_repo, heads, page, left) when left <= 0, do: {heads, page, left, nil}

  defp base_pages(repo, heads, page, left) do
    endpoint =
      "repos/#{repo["owner"]}/#{repo["name"]}/pulls?state=open&sort=created&direction=asc" <>
        "&per_page=#{per_page()}" <> if(page > 1, do: "&page=#{page}", else: "")

    case api(repo, endpoint, nil) do
      {:ok, pulls, _tag} when is_list(pulls) ->
        read =
          for %{"number" => number, "head" => %{"sha" => sha}} <- pulls,
              is_integer(number) and is_binary(sha) and sha != "",
              into: %{},
              do: {Integer.to_string(number), sha}

        # A head a look recorded while the baseline was cut short stays: one read
        # later in its place would swallow the push between the two.
        heads = Map.merge(read, heads)

        if length(pulls) < per_page(),
          do: {heads, nil, left - 1, nil},
          else: base_pages(repo, heads, page + 1, left - 1)

      other ->
        reason = with {:error, reason} <- other, do: reason, else: (_ -> @unreadable)

        {heads, page, left - 1,
         "Could not read the open pull requests of #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"}
    end
  end

  defp put_or_drop(map, key, _value, true), do: Map.delete(map, key)
  defp put_or_drop(map, key, value, false), do: Map.put(map, key, value)

  defp scan_pushes(
         _repo,
         _repository,
         _by_number,
         todo,
         left,
         {found, heads, kept, missed}
       )
       when todo == [] or left <= 0,
       do: {found, heads, kept ++ todo, missed}

  defp scan_pushes(
         repo,
         repository,
         by_number,
         [[number, _floor] = entry | rest],
         left,
         {found, heads, kept, missed}
       ) do
    key = Integer.to_string(number)

    case api(repo, "repos/#{repo["owner"]}/#{repo["name"]}/pulls/#{number}", nil) do
      {:ok, %{} = pr, _etag} ->
        sha = get_in(pr, ["head", "sha"])
        prev = heads[key]

        item =
          by_number[number] || GitHubEvents.item(Map.put(pr, "pull_request", %{}), repository)

        heads =
          cond do
            pr["state"] != "open" -> Map.delete(heads, key)
            is_binary(sha) and sha != "" -> Map.put(heads, key, sha)
            true -> heads
          end

        push =
          if pr["state"] == "open" and is_binary(prev) and is_binary(sha) and sha != "" and
               sha != prev do
            GitHubEvents.pushed(pr, item)
          end

        found = if push, do: [push | found], else: found

        scan_pushes(
          repo,
          repository,
          by_number,
          rest,
          left - 1,
          {found, heads, kept, missed}
        )

      {:error, reason} ->
        if reason == @not_found and
             match?({:ok, %{}, _}, api(repo, "repos/#{repo["owner"]}/#{repo["name"]}", nil)) do
          scan_pushes(
            repo,
            repository,
            by_number,
            rest,
            left - 2,
            {found, Map.delete(heads, key), kept, missed}
          )
        else
          missed =
            missed ||
              "Could not read pull request ##{number} in #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"

          scan_pushes(
            repo,
            repository,
            by_number,
            rest,
            left - 1,
            {found, heads, kept ++ [entry], missed}
          )
        end

      _other ->
        missed =
          missed ||
            "Could not read pull request ##{number} in #{repo["owner"]}/#{repo["name"]} on GitHub: #{@unreadable}"

        scan_pushes(
          repo,
          repository,
          by_number,
          rest,
          left - 1,
          {found, heads, kept ++ [entry], missed}
        )
    end
  end

  # The pending items' labels at or after each one's floor, until the pages run out:
  # `{labels, what is left, the first failure}` (`labels/4`). GitHub answers an item
  # gone and a repository this sign-in no longer sees alike, so an item it has no more
  # is dropped only once the repository answers.
  defp scan(_repo, _item, todo, left, {found, kept, missed}) when todo == [] or left <= 0,
    do: {found, kept ++ todo, missed}

  defp scan(repo, item, [[number, page, floor] = entry | rest], left, {found, kept, missed}) do
    case issue_events(repo, number, page, left) do
      {:ok, raw, asked, next} ->
        labels =
          for event <- raw,
              label <- [GitHubEvents.labelled(event, item.(number))],
              label != nil and (GitHubEvents.unix(label["at"]) || 0) >= floor,
              do: label

        kept = if next, do: kept ++ [[number, next, floor]], else: kept
        scan(repo, item, rest, left - asked, {found ++ labels, kept, missed})

      {:error, reason, asked} ->
        if reason == @not_found and
             match?({:ok, %{}, _}, api(repo, "repos/#{repo["owner"]}/#{repo["name"]}", nil)) do
          scan(repo, item, rest, left - asked - 1, {found, kept, missed})
        else
          missed =
            missed ||
              "Could not read ##{number} in #{repo["owner"]}/#{repo["name"]} on GitHub: #{reason}"

          scan(repo, item, rest, left - asked, {found, kept ++ [entry], missed})
        end
    end
  end

  # An item's issue events from `page`, at most `left` pages: `{:ok, events, pages
  # asked, the page to read on from, or nil at the end}`, or `{:error, reason, pages
  # asked}`, the one that failed among them.
  defp issue_events(repo, number, page, left) do
    ask =
      "repos/#{repo["owner"]}/#{repo["name"]}/issues/#{number}/events?per_page=#{per_page()}" <>
        if(page > 1, do: "&page=#{page}", else: "")

    case api(repo, ask, nil) do
      {:ok, rows, _} when is_list(rows) ->
        cond do
          length(rows) < per_page() ->
            {:ok, rows, 1, nil}

          left <= 1 ->
            {:ok, rows, 1, page + 1}

          true ->
            case issue_events(repo, number, page + 1, left - 1) do
              {:ok, more, asked, next} -> {:ok, rows ++ more, asked + 1, next}
              {:error, reason, asked} -> {:error, reason, asked + 1}
            end
        end

      {:error, reason} ->
        {:error, reason, 1}

      _other ->
        {:error, @unreadable, 1}
    end
  end

  defp api(repo, endpoint, etag) do
    case Application.get_env(:hal_c2, :flow_github_api) do
      fake when is_function(fake, 3) ->
        case fake.(repo, endpoint, etag) do
          {:ok, value} -> {:ok, value, nil}
          answer -> answer
        end

      _ ->
        gh(repo, endpoint, etag)
    end
  end

  defp gh(repo, endpoint, etag) do
    args = ["api", endpoint, "--hostname", repo["host"]]
    opts = [host: repo["host"], max_bytes: 8_000_000, etag: etag]

    case HalC2.GitHub.gh(System.tmp_dir!(), args, opts) do
      {:ok, :not_modified} ->
        :not_modified

      {:ok, out, tag} ->
        case JSON.decode(out) do
          {:ok, value} -> {:ok, value, tag}
          _ -> {:error, @unreadable}
        end

      {:error, {:not_found, _}} ->
        {:error, @not_found}

      {:error, {_reason, detail}} ->
        {:error, if(is_binary(detail), do: detail, else: inspect(detail))}
    end
  end
end
