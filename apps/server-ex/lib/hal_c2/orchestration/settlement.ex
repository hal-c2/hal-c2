defmodule HalC2.Orchestration.Settlement do
  @moduledoc """
  Settles threads that need nobody any more (`thread.auto-settle`): one whose pull requests all merged
  (`sidebarAutoSettleOnMerge`) or closed after the user last spoke in it, or one idle
  for `sidebarAutoSettleAfterDays`, each resolved per project override. Pinned,
  running, waiting-on-you, just-messaged and still-snoozed threads, and those the user
  turned auto-settle off for (`thread.auto-settle.set`), are left alone,
  and the thread is checked again as it settles, so anything newer wins.

  Linked pull requests decide from their synced snapshots (`HalC2.PullRequests.Sync`); one
  open among them holds back settling on a merge or close, else the one that finished last
  decides, measured against the last message the user wrote. A link made after its pull
  request finished is only a record and decides nothing. A
  thread with none uses the pull request it recorded (`HalC2.PullRequests.Discovery`), read
  in one batch per host, or else asks its branch, from its worktree or, once that is gone,
  the project folder. A finished pull request that would settle the thread is checked
  against its branch first: a branch used again for new work shows an open one, which
  keeps the thread active. A thread settles by inactivity before anything is looked up,
  and a lookup that fails holds back only its own thread. A thread the user turned
  automatic settlement off for (`thread.auto-settle.set`) is never settled here.

  Threads are swept every minute, when the settlement settings change, and one at a
  time when a run or the background work it waits on ends, or their pull requests
  change. `sweep/0` runs a sweep now and returns when it is done.
  """

  use GenServer

  require Logger

  import HalC2.Projection.JS, only: [epoch_ms: 1, iso: 1]

  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.Wakes

  @interval 60_000
  @day 24 * 60 * 60 * 1_000
  @queued_turn_grace 2 * 60 * 1_000
  @default_after_days 3
  @rule_keys ~w(sidebarAutoSettleOnMerge sidebarAutoSettleAfterDays sidebarAutoSettleKeepPullRequests)

  @doc "Options: `interval`, the sweep period in ms, or nil for no timer and no first sweep."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sweeps every thread now."
  def sweep, do: GenServer.call(__MODULE__, :sweep, :infinity)

  @impl true
  def init(opts) do
    :ok = HalC2.Shell.subscribe(self())
    :ok = HalC2.Settings.watch(self())
    interval = Keyword.get(opts, :interval, @interval)
    if interval, do: send(self(), :tick)

    {:ok,
     %{
       interval: interval,
       settings: settings_key(HalC2.Settings.settings()),
       seen: Map.new(threads(), &{&1["id"], watched(&1)}),
       pending: MapSet.new()
     }}
  end

  @impl true
  def handle_call(:sweep, _from, state), do: {:reply, :ok, sweep(state, nil), :hibernate}

  @impl true
  def handle_info(:tick, state) do
    state = sweep(state, nil)
    Process.send_after(self(), :tick, state.interval)
    {:noreply, state, :hibernate}
  end

  def handle_info(:run, state),
    do: {:noreply, sweep(%{state | pending: MapSet.new()}, state.pending), :hibernate}

  def handle_info({:hal_c2_settings, _mc, settings}, state) do
    case settings_key(settings) do
      same when same == state.settings -> {:noreply, state}
      key -> {:noreply, sweep(%{state | settings: key}, nil), :hibernate}
    end
  end

  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, state) when mc == node() do
    {seen, changed} =
      for {id, {"thread", row}} <- rows, reduce: {state.seen, []} do
        {seen, changed} ->
          now = watched(row)
          if seen[id] == now, do: {seen, changed}, else: {Map.put(seen, id, now), [id | changed]}
      end

    if changed != [] and MapSet.size(state.pending) == 0, do: send(self(), :run)

    {:noreply, %{state | seen: seen, pending: MapSet.union(state.pending, MapSet.new(changed))},
     :hibernate}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # What can make a thread settle: its runs, what it waits on (the user, or background
  # work the agent marked, such as CI after a merge), its pull requests and whether
  # auto-settle is on for it.
  defp watched(row),
    do:
      {row["status"], row["activityRunStatus"], row["pendingRuntimeRequest"],
       (row["pendingBackgroundTasks"] || []) != [], row["branchPullRequest"],
       row["autoSettleDisabledAt"],
       for(
         link <- row["pullRequests"] || [],
         do: {link["number"], link["source"], link["snapshot"]["state"]}
       )}

  defp threads do
    for {{_mc, _}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        row["deletedAt"] == nil,
        do: row
  end

  # `only` is nil for every thread, else a set of thread ids.
  defp sweep(state, only) do
    settings = HalC2.Settings.settings()

    if configured?(settings) do
      now = System.system_time(:millisecond)

      candidates =
        for row <- threads(),
            only == nil or MapSet.member?(only, row["id"]),
            candidate?(row, now),
            do: row

      # The host plugin gates the wakes' holds read, once for the whole sweep.
      gates =
        if resolved(settings, nil, %{}).wakes,
          do: Wakes.host_gates_of(Enum.flat_map(candidates, &(&1["pullRequests"] || []))),
          else: %{}

      rules = &resolved(settings, &1, gates)

      # Inactivity and synced links need no host; only threads with neither are looked up.
      lookups =
        for row <- candidates,
            not settle(row, nil, rules, now),
            Links.visible(row["pullRequests"] || []) == [],
            do: row

      if lookups != [], do: look_up(lookups, rules, now)
    end

    state
  rescue
    error ->
      Logger.warning("automatic thread settlement sweep failed: #{Exception.message(error)}")
      state
  end

  # Settles each of `rows` from its recorded pull request or its branch's. A failed
  # lookup holds back only the threads that needed it. Each project's remote is read
  # once a sweep, so a thread whose branch has no pull request costs only the cached
  # branch answer.
  defp look_up(rows, rules, now) do
    refs = for row <- rows, ref = summary_ref(row), uniq: true, do: ref

    # One just seen merged is not asked about again.
    merged = guarded(rows, %{}, fn -> HalC2.PullRequests.merged(refs) end)
    asked = refs -- Map.keys(merged)

    summaries =
      if asked == [],
        do: merged,
        else:
          Map.merge(
            merged,
            guarded(rows, %{}, fn -> HalC2.PullRequests.summaries(asked, checks: false) end)
          )

    projects =
      for row <- rows,
          row["branch"] != nil,
          id = row["projectId"],
          uniq: true,
          into: %{},
          do: {id, guarded([row], nil, fn -> checkout(id) end)}

    rows
    |> Task.async_stream(
      fn row ->
        guarded([row], false, fn ->
          settle_looked_up(row, projects[row["projectId"]], summaries, rules, now)
        end)
      end,
      max_concurrency: 8,
      timeout: :infinity,
      ordered: false
    )
    |> Stream.run()
  end

  defp settle_looked_up(row, checkout, summaries, rules, now) do
    pull_request =
      case summary_ref(row) do
        nil ->
          branch_pull_request(row, checkout, [])

        ref ->
          # Not answered, or the read failed (`{:error, _}`): nothing to settle from.
          with %{} = summary <- summaries[ref] do
            summary
            |> Map.take(~w(number state mergedAt closedAt))
            |> reused_branch(row, checkout, rules, now)
          else
            _ -> nil
          end
      end

    pull_request != nil and settle(row, pull_request, rules, now)
  end

  # A legacy link no reader can read (`Links.legacy_link/1`) is not asked about: the
  # branch's pull request is.
  defp summary_ref(row) do
    with %{} = key <-
           Links.legacy_link(row["linkedPullRequest"]) ||
             Links.legacy_link(row["branchPullRequest"]),
         do: Map.take(key, ~w(host repository number))
  end

  # A finished pull request that would settle the thread, unless its branch now shows an
  # open one in the project's repository: the branch was used again. A held open answer
  # is trusted, unless it is this very pull request from before it finished; anything else
  # is asked fresh, once, as the thread is about to settle.
  defp reused_branch(%{"state" => state} = finished, row, checkout, rules, now)
       when state != "open" do
    with true <- row["branch"] != nil,
         true <- settled_at(row, finished, now, rules.(row["projectId"])) != nil,
         %{"state" => "open"} = open <-
           open_or_nil(branch_pull_request(row, checkout, []), finished["number"]) ||
             branch_pull_request(row, checkout, fresh: true) do
      open
    else
      _ -> finished
    end
  end

  defp reused_branch(pull_request, _row, _checkout, _rules, _now), do: pull_request

  defp open_or_nil(%{"state" => "open", "number" => number} = pull_request, finished)
       when number != finished,
       do: pull_request

  defp open_or_nil(_, _), do: nil

  # A live project's sidebar row and its remote, or nil.
  defp checkout(project_id) do
    with {"project", %{"workspaceRoot" => root} = project} when is_binary(root) <-
           HalC2.Shell.row(node(), project_id),
         nil <- project["deletedAt"] do
      {project, HalC2.PullRequests.Discovery.remote(root)}
    else
      _ -> nil
    end
  end

  # The pull request of the thread's branch, read where discovery reads it: its worktree,
  # or the project folder once the worktree is gone or no longer a checkout. Nil when there
  # is none, the project is not a GitHub checkout, or it cannot be read.
  defp branch_pull_request(row, checkout, opts) do
    with branch when is_binary(branch) <- row["branch"],
         {project, %{kind: "github"} = remote} <- checkout,
         worktree = row["worktreePath"],
         root = project["workspaceRoot"],
         cwd = if(worktree && File.exists?(Path.join(worktree, ".git")), do: worktree, else: root),
         {:ok, %{} = pull_request} <-
           HalC2.PullRequests.Discovery.branch_pull_request(project, remote, cwd, branch, opts) do
      pull_request
    else
      _ -> nil
    end
  end

  defp guarded(rows, fallback, fun) do
    fun.()
  rescue
    error -> skipped(rows, Exception.message(error), fallback)
  catch
    :exit, reason -> skipped(rows, inspect(reason), fallback)
  end

  defp skipped(rows, reason, fallback) do
    ids = Enum.map_join(rows, ", ", & &1["id"])
    Logger.warning("automatic settlement skipped for #{ids}: #{reason}")
    fallback
  end

  # `rules` gives a project's settling rules (`resolved/3`).
  defp settle(row, pull_request, rules, now) do
    case settled_at(row, pull_request, now, rules.(row["projectId"])) do
      nil ->
        false

      settled_at ->
        command = %{
          "type" => "thread.auto-settle",
          "commandId" => "server:auto-settle:#{row["id"]}:#{HalC2.Environment.uuid4()}",
          "threadId" => row["id"],
          "snapshotAt" => row["updatedAt"],
          "settledAt" => settled_at
        }

        case HalC2.Orchestration.dispatch(command) do
          {:ok, _} ->
            true

          {:error, reason} ->
            Logger.info("automatic settlement skipped for #{row["id"]}: #{inspect(reason)}")
            true
        end
    end
  end

  @doc """
  Whether the thread of sidebar row `row` settles on its own now, by the current
  settings, from its synced links; a thread without links is not looked up. `gates`
  are its links' host plugin gates (`HalC2.PullRequests.Wakes.host_gates_of/1`), read
  by the caller beforehand, so this stays pure inside a stream transaction.
  """
  def settles_now?(row, gates) do
    rules = resolved(HalC2.Settings.settings(), row["projectId"], gates)
    settled_at(row, nil, System.system_time(:millisecond), rules) != nil
  end

  @doc """
  When a thread settles, as an ISO time, or nil (`resolveAutoSettlementAt`), by `rules`
  (`%{on_merge, after_days, keep, wakes, gates}`, see `resolved/3`). `pull_request`
  (`%{"state", "mergedAt", "closedAt"}`) stands in for a thread without visible links;
  linked threads decide from their snapshots. A link not synced yet, or merged or closed
  with no time from its host yet (`HalC2.Projection.PullRequests.untimed?/1`), holds the
  thread, so no other link's time and no inactivity settles it first; an
  open one holds back settling on a merge or close, and inactivity too while the user
  keeps threads with a pull request (`sidebarAutoSettleKeepPullRequests`, upstream #24617).
  A close the wakes (`rules.wakes`) are still to tell the agent of
  (`HalC2.PullRequests.Wakes.untold_close?/2`, by the host plugin gates in `rules.gates`)
  holds back settling on it the same way: the thread settles once the agent's turn for
  it ends. A merge does not: work the
  thread still waits on, its checks or the agent's own wait on CI after it, holds it
  only as background work the agent marked (`candidate?/2`), never by the merged pull
  request's own pending checks (upstream #26395, #33214).
  """
  def settled_at(row, pull_request, now, rules) do
    visible = Links.visible(row["pullRequests"] || [])
    links = Enum.reject(visible, &record?/1)

    if Enum.any?(links, &(&1["snapshot"] == nil or Links.untimed?(&1["snapshot"]))) do
      nil
    else
      pull_request =
        cond do
          Enum.any?(links, &(&1["snapshot"]["state"] == "open")) ->
            nil

          Map.get(rules, :wakes, false) and
            not Wakes.stopped?(row) and
              Enum.any?(links, &Wakes.untold_close?(&1, Map.get(rules, :gates, %{}))) ->
            nil

          links == [] ->
            pull_request

          true ->
            links
            |> Enum.reduce(&if(terminal_at(&1) > terminal_at(&2), do: &1, else: &2))
            |> Map.get("snapshot")
        end

      # A thread nobody wrote in is as quiet as it has been since it was made.
      activity =
        latest(
          ~w(latestUserMessageAt latestRunRequestedAt latestRunStartedAt latestRunCompletedAt),
          row
        ) || epoch_ms(row["createdAt"])

      cond do
        not candidate?(row, now) ->
          nil

        pull_request && settles?(row, pull_request, rules.on_merge) ->
          (activity && iso(activity)) || row["createdAt"]

        rules.after_days == nil or activity == nil ->
          nil

        rules.keep and pull_request?(row, visible) ->
          nil

        activity < now - rules.after_days * @day ->
          iso(activity)

        true ->
          nil
      end
    end
  end

  # A link made after its pull request merged or closed records work the thread did
  # (an agent linking the pull requests it merged), not the thread's own work shipping,
  # so it does not settle it (upstream #18232). One the thread opened itself is its
  # work, however late discovery linked it.
  defp record?(link) do
    snapshot = link["snapshot"] || %{}
    linked_at = epoch_ms(link["linkedAt"])

    link["source"] != "created" and snapshot["state"] in ["merged", "closed"] and
      linked_at != nil and terminal_at(link) in 0..(linked_at - 1)//1
  end

  defp pull_request?(row, links),
    do: links != [] or row["branchPullRequest"] != nil or row["linkedPullRequest"] != nil

  # A link's merge or close time; one without sorts first.
  defp terminal_at(link) do
    snapshot = link["snapshot"] || %{}
    at = if snapshot["state"] == "merged", do: snapshot["mergedAt"], else: snapshot["closedAt"]
    epoch_ms(at) || -1
  end

  defp settles?(row, pull_request, on_merge) do
    state = pull_request["state"]
    at = if state == "merged", do: pull_request["mergedAt"], else: pull_request["closedAt"]
    # The last message the user wrote: a turn an agent's wake started (a background
    # command ending, a pull request's news) is not the user coming back (upstream #15388).
    anchor = latest(~w(createdAt latestUserAuthoredMessageAt), row)
    closed_at = epoch_ms(at)

    (state == "closed" or (state == "merged" and on_merge)) and closed_at != nil and
      anchor != nil and closed_at >= anchor
  end

  @doc "Whether a thread may settle at all (`isAutoSettlementCandidate`)."
  def candidate?(row, now), do: blocker(row, now) == nil

  @doc """
  Why a thread may not settle now, in words, or nil when it may: the one list
  of blockers both automatic settlement and the answers that report settlement
  (`HalC2.Mcp.Tools`) read, so the two cannot disagree.
  """
  def blocker(row, now) do
    cond do
      row["archivedAt"] != nil -> "archived"
      row["settledOverride"] == "settled" -> "already settled"
      row["settledOverride"] != nil -> "kept active by the user"
      row["autoSettleDisabledAt"] != nil -> "auto-settle is turned off for it"
      row["pinnedAt"] != nil -> "pinned"
      row["pendingRuntimeRequest"] != nil -> "waiting on the user"
      row["activityRunStatus"] != nil -> "has a run in progress"
      (row["pendingBackgroundTasks"] || []) != [] -> "has background work"
      queued_turn_start?(row, now) -> "a message is waiting for its run"
      snoozed?(row, now) -> "snoozed"
      true -> nil
    end
  end

  @doc """
  Whether sidebar row `row` is still parked by its snooze at `now` (ms): snoozed until
  a later time, and nothing since needs the user. The agent waiting on them (an
  approval, a question asked after the snooze) wakes it early, and so does a run that
  began and failed after the snooze. A run that began before the snooze ending later
  (a late failure) does not, nor one that finished, was interrupted or cancelled: the
  work ending is the agent working on, not news for the user (upstream #22202), and a
  stop is the user's own doing. Waking leaves the snooze fields be; a row with them and not snoozed is
  woke. Settlement (`blocker/2`) and the MCP thread tools read it.
  """
  def snoozed?(row, now) do
    until = epoch_ms(row["snoozedUntil"])
    snoozed_at = epoch_ms(row["snoozedAt"])
    completed = epoch_ms(row["latestRunCompletedAt"])
    began = epoch_ms(row["latestRunStartedAt"] || row["latestRunRequestedAt"])

    failed_after_snooze? =
      snoozed_at != nil and completed != nil and completed > snoozed_at and
        (began == nil or began > snoozed_at) and row["status"] == "failed"

    # A provider's token refresh is answered by a client, not the user: the clients and
    # alerts read it so too. A question the user snoozed over waits in the thread; a
    # newer one wakes it (upstream #20058).
    request = row["pendingRuntimeRequest"]

    asked = request && epoch_ms(request["createdAt"])

    snoozed_over? =
      request["kind"] == "user_input" and snoozed_at != nil and asked != nil and
        asked <= snoozed_at

    needs_user? =
      (request != nil and request["kind"] != "auth_refresh" and not snoozed_over?) or
        failed_after_snooze? or (row["status"] == "failed" and snoozed_at == nil)

    until != nil and until > now and not needs_user?
  end

  @doc """
  Whether the newest user message of sidebar row `row` still waits, at `now` (ms),
  for the run that takes it: no run requested, started or completed since, within
  two minutes either way of now (a client's clock may be off; older or further ahead
  is stale), and its session has not failed. Manual settling (`HalC2.Orchestration`)
  and automatic settling both read it.
  """
  def queued_turn_start?(row, now) do
    message = epoch_ms(row["latestUserMessageAt"])

    cond do
      message == nil or row["status"] == "failed" ->
        false

      abs(now - message) > @queued_turn_grace ->
        false

      row["latestRunId"] == nil ->
        true

      true ->
        ~w(latestRunRequestedAt latestRunStartedAt latestRunCompletedAt)
        |> Enum.map(&epoch_ms(row[&1]))
        |> Enum.all?(&(&1 == nil or &1 < message))
    end
  end

  defp latest(fields, row) do
    case for(field <- fields, ms = epoch_ms(row[field]), do: ms) do
      [] -> nil
      times -> Enum.max(times)
    end
  end

  # The settling rules for a project, its overrides winning when set: `on_merge`,
  # `after_days` (nil for never) and `keep`, whether inactivity spares a thread with a
  # pull request; `wakes`, whether a close is told before it settles, by the host
  # plugin `gates` read beforehand.
  defp resolved(settings, project_id, gates) do
    override = get_in(settings, ["projectSettingsOverrides", project_id]) || %{}
    value = &Map.get(override, &1, Map.get(settings, &1, &2))

    %{
      on_merge: value.("sidebarAutoSettleOnMerge", true) != false,
      after_days: value.("sidebarAutoSettleAfterDays", @default_after_days),
      keep: value.("sidebarAutoSettleKeepPullRequests", false) == true,
      wakes:
        settings["pullRequestWakesEnabled"] != false and
          Application.get_env(:hal_c2, :auto_actions, true),
      gates: gates
    }
  end

  defp configured?(settings) do
    %{on_merge: on_merge, after_days: after_days} = resolved(settings, nil, %{})

    on_merge or after_days != nil or
      Enum.any?(Map.values(settings["projectSettingsOverrides"] || %{}), fn entry ->
        entry["sidebarAutoSettleOnMerge"] == true or entry["sidebarAutoSettleAfterDays"] != nil
      end)
  end

  # Everything settlement reads from the settings, so other edits do not start a sweep:
  # turning the wakes off releases a thread held for a close they were to tell.
  defp settings_key(settings) do
    overrides =
      for {project, entry} <- settings["projectSettingsOverrides"] || %{},
          touched = Map.take(entry, @rule_keys),
          touched != %{},
          do: {project, touched}

    {Map.take(settings, ["pullRequestWakesEnabled" | @rule_keys]), Enum.sort(overrides)}
  end
end
