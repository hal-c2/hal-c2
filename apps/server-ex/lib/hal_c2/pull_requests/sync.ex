defmodule HalC2.PullRequests.Sync do
  @moduledoc """
  Keeps every thread link's host snapshot and native stack current
  (`thread.pull-request-link.sync`), and links a stack's other layers to the thread
  with `source: "stack"`. A layer the user unlinked stays a tombstone and is never
  added again.

  A sweep a minute asks the host once per pull request however many threads link it,
  in one batch per host (`HalC2.PullRequests.summaries/1`), every host at once, and
  only for links that are due: unsynced, open on an unsettled thread, or closed less
  than a day ago and last read 15 minutes ago. Merged ones, a settled thread's and long-closed ones are left
  alone. The stack is read only when the snapshot changed. A newly linked pull request
  and `request/1` (after an action or a refresh) sync at once. `sweep/0` runs a sweep
  now and returns when it is done. An MC without automatic actions
  (`HAL_C2_MC_NO_AUTO_ACTIONS`) does not poll: its timer sweeps nothing, and only
  what is asked for (`sweep/0`, `request/1`, a link appearing) is read.
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration
  alias HalC2.Projection.PullRequests, as: Links

  @interval 60_000
  @slow_interval 15 * 60_000
  @snapshot_fields ~w(state title headBranch baseBranch isDraft updatedAt closedAt mergedAt)
  @optional_fields ~w(author headSha additions deletions changedFiles reviewDecision checksState failedChecks mergeability activity ownActivity activities ownActivities commentStamp mergeQueue mergeQueueRemoval)

  @doc "Options: `interval`, the sweep period in ms, or nil for no timer and no first sweep."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sweeps every due link now."
  def sweep, do: GenServer.call(__MODULE__, :sweep, :infinity)

  @doc """
  Reads a pull request (`%{"repository", "number"}`, with `"host"` when known) again
  on the next sweep, which starts now, even when its snapshot is terminal.
  """
  def request(ref),
    do: GenServer.cast(__MODULE__, {:request, HalC2.PullRequests.sync_key(ref) || ref})

  @impl true
  def init(opts) do
    :ok = HalC2.Shell.subscribe(self())
    interval = Keyword.get(opts, :interval, @interval)
    if interval, do: send(self(), :tick)

    {:ok,
     %{
       interval: interval,
       unsynced: Map.new(threads(), &{&1["id"], unsynced(&1)}),
       last_synced: %{},
       requested: MapSet.new(),
       retry_stacks: MapSet.new(),
       pending: MapSet.new()
     }}
  end

  @impl true
  def handle_call(:sweep, _from, state), do: {:reply, :ok, sweep(state, nil), :hibernate}

  @impl true
  def handle_cast({:request, ref}, state) do
    repository = String.downcase(ref["repository"] || "")
    host = ref["host"] && String.downcase(ref["host"])

    keys =
      for row <- threads(),
          link <- Links.visible(row["pullRequests"] || []),
          %{"host" => link_host, "repository" => ^repository, "number" => number} <-
            [Links.normalize(link)],
          number == ref["number"] and host in [nil, link_host],
          uniq: true,
          do: Links.key(link)

    {:noreply, request_keys(state, keys), :hibernate}
  end

  @impl true
  def handle_info(:tick, state) do
    state =
      if Application.get_env(:hal_c2, :auto_actions, true), do: sweep(state, nil), else: state

    Process.send_after(self(), :tick, state.interval)
    {:noreply, state, :hibernate}
  end

  def handle_info(:run, state),
    do: {:noreply, sweep(%{state | pending: MapSet.new()}, state.pending), :hibernate}

  # A link that appears unsynced is read at once; one that stays unsynced waits for
  # the sweep, so a pull request the host cannot answer for is not asked every row.
  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, state) when mc == node() do
    {unsynced, keys} =
      for {id, {"thread", row}} <- rows, reduce: {state.unsynced, []} do
        {unsynced, keys} ->
          now = unsynced(row)
          new = MapSet.difference(now, Map.get(unsynced, id, MapSet.new()))
          {Map.put(unsynced, id, now), MapSet.to_list(new) ++ keys}
      end

    {:noreply, request_keys(%{state | unsynced: unsynced}, keys), :hibernate}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp request_keys(state, []), do: state

  defp request_keys(state, keys) do
    if MapSet.size(state.pending) == 0, do: send(self(), :run)

    %{
      state
      | requested: MapSet.union(state.requested, MapSet.new(keys)),
        pending: MapSet.union(state.pending, MapSet.new(keys))
    }
  end

  defp unsynced(row) do
    for link <- Links.visible(row["pullRequests"] || []),
        link["snapshot"] == nil,
        into: MapSet.new(),
        do: Links.key(link)
  end

  defp threads do
    for {{_mc, _}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        row["deletedAt"] == nil,
        do: row
  end

  defp unsettled?(row), do: row["settledOverride"] != "settled" and row["settledAt"] == nil

  # `only` is nil for every due link, else the set of keys to read.
  defp sweep(state, only) do
    now = System.system_time(:millisecond)

    groups =
      for row <- threads(),
          row["archivedAt"] == nil,
          link <- Links.visible(row["pullRequests"] || []),
          reduce: %{} do
        groups -> Map.update(groups, Links.key(link), [{row, link}], &(&1 ++ [{row, link}]))
      end

    live = Map.keys(groups)

    state = %{
      state
      | last_synced: Map.take(state.last_synced, live),
        requested: MapSet.intersection(state.requested, MapSet.new(live)),
        retry_stacks: MapSet.intersection(state.retry_stacks, MapSet.new(live))
    }

    due =
      for {key, entries} <- groups,
          only == nil or MapSet.member?(only, key),
          due?(state, key, entries, now),
          do: {key, entries}

    refs =
      Map.new(due, fn {key, [{row, link} | _]} ->
        {key,
         link
         |> Links.normalize()
         |> Map.put("projectId", row["projectId"])}
      end)

    # Each host is read on its own and synced as soon as it answers, so a slow host
    # does not hold back the wakes of every other one (upstream #30291).
    {state, _linked} =
      due
      |> Enum.group_by(fn {key, _entries} -> refs[key]["host"] end)
      |> Task.async_stream(
        fn {host, due} -> {due, summaries(host, Enum.map(due, fn {key, _} -> refs[key] end))} end,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.reduce({state, MapSet.new()}, fn
        {:ok, {due, summaries}}, acc ->
          Enum.reduce(due, acc, fn {key, entries}, acc ->
            case summaries[refs[key]] do
              nil -> acc
              summary -> sync_group(acc, key, refs[key], entries, snapshot(summary), now)
            end
          end)

        # A host's task that died or was killed leaves its links for the next sweep.
        {:exit, reason}, acc ->
          Logger.warning("pull request sync of a host exited: #{inspect(reason)}")
          acc
      end)

    state
  rescue
    error ->
      Logger.warning("pull request sync sweep failed: #{Exception.message(error)}")
      state
  end

  # A host whose read fails leaves its links for the next sweep; the others go on.
  # An exit (a call to a process that is down) is no different from a raise here: it
  # would otherwise take the whole sweep, and the other hosts' reads, with it. The
  # reader is `HalC2.PullRequests.summaries/1` unless `:pull_request_reader` stands in.
  defp summaries(host, refs) do
    reader = Application.get_env(:hal_c2, :pull_request_reader, &HalC2.PullRequests.summaries/1)
    reader.(refs)
  rescue
    error ->
      Logger.warning("pull request sync of #{host} failed: #{Exception.message(error)}")
      %{}
  catch
    :exit, reason ->
      Logger.warning("pull request sync of #{host} exited: #{inspect(reason)}")
      %{}
  end

  @closed_horizon 24 * 60 * 60_000

  # A settled thread's links leave the sweep, and so does a pull request closed over a
  # day ago: both are read again when something asks (`request/1`) or when never read.
  defp due?(state, key, entries, now) do
    snapshots = Enum.map(entries, fn {_row, link} -> link["snapshot"] end)
    last = state.last_synced[key]
    live = for {row, link} <- entries, unsettled?(row), do: link["snapshot"]

    cond do
      MapSet.member?(state.requested, key) or MapSet.member?(state.retry_stacks, key) ->
        true

      nil in snapshots ->
        true

      Enum.any?(live, &(&1["state"] == "open")) ->
        true

      Enum.any?(live, &(&1["state"] == "closed" and not long_closed?(&1, now))) ->
        last == nil or now - last >= @slow_interval

      true ->
        false
    end
  end

  defp long_closed?(%{"closedAt" => closed_at}, now) when is_binary(closed_at) do
    case DateTime.from_iso8601(closed_at) do
      {:ok, at, _} -> now - DateTime.to_unix(at, :millisecond) > @closed_horizon
      _ -> false
    end
  end

  defp long_closed?(_snapshot, _now), do: false

  defp sync_group({state, linked}, key, ref, entries, fields, now) do
    needs_stack? =
      MapSet.member?(state.requested, key) or MapSet.member?(state.retry_stacks, key) or
        Enum.any?(entries, fn {_row, link} -> not same_snapshot?(link["snapshot"], fields) end)

    fetched = if needs_stack?, do: stack(ref), else: :unchanged

    if fetched == :error do
      {%{state | retry_stacks: MapSet.put(state.retry_stacks, key)}, linked}
    else
      # The host answered, so the cadence clock ticks even if a write below is refused.
      state = %{
        state
        | retry_stacks: MapSet.delete(state.retry_stacks, key),
          requested: MapSet.delete(state.requested, key),
          last_synced: Map.put(state.last_synced, key, now)
      }

      Enum.reduce(entries, {state, linked}, fn {row, link}, {state, linked} ->
        {ok?, linked} = sync_entry(row, link, fields, fetched, now, linked)

        {if(ok?, do: state, else: %{state | retry_stacks: MapSet.put(state.retry_stacks, key)}),
         linked}
      end)
    end
  end

  # Siblings are linked before the snapshot is written, so a terminal snapshot cannot
  # settle the thread before its stack is complete.
  defp sync_entry(row, link, fields, fetched, now, linked) do
    next_stack = if fetched == :unchanged, do: link["stack"], else: elem(fetched, 1)
    host = Links.normalize(link)["host"]
    present = MapSet.new(row["pullRequests"] || [], &Links.key/1)

    {ok?, linked} =
      for layer <- (fetched != :unchanged && next_stack && next_stack["layers"]) || [],
          layer_key = %{
            "host" => host,
            "repository" => link["repository"],
            "number" => layer["number"]
          },
          dedupe = {row["id"], Links.key(layer_key)},
          not MapSet.member?(linked, dedupe) and not MapSet.member?(present, Links.key(layer_key)),
          url = Links.sibling_url(link["url"], layer["number"]),
          reduce: {true, linked} do
        {ok?, linked} ->
          command =
            Map.merge(layer_key, %{
              "type" => "thread.pull-request.link",
              "commandId" => "server:pr-stack-link:#{row["id"]}:#{HalC2.Environment.uuid4()}",
              "threadId" => row["id"],
              "url" => url,
              "source" => "stack"
            })

          case Orchestration.dispatch(command) do
            {:ok, _} -> {ok?, MapSet.put(linked, dedupe)}
            {:error, _} -> {false, linked}
          end
      end

    if link["snapshot"] != nil and same_snapshot?(link["snapshot"], fields) and
         link["stack"] == next_stack do
      {ok?, linked}
    else
      result =
        Orchestration.dispatch(%{
          "type" => "thread.pull-request-link.sync",
          "commandId" => "server:pr-sync:#{row["id"]}:#{HalC2.Environment.uuid4()}",
          "threadId" => row["id"],
          "host" => host,
          "repository" => link["repository"],
          "number" => link["number"],
          "snapshot" => Map.put(fields, "syncedAt", HalC2.Projection.JS.iso(now)),
          "stack" => next_stack
        })

      {ok? and match?({:ok, _}, result), linked}
    end
  end

  # The native stack the pull request is in, as a link stores it; `:error` when the
  # host could not say.
  defp stack(ref) do
    case HalC2.PullRequests.stack(ref, false) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, stack} ->
        {:ok,
         stack
         |> Map.take(~w(id number url base))
         |> Map.merge(%{
           "kind" => "native",
           "layers" => Enum.map(stack["layers"] || [], &Map.take(&1, ~w(number headBranch state)))
         })}

      {:error, reason} ->
        Logger.warning("pull request stack lookup failed: #{inspect(reason)}")
        :error
    end
  end

  defp snapshot(summary) do
    summary
    |> Map.take(@snapshot_fields ++ @optional_fields)
    |> Map.put("isDraft", summary["isDraft"] == true)
    |> Map.put_new("closedAt", nil)
    |> Map.put_new("mergedAt", nil)
  end

  defp same_snapshot?(nil, _fields), do: false
  defp same_snapshot?(snapshot, fields), do: comparable(snapshot) == comparable(fields)

  defp comparable(snapshot) do
    author = snapshot["author"] || %{}

    Enum.map(@snapshot_fields ++ (@optional_fields -- ["author"]), &snapshot[&1]) ++
      [author["login"], author["avatarUrl"]]
  end
end
