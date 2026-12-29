defmodule HalC2.PullRequests.Sync do
  @moduledoc """
  Keeps every thread link's host snapshot and native stack current
  (`thread.pull-request-link.sync`), and links a stack's other layers to the thread
  with `source: "stack"`. A layer the user unlinked stays a tombstone and is never
  added again.

  A sweep a minute asks the host once per pull request and project however many of the
  project's threads link it (`HalC2.PullRequests.summaries/1`), every host at once, and
  only for links that are due: unsynced, open on an unsettled thread, or closed less
  than a day ago or merged with no merge time yet, and last read 15 minutes ago. Other
  merged ones, a settled thread's and long-closed ones are left alone. A pull request
  linked in two projects is read through the checkout of each, and what is said of it here
  is said of each project's reads apart: one whose read fails is read again while the
  other goes on (upstream #18854). The stack is read only when the snapshot changed, and
  one read is written to every link to one of its layers, in whichever thread, since a
  layer put on top changes nothing of those below (upstream #20415). A
  newly linked pull request, `request/1` (after an action or a refresh) and a read
  anywhere that saw a state the link does not show (`seen/1`) sync at once. A state another
  environment says it saw (`told/1`) is only a reason to look: it has the host asked, once
  in five minutes however often it is said, and is never written itself. `sweep/0`
  runs a sweep now and returns when it is done. A sidebar row leaves out a busy thread's
  older finished links (`HalC2.Projection.PullRequests.for_row/1`); those are read from
  the thread only when a request, a read or a retry is after a pull request no row
  shows: which it leaves out is kept until the row says they are others
  (`pullRequestsOmittedId`), but a link is read for as its thread holds it by then. A row
  follows its thread a moment later, so a request that finds no link looks at the rows
  that change in the next minute too, and an answer is weighed against what the thread's
  link holds as it is written, not against what the row showed. An MC without automatic actions
  (`HAL_C2_MC_NO_AUTO_ACTIONS`) does not poll: its timer sweeps nothing, and only
  what is asked for (`sweep/0`, `request/1`, a link appearing) is read.

  A pull request the host says it does not have (left out of the answer, or
  `{:error, :not_found}`) is read every 15 minutes, not every sweep, until the host has it
  again; whatever asked for it has its answer (upstream #17800, #36901).

  A pull request its host refuses this account (`{:forbidden, message}` from the read,
  which each host's reader answers for its own refusal) is read again at the next sweep; after 8 refused reads in a row a link's watch ends: it is
  marked `accessRefused` (when), its snapshot kept as it was or still null if it was
  never read, which `HalC2.PullRequests.Wakes` tells the thread once, and the sweep no
  longer reads the pull request for it. A request (watching it again, a refresh, an action) reads it again,
  and a read the host answers clears the mark. A request, or a stack still to be read,
  that the host keeps refusing goes on until every link it is read for is marked, and
  then ends for them all.
  Any other failure, an outage included, keeps the watch going (upstream #29450).

  An answer is for the link it was asked for, known by its `linkedAt`: when that link was
  removed while the read was out, the answer writes nothing, and a link added back
  since is read for itself, its refusals counted from none (hal-c2#3225). A thread that
  moved to another machine is read there, not here.
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration
  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.{Refreshes, Reply}

  @interval 60_000
  # Refused reads in a row that end a pull request's watch, as upstream's (#29450).
  @refusal_limit 8
  @slow_interval 15 * 60_000
  # How long a request that found no link waits for a row to show one.
  @missed_for 60_000
  # How long a state told of a pull request asks its host nothing more.
  @told_for 5 * 60_000
  @snapshot_fields ~w(state title headBranch baseBranch isDraft updatedAt closedAt mergedAt)
  @optional_fields ~w(author headSha additions deletions changedFiles reviewDecision checksState checksPassed checksAllPassed checksAwaitingApproval failedChecks mergeability needsRebase activity ownActivity activities ownActivities commentStamp mergeQueue mergeQueueRemoval checksMissingSince noChecks checksSeenHead checksRunning checksDue autoMergeEnabled)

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

  @doc """
  What the host's `reply` to an action on `ref`, asked for at `asked_at`, says of it
  (`HalC2.PullRequests.Reply`): the links that show something older take it without a read.
  As `request/1` for a link never read or marked refused, for one the reply cannot say how
  it is now, and for a native stack, which the reply says nothing of.
  """
  def follow(ref, reply, asked_at) do
    ref = HalC2.PullRequests.sync_key(ref) || ref
    GenServer.cast(__MODULE__, {:follow, ref, reply, asked_at})
  end

  @doc """
  Reads again every pull request thread or sidebar row `row` links and shows, less the
  merged ones, which change no further. Answers how many links it shows.
  """
  def request_links(row) do
    links = Links.visible(Links.of(row))

    for link <- links, link["snapshot"]["state"] != "merged" do
      link |> Links.normalize() |> Map.take(~w(host repository number)) |> request()
    end

    length(links)
  end

  @doc """
  What a read of the host saw of pull requests (`%{"repository", "number", "state"}`,
  with `"host"` when known): a link whose snapshot says otherwise is synced now rather
  than at its next sweep.
  """
  def seen([]), do: :ok
  def seen(pulls), do: GenServer.cast(__MODULE__, {:seen, pulls})

  @doc """
  As `seen/1` for one pull request, of a read this MC did not make: the same state said of
  it again within five minutes of having it read asks nothing.
  """
  def told(pull), do: GenServer.cast(__MODULE__, {:told, pull})

  @impl true
  def init(opts) do
    :ok = HalC2.Shell.subscribe(self())
    interval = Keyword.get(opts, :interval, @interval)
    if interval, do: send(self(), :tick)
    # The links may have changed while no sync ran to tell of it (`relinked/2`).
    Refreshes.bump()

    {:ok,
     %{
       interval: interval,
       unsynced: Map.new(threads(), &{&1["id"], unsynced(&1)}),
       last_synced: %{},
       requested: MapSet.new(),
       retry_stacks: MapSet.new(),
       pending: MapSet.new(),
       omitted: %{},
       missed: %{},
       absent: MapSet.new(),
       refusals: %{},
       told: %{},
       linked: for(row <- threads(), said = linked(row), into: %{}, do: {row["id"], said})
     }}
  end

  # A release whose state predates a field starts it empty. One that counted and
  # kept `unsynced` by pull request, not by link, starts the count over (`sweep/2`) and
  # reads the unsynced links once more when their rows next change. What one kept by pull
  # request, not by pull request and project (`group/1`), is no group a sweep finds and is
  # forgotten there, as at a restart. One without `linked` has the clients read once more
  # for each thread with links, when its row next changes.
  @impl true
  def code_change(_old_vsn, state, _extra) do
    new = %{refusals: %{}, missed: %{}, absent: MapSet.new(), told: %{}, linked: %{}}
    {:ok, Map.merge(new, state)}
  end

  @impl true
  def handle_call(:sweep, _from, state), do: {:reply, :ok, sweep(state, nil), :hibernate}

  @impl true
  def handle_cast({:request, ref}, state) do
    ref = named(ref)
    {state, keys} = requested_keys(state, threads(), ref)

    state =
      if keys == [],
        do: put_in(state.missed[ref], System.system_time(:millisecond)),
        else: state

    {:noreply, request_keys(state, keys), :hibernate}
  end

  def handle_cast({:follow, ref, reply, asked_at}, state) do
    rows = for row <- threads(), row["archivedAt"] == nil, do: row

    case requested_keys(state, rows, named(ref)) do
      {state, []} ->
        handle_cast({:request, ref}, state)

      {state, keys} ->
        {:noreply, request_keys(state, unfollowed(state, rows, keys, reply, asked_at)),
         :hibernate}
    end
  end

  def handle_cast({:seen, pulls}, state) do
    {state, keys} = seen_keys(state, pulls)
    {:noreply, request_keys(state, keys), :hibernate}
  end

  def handle_cast({:told, pull}, state) do
    now = System.system_time(:millisecond)
    state = %{state | told: Map.reject(state.told, fn {_said, at} -> now - at >= @told_for end)}
    said = {named(pull), pull["state"]}
    {state, keys} = if state.told[said], do: {state, []}, else: seen_keys(state, [pull])
    state = if keys == [], do: state, else: put_in(state.told[said], now)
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
          {Map.put(unsynced, id, now), for({key, _linked_at} <- new, do: key) ++ keys}
      end

    {state, found} = found_since(%{state | unsynced: unsynced}, rows)
    state = relinked(state, rows)
    {:noreply, request_keys(state, Enum.uniq(found ++ keys)), :hibernate}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Clients that show how many threads work on a pull request read again when a thread's
  # links change, or what `pullRequests.linkedThreads` says of the thread; not when only
  # what a link shows of its pull request does.
  defp relinked(state, rows) do
    linked =
      for {id, {"thread", row}} <- rows, reduce: state.linked do
        linked ->
          case linked(row) do
            nil -> Map.delete(linked, id)
            said -> Map.put(linked, id, said)
          end
      end

    if linked != state.linked, do: Refreshes.bump()
    %{state | linked: linked}
  end

  # A digest of the above for thread `row`, nil for one that is linked to nothing.
  defp linked(row) do
    links = if here?(row), do: Links.visible(row["pullRequests"] || []), else: []

    if links != [] or (here?(row) and omits?(row)) do
      omitted = {row["pullRequestsOmitted"], row["pullRequestsOmittedId"]}
      said = {row["title"], row["projectId"], row["archivedAt"], settled?(row), omitted}
      :erlang.phash2({said, links |> Enum.map(&Links.key/1) |> Enum.sort()})
    end
  end

  # The groups of the links that show another state than a read saw of their pull request
  # (`seen/1`).
  defp seen_keys(state, pulls) do
    seen =
      Map.new(pulls, fn pull ->
        %{"host" => host, "repository" => repository, "number" => number} = named(pull)
        {{repository, number}, {host, pull["state"]}}
      end)

    # The pull request a link is to, when the read saw it, and whether the link shows
    # another state: `{pull, differs?}`, else nil.
    about = fn link ->
      %{"host" => link_host} = normalized = Links.normalize(link)
      pull = {normalized["repository"], normalized["number"]}

      case seen[pull] do
        {host, read} when host in [nil, link_host] ->
          {pull, match?(%{"state" => known} when known != read, link["snapshot"])}

        _ ->
          nil
      end
    end

    differs? = &match?({_, true}, about.(&1))
    rows = threads()
    shown = for row <- rows, link <- Links.visible(row["pullRequests"] || []), do: {row, link}
    keys = for {_, link} = entry <- shown, differs?.(link), uniq: true, do: group(entry)
    found = for {_, link} <- shown, {pull, _} <- [about.(link)], into: MapSet.new(), do: pull

    # A pull request no row shows may be a thread's older finished link, left out of it. A
    # sweep looks through those anyway.
    if keys != [] or MapSet.size(found) < map_size(seen) do
      {state, more} = omitted_keys(state, rows, differs?)
      {state, Enum.uniq(keys ++ more)}
    else
      {state, keys}
    end
  end

  # `ref`, however its repository is written, as a link's key names it
  # (`Links.normalize/1`), so the two compare; its host is nil when not known.
  defp named(ref) do
    ref = Map.merge(ref, %{"host" => ref["host"] || "", "repository" => ref["repository"] || ""})

    case Links.normalize(ref) do
      %{"host" => ""} = named -> %{named | "host" => nil}
      named -> named
    end
  end

  # The groups of the links in `rows` to the pull request a request names (`named/1`),
  # shown or left out: the sweep that follows looks through those left out anyway.
  defp requested_keys(state, rows, ref) do
    match? = fn link ->
      link = Links.normalize(link)
      ref in [link, %{link | "host" => nil}]
    end

    shown =
      for row <- rows,
          link <- Links.visible(row["pullRequests"] || []),
          match?.(link),
          do: group({row, link})

    {state, omitted} = omitted_keys(state, rows, match?)
    {state, Enum.uniq(shown ++ omitted)}
  end

  # The groups of the links `rows`, just changed, turn out to have to what a request found
  # no link to: the link was made, but the row did not say so yet.
  defp found_since(%{missed: missed} = state, _rows) when missed == %{}, do: {state, []}

  defp found_since(state, rows) do
    now = System.system_time(:millisecond)
    missed = Map.reject(state.missed, fn {_ref, at} -> now - at > @missed_for end)
    rows = for {_id, {"thread", row}} <- rows, here?(row), do: row

    Enum.reduce(missed, {%{state | missed: missed}, []}, fn {ref, _at}, {state, keys} ->
      case requested_keys(state, rows, ref) do
        {state, []} -> {state, keys}
        {state, found} -> {%{state | missed: Map.delete(state.missed, ref)}, found ++ keys}
      end
    end)
  end

  defp request_keys(state, []), do: state

  defp request_keys(state, keys) do
    if MapSet.size(state.pending) == 0, do: send(self(), :run)

    %{
      state
      | requested: MapSet.union(state.requested, MapSet.new(keys)),
        pending: MapSet.union(state.pending, MapSet.new(keys))
    }
  end

  # The links never read, each with when it was made: one removed and added back is
  # another link.
  defp unsynced(%{"movedTo" => %{}}), do: MapSet.new()

  defp unsynced(row) do
    for link <- Links.visible(row["pullRequests"] || []),
        link["snapshot"] == nil,
        into: MapSet.new(),
        do: {group({row, link}), link["linkedAt"]}
  end

  # What is read once: a link's pull request, through its thread's project. The host is
  # asked, and what it last said is kept, by this.
  defp group({row, link}), do: {Links.key(link), row["projectId"]}

  # One link of one thread, as `refusals` counts by.
  defp instance({row, link}), do: {row["id"], Links.key(link), link["linkedAt"]}

  defp threads do
    for {{_mc, _}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        here?(row),
        do: row
  end

  defp here?(row), do: row["deletedAt"] == nil and row["movedTo"] == nil

  defp omits?(row), do: (row["pullRequestsOmitted"] || 0) > 0

  # The groups of the links rows leave out that `match?` picks.
  defp omitted_keys(state, rows, match?) do
    Enum.reduce(rows, {state, []}, fn row, {state, keys} ->
      {state, links} = omitted(state, row)
      {state, Enum.uniq(keys ++ for(link <- links, match?.(link), do: group({row, link})))}
    end)
  end

  # The links `row` leaves out, kept until the row carries or leaves out others: those are
  # finished, and one that opens again comes back to the row. Only to look one up by: a
  # link kept can be marked meanwhile.
  defp omitted(state, row) do
    if omits?(row) do
      signature =
        :erlang.phash2({row["pullRequestsOmitted"], row["pullRequestsOmittedId"], carried(row)})

      case state.omitted[row["id"]] do
        {^signature, links} ->
          {state, links}

        _ ->
          links = left_out(row)
          {%{state | omitted: Map.put(state.omitted, row["id"], {signature, links})}, links}
      end
    else
      {state, []}
    end
  end

  # The links `row` leaves out, as its thread holds them now.
  defp left_out(row) do
    carried = MapSet.new(carried(row))
    for link <- held(row), not MapSet.member?(carried, Links.key(link)), do: link
  end

  # `link` as `row`'s thread holds it now, or as the row showed it when it is gone or was
  # replaced: nothing is written to it then (`expectedLinkedAt`).
  defp stored(row, link) do
    instance = instance({row, link})
    Enum.find(held(row), link, &(instance({row, &1}) == instance))
  end

  # The links `row`'s thread holds now, those it can read when some are malformed.
  defp held(row) do
    case HalC2.StreamState.get(HalC2.Streams.state(row["id"]), "thread")[row["id"]] do
      nil -> Links.visible(row["pullRequests"] || [])
      thread -> Links.visible(Links.of(thread))
    end
  end

  # What a sweep goes by of `row`: the links it carries, but every link to a pull request
  # in `wanted`, left out of the row or not, as its thread holds it now. A read asked for
  # can come so soon after another that the row does not show yet what that one wrote, or
  # that the link was replaced; and what a link kept (`omitted/2`) says is changed by the
  # answer. The links a row leaves out are finished: only a wanted one can be due.
  defp entries(state, row, wanted) do
    wanted? = &MapSet.member?(wanted, group({row, &1}))
    {state, omitted} = if MapSet.size(wanted) == 0, do: {state, []}, else: omitted(state, row)
    {asked, others} = Enum.split_with(Links.visible(row["pullRequests"] || []), wanted?)
    left_out? = Enum.any?(omitted, wanted?)

    links =
      if asked != [] or left_out?, do: others ++ Enum.filter(held(row), wanted?), else: others

    state =
      if left_out?, do: %{state | omitted: Map.delete(state.omitted, row["id"])}, else: state

    {for(link <- links, do: {row, link}), state}
  end

  defp carried(row), do: Enum.map(row["pullRequests"] || [], &Links.key/1)

  @doc "Whether thread `row` is settled, by the user or on its own."
  def settled?(row), do: row["settledOverride"] == "settled" or row["settledAt"] != nil

  # `only` is nil for every due link, else the set of groups to read.
  defp sweep(state, only),
    do: HalC2.CommandTurns.background(fn -> sweep_links(state, only) end)

  defp sweep_links(state, only) do
    now = System.system_time(:millisecond)

    rows = for row <- threads(), row["archivedAt"] == nil, do: row

    state = %{
      state
      | omitted: Map.take(state.omitted, for(row <- rows, omits?(row), do: row["id"]))
    }

    wanted = only || MapSet.union(state.requested, state.retry_stacks)
    {entries, state} = Enum.flat_map_reduce(rows, state, &entries(&2, &1, wanted))

    groups = Enum.group_by(entries, &group/1)
    live = Map.keys(groups)

    state = %{
      state
      | last_synced: Map.take(state.last_synced, live),
        refusals:
          Map.take(
            state.refusals,
            for({_key, entries} <- groups, entry <- entries, do: instance(entry))
          ),
        requested: MapSet.intersection(state.requested, MapSet.new(live)),
        retry_stacks: MapSet.intersection(state.retry_stacks, MapSet.new(live)),
        absent: MapSet.intersection(state.absent, MapSet.new(live))
    }

    by_pull_request = Enum.group_by(entries, fn {_row, link} -> Links.key(link) end)

    due =
      for {key, entries} <- groups,
          only == nil or MapSet.member?(only, key),
          due?(state, key, entries, now),
          do: {key, entries}

    refs =
      Map.new(due, fn {key, [{row, link} | _] = entries} ->
        {key,
         link
         |> Links.normalize()
         |> Map.put("projectId", row["projectId"])
         |> Map.put("knownActivities", known_activities(entries))}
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
          # One host's writes wake each thread once (`HalC2.PullRequests.Wakes.hold/0`).
          HalC2.PullRequests.Wakes.hold()

          try do
            Enum.reduce(due, acc, fn {key, entries}, acc ->
              case summaries[refs[key]] do
                %{} = summary ->
                  sync_group(
                    acc,
                    key,
                    refs[key],
                    entries,
                    snapshot(summary),
                    by_pull_request,
                    now
                  )

                {:error, {:forbidden, said}} ->
                  refused(acc, key, entries, now, said)

                missing when missing in [nil, {:error, :not_found}] ->
                  missing(acc, key, entries, now)

                # The read failed: left for the next sweep.
                {:error, _reason} ->
                  acc
              end
            end)
          after
            HalC2.PullRequests.Wakes.release()
          end
      end)

    state
  rescue
    error ->
      Logger.warning("pull request sync sweep failed: #{Exception.message(error)}")
      state
  end

  # A host whose read fails leaves its links for the next sweep; the others go on.
  # An exit (a call to a process that is down) is no different from a raise here: it
  # would otherwise take the whole sweep, and the other hosts' reads, with it: the
  # stream's tasks are linked to this server, which does not trap exits, so an exit
  # in one kills it (there is no `{:exit, _}` stream result to handle). The
  # reader is `HalC2.PullRequests.summaries/1` unless `:pull_request_reader` stands in.
  defp summaries(host, refs) do
    reader = Application.get_env(:hal_c2, :pull_request_reader, &HalC2.PullRequests.summaries/1)
    reader.(refs)
  rescue
    error ->
      Logger.warning("pull request sync of #{host} failed: #{Exception.message(error)}")
      Map.new(refs, &{&1, {:error, :failed}})
  catch
    :exit, reason ->
      Logger.warning("pull request sync of #{host} exited: #{inspect(reason)}")
      Map.new(refs, &{&1, {:error, :failed}})
  end

  # The activities the links' snapshots already hold, with their quotes, so the read
  # fetches the text of news only (`HalC2.PullRequests.GitHub.summaries/3`).
  defp known_activities(entries) do
    for {_row, %{"snapshot" => %{} = snapshot}} <- entries,
        field <- ~w(activity ownActivity activities ownActivities),
        %{} = activity <- List.wrap(snapshot[field]),
        do: activity
  end

  @closed_horizon 24 * 60 * 60_000

  # A settled thread's links leave the sweep, and so does a pull request closed over a
  # day ago: both are read again when something asks (`request/1`) or when never read.
  defp due?(state, key, entries, now) do
    snapshots = Enum.map(entries, fn {_row, link} -> link["snapshot"] end)
    last = state.last_synced[key]
    live = for {row, link} <- entries, not settled?(row), do: link["snapshot"]

    cond do
      MapSet.member?(state.requested, key) or MapSet.member?(state.retry_stacks, key) ->
        true

      # A watch the host kept refusing ended, read before or not; only a request reads it
      # again.
      Enum.all?(entries, fn {_row, link} -> is_binary(link["accessRefused"]) end) ->
        false

      # One the host said it does not have, whatever its links still show.
      MapSet.member?(state.absent, key) and last != nil and now - last < @slow_interval ->
        false

      nil in snapshots ->
        true

      Enum.any?(live, &(&1["state"] == "open")) ->
        true

      Enum.any?(
        live,
        &((&1["state"] == "closed" and not long_closed?(&1, now)) or Links.untimed?(&1))
      ) ->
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

  defp sync_group({state, linked}, key, ref, entries, fields, by_pull_request, now) do
    asked? = MapSet.member?(state.requested, key)

    needs_stack? =
      asked? or MapSet.member?(state.retry_stacks, key) or
        Enum.any?(entries, fn {_row, link} ->
          not same_snapshot?(link["snapshot"], carried(fields, link, now))
        end)

    fetched = if needs_stack?, do: stack(ref), else: :unchanged

    # The host answered, whatever became of the stack: no refusal comes right after another.
    state = answered(state, key, entries)

    if fetched == :error do
      {%{state | retry_stacks: MapSet.put(state.retry_stacks, key)}, linked}
    else
      # The cadence clock ticks even if a write below is refused.
      state = %{
        state
        | retry_stacks: MapSet.delete(state.retry_stacks, key),
          requested: MapSet.delete(state.requested, key),
          last_synced: Map.put(state.last_synced, key, now)
      }

      acc =
        Enum.reduce(entries, {state, linked}, fn {row, link}, acc ->
          retried(acc, key, &sync_entry(row, link, fields, fetched, now, &1))
        end)

      for {:ok, %{"layers" => layers} = stack} <- [fetched],
          layer <- layers,
          {row, link} = entry <-
            by_pull_request[Links.key(%{ref | "number" => layer["number"]})] || [],
          group(entry) != key,
          reduce: acc do
        acc -> retried(acc, group(entry), &sync_layer(row, link, stack, &1))
      end
    end
  end

  # `key`'s stack is read again when a write of it (`write`, given and answering what the
  # sweep has linked) failed.
  defp retried({state, linked}, key, write) do
    {ok?, linked} = write.(linked)

    {if(ok?, do: state, else: %{state | retry_stacks: MapSet.put(state.retry_stacks, key)}),
     linked}
  end

  # The host has no such pull request: its links keep what they show, and what had it read
  # is done.
  defp missing({state, linked}, key, entries, now) do
    state = answered(state, key, entries)

    {%{
       state
       | absent: MapSet.put(state.absent, key),
         retry_stacks: MapSet.delete(state.retry_stacks, key),
         requested: MapSet.delete(state.requested, key),
         last_synced: Map.put(state.last_synced, key, now)
     }, linked}
  end

  defp answered(state, key, entries),
    do: %{
      state
      | refusals: Map.drop(state.refusals, Enum.map(entries, &instance/1)),
        absent: MapSet.delete(state.absent, key)
    }

  # Siblings are linked before the snapshot is written, so a terminal snapshot cannot
  # settle the thread before its stack is complete. What the row shows says whether there
  # is anything to write, and what the thread holds says what: the row can be behind a
  # write of the sweep before, whose mergeability, activity or stack this one would
  # otherwise put back (hal-c2#3987). Only this server writes them, so nothing newer
  # comes between.
  defp sync_entry(row, link, fields, fetched, now, linked) do
    stack = if fetched != :unchanged, do: elem(fetched, 1)
    {ok?, linked} = link_layers(row, link, stack, linked)

    with {_, _} <- news(link, fields, fetched, now),
         {snapshot, stack} <- row |> stored(link) |> news(fields, fetched, now) do
      result =
        row
        |> link_sync(link, snapshot, now)
        |> Map.merge(%{"stack" => stack, "readAt" => HalC2.Projection.JS.iso(now)})
        |> Orchestration.dispatch()

      {ok? and match?({:ok, _}, result), linked}
    else
      nil -> {ok?, linked}
    end
  end

  # A stack read for another of its layers, written to `shown`. The pull request itself was
  # not read, so the rest stays as it is; one never read, or refused, waits for its own.
  defp sync_layer(row, shown, stack, linked) do
    link = stored(row, shown)

    if link["snapshot"] == nil or link["accessRefused"] != nil or link["stack"] == stack do
      {true, linked}
    else
      {ok?, linked} = link_layers(row, link, stack, linked)
      written = row |> link_sync(link) |> Map.put("stack", stack) |> Orchestration.dispatch()
      {ok? and match?({:ok, _}, written), linked}
    end
  end

  # Links the layers of `link`'s `stack` that `row` does not: whether all were, and the
  # layers this sweep has linked.
  defp link_layers(row, link, stack, linked) do
    host = Links.normalize(link)["host"]
    present = MapSet.new(row["pullRequests"] || [], &Links.key/1)

    for layer <- (stack && stack["layers"]) || [],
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
            "source" => "stack",
            "layerOf" => Map.take(link, ~w(host repository number url linkedAt))
          })

        case Orchestration.dispatch(command) do
          {:ok, %{"linked" => true}} -> {ok?, MapSet.put(linked, dedupe)}
          {:ok, _} -> {ok?, linked}
          {:error, _} -> {false, linked}
        end
    end
  end

  # Those of `keys` still to be read once their links show what `reply` says (`follow/3`).
  defp unfollowed(state, rows, keys, reply, asked_at) do
    wanted = MapSet.new(keys)
    {entries, _state} = Enum.flat_map_reduce(rows, state, &entries(&2, &1, wanted))

    HalC2.CommandTurns.background(fn ->
      for entry <- entries,
          key = group(entry),
          key in wanted,
          not follow_entry(entry, state.last_synced[key] || 0, reply, asked_at),
          uniq: true,
          do: key
    end)
  end

  # Whether `link`, last read at `last`, shows all there is to know after `reply`, once
  # what it says is written. That is no read of the link: a push still waits for one
  # (`readAt`).
  defp follow_entry({_row, %{"accessRefused" => at}}, _last, _reply, _asked_at)
       when is_binary(at),
       do: false

  defp follow_entry({row, %{"snapshot" => %{} = snapshot} = link}, last, reply, asked_at) do
    # A read that changed nothing is not in the snapshot.
    read_at = max(HalC2.Projection.JS.epoch_ms(snapshot["syncedAt"]) || 0, last)
    shown = Map.drop(snapshot, ~w(syncedAt checksDue))

    case Reply.follow(shown, read_at, reply, asked_at) do
      {:follows, fields} ->
        at = max(read_at, asked_at)
        written = Orchestration.dispatch(link_sync(row, link, carried(fields, link, at), at))
        match?({:ok, _}, written) and link["stack"] == nil

      :stands ->
        true

      :unsure ->
        false
    end
  end

  defp follow_entry(_entry, _last, _reply, _asked_at), do: false

  # The command that has `link` show `snapshot`, as of `at`, and the stack it shows.
  defp link_sync(row, link, snapshot, at) do
    snapshot = Map.put(snapshot, "syncedAt", HalC2.Projection.JS.iso(at))
    row |> link_sync(link) |> Map.put("snapshot", snapshot)
  end

  # The command that has `link` show what it does, for a caller to change some of.
  defp link_sync(row, link) do
    %{
      "type" => "thread.pull-request-link.sync",
      "commandId" => "server:pr-sync:#{row["id"]}:#{HalC2.Environment.uuid4()}",
      "threadId" => row["id"],
      "host" => Links.normalize(link)["host"],
      "repository" => link["repository"],
      "number" => link["number"],
      "expectedLinkedAt" => link["linkedAt"],
      "snapshot" => link["snapshot"],
      "stack" => link["stack"]
    }
  end

  # The snapshot and stack an answer gives `link`, or nil when it has them already. A read
  # the host answered ends a refusal (`refused/5`), and one begun late enough after a push
  # ends its mark, so either is news even when nothing else changed.
  defp news(link, fields, fetched, now) do
    snapshot = carried(fields, link, now)
    stack = if fetched == :unchanged, do: link["stack"], else: elem(fetched, 1)

    unless same_snapshot?(link["snapshot"], snapshot) and link["stack"] == stack and
             link["accessRefused"] == nil and not Links.push_read?(link, now),
           do: {snapshot, stack}
  end

  # One more read of `key` the host refused, counted for each link it was read for: those
  # at the limit are marked `accessRefused`, snapshot and stack as they were (null for
  # one never read), which ends their watch (`due?/4`), and their count starts again. Once
  # every link of `key` is marked, what else had it read (a request, a stack to retry)
  # ends too, and all counts start again; until then it is read for the links that are
  # not. A marked link counts again while the reads go on, so it ends nothing by itself.
  defp refused({state, linked}, key, entries, now, said) do
    state = %{state | absent: MapSet.delete(state.absent, key)}
    counts = Map.new(entries, &{instance(&1), Map.get(state.refusals, instance(&1), 0) + 1})
    {ended, counting} = Enum.split_with(entries, &(counts[instance(&1)] >= @refusal_limit))
    refusals = Map.merge(state.refusals, Map.take(counts, Enum.map(counting, &instance/1)))

    if ended == [] do
      {%{state | refusals: refusals}, linked}
    else
      Logger.info(
        "pull request #{elem(key, 0)}: watch ended, the host refused access: #{inspect(said)}"
      )

      for {row, shown} <- ended,
          shown["accessRefused"] == nil,
          link = stored(row, shown),
          link["accessRefused"] == nil do
        row
        |> link_sync(link)
        |> Map.put("accessRefused", HalC2.Projection.JS.iso(now))
        |> Orchestration.dispatch()
      end

      state = %{state | refusals: Map.drop(refusals, Enum.map(ended, &instance/1))}

      if Enum.all?(counting, fn {_row, link} -> is_binary(link["accessRefused"]) end) do
        {%{
           state
           | refusals: Map.drop(state.refusals, Enum.map(counting, &instance/1)),
             requested: MapSet.delete(state.requested, key),
             retry_stacks: MapSet.delete(state.retry_stacks, key)
         }, linked}
      else
        {state, linked}
      end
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

  @activity_fields ~w(activity ownActivity activities ownActivities commentStamp)

  # What a read says once the link's stored snapshot is weighed in: a read that could
  # not see the comments and reviews has no activity fields, so the stored ones stand
  # and that read is no news of its own (upstream #33452); one GitHub made while it was
  # working out whether an unchanged pull request merges keeps what it said before; and
  # how long the head has gone without checks.
  defp carried(fields, link, now) do
    previous = link["snapshot"] || %{}

    fields =
      if Map.has_key?(fields, "activity"),
        do: fields,
        else: Map.merge(fields, Map.take(previous, @activity_fields))

    if HalC2.PullRequests.host_kind(Links.normalize(link)["host"]) == "github",
      do: fields |> kept_mergeability(previous) |> without_checks(previous, now),
      else: fields
  end

  # GitHub answers "unknown" while it works mergeability out again, as it does each time
  # the base branch moves: an unchanged pull request going unknown and back is not a
  # change to it, twice (upstream #22022).
  defp kept_mergeability(%{"state" => "open", "mergeability" => "unknown"} = fields, previous) do
    if previous["mergeability"] != nil and
         Enum.all?(~w(state headSha updatedAt), &(fields[&1] == previous[&1])),
       do: Map.put(fields, "mergeability", previous["mergeability"]),
       else: fields
  end

  defp kept_mergeability(fields, _previous), do: fields

  @no_checks_after 15 * 60_000

  # An open GitHub pull request whose head has had no check since `checksMissingSince`
  # (when a read first saw it without) has `noChecks`, that head, once 15 minutes have
  # passed: a workflow that skips the change, a docs-only one, reports nothing at all,
  # and `HalC2.PullRequests.Wakes` tells the thread once (upstream #23863). Each sweep
  # works it out again, so the snapshot changes at the deadline itself, not at the
  # next change on the host (upstream #25437). A head whose checks a read saw
  # (`checksSeenHead`) has checks whatever a later read lists (upstream #23863).
  defp without_checks(fields, previous, now) do
    head = fields["headSha"]

    seen? =
      is_binary(head) and
        (fields["checksState"] != nil or fields["checksSeenHead"] == head or
           previous["checksSeenHead"] == head or
           (previous["headSha"] == head and previous["checksState"] != nil))

    fields = Map.put(fields, "checksSeenHead", if(seen?, do: head))

    if fields["state"] == "open" and is_binary(head) and not seen? do
      since =
        with true <- previous["headSha"] == head,
             at when is_binary(at) <- previous["checksMissingSince"],
             ms when is_integer(ms) <- HalC2.Projection.JS.epoch_ms(at) do
          ms
        else
          _ -> now
        end

      missing = %{
        "checksMissingSince" => HalC2.Projection.JS.iso(since),
        "noChecks" => if(now - since >= @no_checks_after, do: head)
      }

      # The commit before had checks, so this one's are on their way: the thread waits
      # for them (`Links.checks_awaited?/1`) until it is said to have none.
      due? =
        missing["noChecks"] == nil and
          (previous["checksDue"] == true or is_binary(previous["checksSeenHead"]))

      fields
      |> Map.merge(missing)
      |> then(&if(due?, do: Map.put(&1, "checksDue", true), else: &1))
    else
      Map.merge(fields, %{"checksMissingSince" => nil, "noChecks" => nil})
    end
  end

  defp same_snapshot?(nil, _fields), do: false
  defp same_snapshot?(snapshot, fields), do: comparable(snapshot) == comparable(fields)

  defp comparable(snapshot) do
    author = snapshot["author"] || %{}

    Enum.map(@snapshot_fields ++ (@optional_fields -- ["author"]), &snapshot[&1]) ++
      [author["login"], author["avatarUrl"]]
  end
end
