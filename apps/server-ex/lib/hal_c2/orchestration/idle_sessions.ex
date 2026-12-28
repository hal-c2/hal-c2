defmodule HalC2.Orchestration.IdleSessions do
  @moduledoc """
  Stops provider processes (Codex app-servers, Claude and ACP agents) that have sat
  idle: after 30 minutes without a turn, or up to 4 hours while the provider still has
  background tasks running, counted from the last progress a subagent (or a Claude
  workflow, recorded as one) reported. The session is marked stopped and the next run
  starts it again, resuming the provider's thread
  (`HalC2.Orchestration.release_session/3`).

  A check runs every few minutes over the threads that have a live process. The same
  check ends a started run that no process drives any more (its provider's session
  stopped without ending it, leaving only the run's record), so the send fails
  explicitly and the thread takes its next message. And it settles the delegated task of
  a subagent thread no process drives that went quiet without its task hearing (a
  report lost or given up on: `HalC2.Orchestration.Delegation.settle_if_quiet/1`), ending
  first the background work its gone process left marked running
  (`HalC2.Orchestration.Recovery.end_orphaned_work/1`).

  It also holds the marks of sessions to stop once their turn ends (`mark/3`): a
  session whose secrets changed while its thread was mid-turn
  (`HalC2.Orchestration.release_instances/2`), stopped by the turn's end or by the
  next turn's start, whichever comes first. A mark names the thread's runtimes as
  they were; it carries no secret.

  As it unloads the Codex session of a delegated task that finished and that the user
  never took up, it has Codex archive the conversation, so these do not pile up among
  Codex's recent ones (`HalC2.Orchestration.Delegation.laid_aside?/1`).
  """

  use GenServer

  require Logger

  @registries [
    HalC2.Codex.Registry,
    HalC2.Claude.Registry,
    HalC2.Acp.Registry,
    HalC2.Pi.Registry,
    HalC2.Muse.Registry
  ]

  @marks __MODULE__.Marks

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Marks the thread's sessions that `pids` run to stop with `reason` once its turn ends
  (`marked/1`). A thread holds one mark: marking it again replaces it with one that names
  the runtimes still alive of the last too, another provider's say. Returns the mark, for
  `unmark/1`. Nothing is marked while this server is down.
  """
  def mark(thread_id, pids, reason) do
    old = :ets.lookup(@marks, thread_id)
    left = for {_, _, pids, _} <- old, pid <- pids, Process.alive?(pid), do: pid
    mark = {thread_id, make_ref(), Enum.uniq(pids ++ left), reason}

    # Only over the mark read: one another caller put there meanwhile is read again.
    marked? =
      case old do
        [] -> :ets.insert_new(@marks, mark)
        [old] -> :ets.select_replace(@marks, [{old, [], [{:const, mark}]}]) == 1
      end

    if marked?, do: mark, else: mark(thread_id, pids, reason)
  rescue
    ArgumentError -> nil
  end

  @doc "Takes back `mark`, unless the thread was marked again since or the mark was taken back."
  def unmark(nil), do: :ok

  def unmark(mark) do
    :ets.delete_object(@marks, mark)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The thread's mark, for `unmark/1` once its session stopped, or nil. It stays until
  then, so every turn start and turn end that looks finds it (`mark/3`'s pids still
  alive run the session it was for; none alive means it stopped for another reason).
  One ETS lookup: a turn start asks it every time.
  """
  def marked(thread_id) do
    case :ets.lookup(@marks, thread_id) do
      [mark] -> mark
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Releases every idle session now; returns the released thread ids."
  def check, do: GenServer.call(__MODULE__, :check, :timer.minutes(1))

  @impl true
  def init(nil) do
    marks()
    schedule()
    {:ok, nil}
  end

  # The marks outlive a crash of this server in the root heir (`HalC2.Heir`).
  defp marks do
    if HalC2.Heir.claim(HalC2.Heir, [@marks]) == [],
      do: :ets.new(@marks, [:named_table, :public, :set] ++ HalC2.Heir.option(HalC2.Heir))
  end

  # A server upgraded in place makes the table its init would have.
  @impl true
  def code_change(_old, state, _extra) do
    if :ets.whereis(@marks) == :undefined, do: marks()
    {:ok, state}
  end

  @impl true
  def handle_call(:check, _from, state), do: {:reply, release_idle(), state, :hibernate}

  @impl true
  def handle_info(:check, state) do
    release_idle()
    schedule()
    {:noreply, state, :hibernate}
  end

  defp schedule do
    case Application.get_env(:hal_c2, :idle_session_check_ms, :timer.minutes(5)) do
      nil -> :ok
      ms -> Process.send_after(self(), :check, ms)
    end
  end

  # Runs of this MC's threads that started, and that neither a provider process nor
  # anything else drives. Each thread is checked on its own (`guarded/2`): one too
  # busy to answer is left to the next check, not the end of this one (hal-c2#541).
  defp end_abandoned do
    for {{_mc, thread_id}, {"thread", %{"activeRunId" => run_id}}} <-
          HalC2.Shell.query(mc: :local, kind: "thread", present: "activeRunId"),
        is_binary(run_id) do
      guarded(thread_id, fn -> end_abandoned(thread_id, run_id) end)
    end
  end

  defp end_abandoned(thread_id, run_id) do
    run = thread_id |> HalC2.Streams.state() |> HalC2.StreamState.get("run") |> Map.get(run_id)

    if run != nil and run["status"] in ~w(running waiting) and not live?(thread_id) and
         not HalC2.Orchestration.TurnWatch.driven?(run_id) do
      HalC2.Orchestration.TurnWriter.abandon(
        thread_id,
        run_id,
        "failed",
        "The provider's session ended unexpectedly."
      )
    end
  end

  # Subagent threads of this MC with nothing running and no process, whose caller still
  # waits on a task (working, or its task item pending): the rest settled long ago.
  #
  # A caller that delegated many tasks keeps waiting long after most of them ended, so
  # its tasks are read once from the caller, and only a child whose task is still open
  # is checked. Checking every child read the child and copied the caller each time,
  # every check: a caller with hundreds of children kept all of them loaded for as
  # long as it waited. What the check still did for an ended task is done from the
  # rows: handing over a child's pull requests when it has some to hand over, and
  # whether the caller, itself a subagent, is now quiet.
  @doc false
  def settle_quiet_tasks do
    rows = HalC2.Shell.query(mc: :local, kind: "thread")
    by_id = Map.new(rows, fn {{_mc, id}, {"thread", row}} -> {id, row} end)

    rows
    |> Enum.flat_map(fn
      {{_mc, thread_id},
       {"thread", %{"lineage" => %{"relationshipToParent" => "subagent"} = lineage} = row}} ->
        parent_id = lineage["parentThreadId"]

        if row["activeRunId"] == nil and row["deletedAt"] == nil and
             waiting?(by_id[parent_id]) and not live?(thread_id),
           do: [{parent_id, {thread_id, row}}],
           else: []

      _ ->
        []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.each(fn {parent_id, children} ->
      guarded(parent_id, fn -> settle_children(parent_id, by_id[parent_id], children) end)
    end)
  end

  defp settle_children(parent_id, parent, children) do
    open = HalC2.Orchestration.Delegation.open_tasks(parent_id)

    for {child_id, row} <- children do
      cond do
        MapSet.member?(open, child_id) ->
          guarded(child_id, fn ->
            # Work it owes went with its process (hal-c2#525); a monitor it never
            # marked does not hold the task, so it is not cut short for it.
            if Enum.any?(
                 row["runningBackgroundTasks"] || [],
                 &HalC2.Orchestration.Delegation.owed_work?/1
               ),
               do: HalC2.Orchestration.Recovery.end_orphaned_work(child_id)

            # A result it would not take when it came is owed to it still.
            HalC2.Orchestration.Delegation.flush_pending(child_id)
            HalC2.Orchestration.Delegation.settle_if_quiet(child_id)
          end)

        HalC2.Projection.PullRequests.visible(row["pullRequests"] || []) != [] ->
          guarded(child_id, fn ->
            HalC2.Orchestration.Delegation.hand_over_pull_requests(child_id)
          end)

        true ->
          :ok
      end
    end

    if match?(%{"lineage" => %{"relationshipToParent" => "subagent"}}, parent) and
         not live?(parent_id),
       do: guarded(parent_id, fn -> HalC2.Orchestration.Delegation.settle_if_quiet(parent_id) end)
  end

  # A thread whose check fails is left to the next check: it neither
  # stops the others' checks nor the sessions' release.
  defp guarded(thread_id, fun) do
    fun.()
  catch
    kind, reason ->
      Logger.warning(
        "idle check of #{thread_id} failed: #{Exception.format(kind, reason, __STACKTRACE__)}"
      )
  end

  defp waiting?(nil), do: false
  defp waiting?(row), do: row["activeRunId"] != nil or (row["pendingBackgroundTasks"] || []) != []

  @doc false
  # A provider process of the thread is still up: its run is its own to end.
  def live?(thread_id) do
    Enum.any?(
      @registries,
      # A registry forgets a process that ended a moment after it ends.
      &(Process.whereis(&1) != nil and
          Enum.any?(Registry.lookup(&1, thread_id), fn {pid, _} -> Process.alive?(pid) end))
    )
  end

  defp release_idle do
    end_abandoned()
    drop_stale_marks()
    settle_quiet_tasks()
    now = System.system_time(:millisecond)
    idle_ms = Application.get_env(:hal_c2, :session_idle_ms, :timer.minutes(30))
    pinned_ms = Application.get_env(:hal_c2, :session_max_pin_ms, :timer.hours(4))

    for registry <- @registries,
        Process.whereis(registry) != nil,
        thread_id <- Registry.select(registry, [{{:"$1", :_, :_}, [], [:"$1"]}]),
        row <- [HalC2.Shell.row(node(), thread_id)],
        idle?(row, now, idle_ms, pinned_ms),
        unload(registry, thread_id, row, now - pinned_ms) == :ok,
        uniq: true,
        do: thread_id
  end

  # The row does not say when a subagent the thread's process still runs last reported, so
  # a thread that is otherwise due is asked, as its release commits: one that reported
  # after `since` is still at work, however late the report came (and is not laid aside:
  # it owes that work). One too busy to answer is left to the next check.
  defp unload(registry, thread_id, row, since) do
    reported? = if at_work?(row), do: &(last_report(&1) > since), else: fn _state -> false end

    if registry == HalC2.Codex.Registry do
      guarded(thread_id, fn ->
        if HalC2.Orchestration.Delegation.laid_aside?(thread_id),
          do: HalC2.Codex.ThreadRuntime.archive(thread_id)
      end)
    end

    HalC2.Orchestration.release_session(thread_id, nil, reported?)
  catch
    :exit, _ -> :busy
  end

  # A mark whose runtimes are all gone has nothing left to stop.
  defp drop_stale_marks do
    for {_, _, pids, _} = mark <- :ets.tab2list(@marks),
        not Enum.any?(pids, &Process.alive?/1),
        do: :ets.delete_object(@marks, mark)
  end

  # A deleted thread's process has nothing to wait for either.
  defp idle?({"thread", %{"deletedAt" => deleted}}, _now, _idle_ms, _pinned_ms)
       when is_binary(deleted),
       do: true

  defp idle?({"thread", row}, now, idle_ms, pinned_ms) do
    quiet = now - last_activity(row)

    row["activeRunId"] == nil and row["pendingRuntimeRequest"] == nil and
      quiet >= if(at_work?({"thread", row}), do: pinned_ms, else: idle_ms)
  end

  # A process with no thread row (a deleted thread) has nothing to wait for.
  defp idle?(nil, _now, _idle_ms, _pinned_ms), do: true
  defp idle?(_other, _now, _idle_ms, _pinned_ms), do: false

  # Work the agent left running in the process of a thread, held or not (a dev server,
  # say); a row stored before `runningBackgroundTasks` listed all of it as pending.
  defp at_work?({"thread", %{"deletedAt" => deleted}}) when is_binary(deleted), do: false

  defp at_work?({"thread", row}),
    do: (row["runningBackgroundTasks"] || row["pendingBackgroundTasks"] || []) != []

  defp at_work?(nil), do: false

  defp last_activity(row) do
    ~w(createdAt latestUserMessageAt latestRunRequestedAt latestRunStartedAt latestRunCompletedAt)
    |> Enum.map(&row[&1])
    |> latest()
  end

  # When a subagent the thread's process still runs last reported, 0 with none.
  defp last_report(state) do
    for(
      %{"origin" => "provider_native", "status" => "running", "updatedAt" => at} <-
        HalC2.StreamState.list(state, "subagent"),
      do: at
    )
    |> latest()
  end

  defp latest(times) do
    times
    |> Enum.flat_map(fn at ->
      with at when is_binary(at) <- at,
           {:ok, time, _} <- DateTime.from_iso8601(at) do
        [DateTime.to_unix(time, :millisecond)]
      else
        _ -> []
      end
    end)
    |> Enum.max(fn -> 0 end)
  end
end
