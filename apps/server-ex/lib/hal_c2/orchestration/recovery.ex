defmodule HalC2.Orchestration.Recovery do
  @moduledoc """
  Settles turns an MC was running when it stopped. A provider program that outlived
  the MC and checkpointed the run its thread is on (`HalC2.Subprocess.Durable`) goes
  on: `continue/0` connects its runtime to it and the thread is not touched. Any
  other is killed, here or by `HalC2.Subprocess.Orphans`, so every run still active on
  the rest of this MC's threads is ended as interrupted, with its items, prompts, and
  provider thread; otherwise the thread would stay "running" and refuse its next message.

  A run the MC accepted but never handed to its provider goes back to the
  front of the queue instead, and `continue/0` starts it once, the way an effect
  outbox replays pending provider work.

  Work a provider left running in the background after its turn (a subagent, a
  background command) died with the process too, and is ended the same way; a thread
  that had finished its turn is then told what background work the restart ended
  (`continue/0`), where its project continues threads after a restart. A
  task the thread delegated runs in its own thread and is left to settle when
  that ends (`Delegation.finished/3`); one whose child had already stopped without
  telling it settles now (`Delegation.reconcile/2`), and one whose child this boot
  interrupted settles once `continue/0` has seen whether the child goes on. A child
  that ended its turn to wait on background work the restart ended did not finish
  its task: one nothing continues reports it interrupted (`cut_off?/1`).

  A caller that was still owed a result, or word of a child's held queue, when the MC
  stopped gets it from `continue/0` (`Delegation.flush_pending/1`).

  Only threads whose sidebar row shows an active run, an open request, background work
  or a task it delegated that is not over (`owedResults`) are opened, with the children
  of those tasks.
  An MC killed outright leaves rows behind its log, so those are made again first
  (`catch_up/0`): what is settled here, and what a client is first sent, is what the log
  says. A live upgrade does not run this; its streams go on and write their own rows.

  A clean stop settles the same way as it goes (`shut_down/0`, from
  `HalC2.Orchestration.Recovery.Shutdown`), once the runtimes have stopped, so no thread
  is left running while the MC is down; what it would have continued is kept for the
  next boot. Work a restart or a shutdown cut off says which ended it (`statusDetail`).
  """

  require Logger

  alias HalC2.Orchestration.{Entities, NativeSubagent, SelectionChange}
  alias HalC2.{Patch, StreamState}
  alias HalC2.Projection.BackgroundWork
  alias HalC2.Subprocess.Durable

  @active_runs ~w(preparing queued starting running waiting)
  @active ~w(pending preparing queued starting running waiting active)
  # Turn items of work a provider can leave running after its turn (`BackgroundWork`).
  @background ~w(command_execution dynamic_tool subagent)
  # The longest label a continuation names background work by (`label/1`).
  @label_length 160
  @cut_off "Cancelled because the server "
  # Background work whose provider process went away without ending it (`end_orphaned_work/1`).
  @orphaned "Cancelled because the provider's process stopped before the work completed."
  @running ~w(preparing starting running)
  # What a clean stop, or a boot, settled and `continue/0` has still to act on: a stop
  # before it leaves it to the next boot.
  @shut_down_key "recovery:shutdown"
  # Threads and projects made in the moment before a crash, whose first row was still due.
  @crash_missing 100

  # How a note that names cut-off subagents ends, after its "None" or "No subagent …".
  @resume "will report back on its own: resume each one you still need, and wait for it again"

  # What a turn a restart cut short is continued with. A command it started may have
  # finished or still be running, and an agent told only to continue ran a deploy
  # or push a second time (upstream #27836).
  @continue_text "Continue where you left off. Your last turn was cut short, so a command or " <>
                   "other action it started may have finished or may still be running. Before " <>
                   "you repeat one that changes state, confirm it did not take effect and is not " <>
                   "still running; if you cannot tell, say so instead of repeating it."

  # What the timeline says of a continuation (`continuation_command/4`).
  @resumed_turn "HAL-C2 restarted and resumed this turn"
  @ended_background "HAL-C2 restarted and stopped background work"

  @doc false
  # Settles before the MC takes requests, so no client sees a stale "running".
  def start_link do
    run()
    :ignore
  end

  @doc """
  Settles every interrupted turn on this MC; returns the threads touched. Runs
  that could go on are kept for `continue/0`.
  """
  def run do
    leaving(false)
    unreadable = catch_up()
    HalC2.PersistentTerm.put({__MODULE__, :unreadable}, unreadable)
    survivors = reattachable()
    HalC2.PersistentTerm.put({__MODULE__, :survivors}, survivors)
    rows = own_rows()

    threads = active_threads(rows, Map.keys(survivors))
    left = for {thread_id, _} = entry <- kept(), thread_id not in unreadable, do: entry

    # Each may have cut short a task of its caller, whose own row need not show it: its
    # program outlived the stop, or the turn that delegated was rolled back.
    cut = Enum.uniq(threads ++ Enum.map(left, &elem(&1, 0)))

    delegating =
      Enum.uniq(cut ++ Enum.flat_map(cut, &delegator/1) ++ owed(rows))
      |> Enum.filter(&readable?/1)

    HalC2.PersistentTerm.put({__MODULE__, :delegating}, delegating)

    # Before any run is interrupted: a child still running when the MC stopped is not
    # one that ended, and `continue/0` may resume it to report as it should. A caller
    # whose program goes on still works, and hears of all its tasks from `continue/0`.
    reconciled = reconcile_ended(delegating -- Map.keys(survivors))
    # Should the MC stop while it settles them.
    keep(for thread_id <- cut, do: {thread_id, nil})

    settled =
      for thread_id <- threads,
          {count, what} = settle(thread_id),
          count = count + Map.get(reconciled, thread_id, 0),
          count > 0 or what == :requeued,
          do: {thread_id, what}

    # A thread settled again here (its program survived the stop but not the boot)
    # goes by what this boot found.
    settled =
      for {thread_id, what} = entry <- keep(settled),
          thread_id not in unreadable,
          what != nil or entry in settled,
          do: entry

    # Their sidebar rows too, or a client connecting right away would see "running".
    for {thread_id, _} <- settled, do: HalC2.Streams.flush_shell(thread_id)

    HalC2.PersistentTerm.put(
      {__MODULE__, :continuable},
      for({thread_id, %{} = run} <- settled, do: {thread_id, run})
    )

    HalC2.PersistentTerm.put(
      {__MODULE__, :requeued},
      for({thread_id, :requeued} <- settled, do: thread_id)
    )

    HalC2.PersistentTerm.put(
      {__MODULE__, :background},
      for({thread_id, {:background, run, commands}} <- settled, do: {thread_id, run, commands})
    )

    if settled != [], do: Logger.info("settled interrupted turns in #{length(settled)} threads")
    close_stale_questions(rows)
    Enum.map(settled, &elem(&1, 0))
  end

  # The threads whose questions asked in the background stayed open after the user wrote
  # to them, from before a message closed them, close them now
  # (`Orchestration.close_stale_questions/2`). Only a row showing a pending request can
  # have one, so no other stream is read. Its `latestUserAuthoredMessageAt` is not asked
  # for: it is read from memory, and the message the user wrote may have gone cold.
  defp close_stale_questions(rows) do
    closed =
      for {thread_id, row} <- rows,
          is_map(row["pendingRuntimeRequest"]),
          count =
            HalC2.Streams.transact(thread_id, :thread, fn state ->
              changes = HalC2.Orchestration.close_stale_questions(state, thread_id)
              {changes, length(changes)}
            end),
          count > 0 do
        HalC2.Streams.flush_shell(thread_id)
        thread_id
      end

    if closed != [],
      do: Logger.info("closed questions answered by a later message in #{length(closed)} threads")
  end

  # The streams this boot could not read (`catch_up/0`): nothing in them can be settled,
  # and they are left out rather than stop the boot.
  defp unreadable, do: :persistent_term.get({__MODULE__, :unreadable}, [])

  # Whether a caller's tasks can be settled, which reads the threads they run in too.
  defp readable?(caller) do
    unreadable() == [] or
      (caller not in unreadable() and
         not Enum.any?(
           StreamState.list(HalC2.Streams.state(caller), "subagent"),
           &(&1["childThreadId"] in unreadable())
         ))
  end

  # Makes the sidebar rows an MC killed outright left behind its log, before they are read
  # or served. Returns the streams that could not make theirs. A thread it had only just
  # made has no row at all; the shell makes missing ones too, but in the background, and
  # logs those it cannot. More of them than a crash can leave are a store from before rows
  # were kept, which boot does not wait for.
  defp catch_up do
    path = HalC2.Store.path()
    {behind, missing} = HalC2.Store.stale_shell(path)
    missing = if length(missing) > @crash_missing, do: [], else: missing

    if behind ++ missing == [] do
      []
    else
      unfinished = HalC2.Import.PreviousInstall.unfinished(path)
      stale = for id <- behind ++ missing, id not in unfinished, do: id
      failed = HalC2.Shell.remake(stale)
      for {id, reason} <- failed, id in behind, do: HalC2.Shell.log_unmade(id, reason)

      if stale != [],
        do: Logger.info("made #{length(stale) - length(failed)} sidebar rows a crash left behind")

      Enum.map(failed, &elem(&1, 0))
    end
  end

  # This MC's sidebar rows of the threads that can be read, by thread id.
  defp own_rows,
    do:
      for(
        {{_mc, thread_id}, {"thread", row}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        thread_id not in unreadable(),
        do: {thread_id, row}
      )

  # The threads (of `rows`) here that delegated a task that is not over for them.
  defp owed(rows) do
    for {thread_id, %{"owedResults" => true} = row} <- rows,
        row["archivedAt"] == nil and row["deletedAt"] == nil and row["movedTo"] == nil,
        do: thread_id
  end

  # This MC's threads (of `rows`) whose sidebar row shows an active run, background work,
  # a question or approval still open or a Pi extension's status, but those in `except`. OpenCode asks between turns
  # too, when its background work wakes it, and waits for the answer with no run active.
  defp active_threads(rows, except) do
    for {thread_id, row} <- rows,
        thread_id not in except,
        # `status` is the latest run's, so a cancelled queued run can hide a running
        # one behind it; `activityRunStatus` is the latest active run's. A row stored
        # before `runningBackgroundTasks` listed all background work as pending.
        row["status"] in @active_runs or row["activityRunStatus"] != nil or
          is_map(row["pendingRuntimeRequest"]) or row["extensionStatuses"] == true or
          (row["runningBackgroundTasks"] || row["pendingBackgroundTasks"] || []) != [],
        do: thread_id
  end

  @doc """
  Settles, at a clean stop and once the provider runtimes have stopped, the turns of
  threads whose program does not outlive the MC, saying the shutdown ended them. What
  `continue/0` would do for them is kept for the next boot's `run/0`.
  """
  def shut_down do
    going_on = for {thread_id, %{snapshot: %{}}} <- Durable.survivors_peek(), do: thread_id
    # The sidebar rows trail their streams by a flush; bring them up to date first.
    for stream_id <- Registry.select(HalC2.Streams.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}]),
        do: HalC2.Streams.flush_shell(stream_id)

    settled =
      for thread_id <- active_threads(own_rows(), going_on),
          # One still up (a service an update added stops before them) ends its own.
          not HalC2.Orchestration.IdleSessions.live?(thread_id),
          {count, what} = settle(thread_id, :shutdown),
          count > 0 or what == :requeued,
          do: {thread_id, what}

    for {thread_id, _} <- settled, do: HalC2.Streams.flush_shell(thread_id)

    if settled != [] do
      keep(settled)
      Logger.info("settled turns in #{length(settled)} threads before stopping")
    end

    :ok
  end

  defp encode({thread_id, what}) do
    case what do
      %{} = run ->
        %{"thread" => thread_id, "continue" => run}

      :requeued ->
        %{"thread" => thread_id, "requeued" => true}

      # "commands" for what an MC before monitors and subagents were named wrote too.
      {:background, run, work} ->
        %{"thread" => thread_id, "background" => run, "commands" => work}

      nil ->
        %{"thread" => thread_id}
    end
  end

  defp decode(%{"thread" => thread_id} = entry) do
    case entry do
      %{"continue" => %{} = run} ->
        {thread_id, run}

      %{"requeued" => true} ->
        {thread_id, :requeued}

      %{"background" => %{} = run, "commands" => commands} ->
        {thread_id, {:background, run, commands}}

      _ ->
        {thread_id, nil}
    end
  end

  # Adds what was settled (`{thread, what}`) to what `continue/0` has still to act on,
  # and returns it all. What an earlier stop would have done for a thread stands unless
  # this one found something else to do: `continue/0` checks it is still wanted.
  defp keep([]), do: kept()

  defp keep(settled) do
    before = Map.new(kept())
    all = Map.merge(before, Map.new(settled), fn _, before, now -> now || before end)
    :ok = HalC2.Store.put_meta(@shut_down_key, JSON.encode!(Enum.map(all, &encode/1)))
    Map.to_list(all)
  end

  defp kept do
    case HalC2.Store.meta(HalC2.Store.home_path(), @shut_down_key) do
      nil -> []
      text -> text |> JSON.decode!() |> Enum.map(&decode/1)
    end
  rescue
    e ->
      Logger.warning("could not read what the last stop settled: #{Exception.message(e)}")
      []
  end

  # Settles, waking nobody, the tasks of `callers` whose child had ended by itself.
  defp reconcile_ended(callers) do
    for thread_id <- callers, into: %{} do
      count = HalC2.Orchestration.Delegation.reconcile(thread_id)
      if count > 0, do: HalC2.Streams.flush_shell(thread_id)
      {thread_id, count}
    end
  end

  # The programs that can go on: alive, and last saved on the very run the thread is on.
  # A checkpoint from before its run started, or one that ran on after it ended,
  # would drive the wrong turn, so that program is killed and the turn settled.
  defp reattachable do
    Durable.survivors()
    |> Enum.filter(fn {thread_id, survivor} ->
      keep =
        thread_id not in unreadable() and Durable.attachable?(survivor.dir) and
          current?(thread_id, survivor.snapshot)

      unless keep, do: Durable.kill_dir(survivor.dir)
      keep
    end)
    |> Map.new()
  end

  defp current?(thread_id, snapshot) do
    runs = HalC2.Streams.state(thread_id) |> StreamState.list("run")

    running =
      runs
      |> Enum.filter(&(&1["status"] in ~w(preparing starting running waiting)))
      |> Enum.map(& &1["id"])

    saved =
      case snapshot.state[:turn] do
        %{ids: %{run: run}} -> [run]
        _ -> []
      end

    # A queued run with nothing ahead of it: the MC went before moving it on. Settling holds
    # it where the user can see, which a program left to go on would not do.
    waiting? =
      running == [] and Enum.any?(runs, &(&1["status"] == "queued" and &1["queueHeld"] != true))

    running == saved and not waiting?
  end

  @doc false
  # Connects before the MC takes requests; `continue/0` acts on what failed.
  def start_reattach do
    # Before the listener, so a page's agent asked after it is not the reconciliation's.
    HalC2.Space.PageAgent.boot()

    HalC2.PersistentTerm.put({__MODULE__, :failed}, reattach())
    :ignore
  end

  # Connects each survivor's runtime. One that cannot be connected to is killed and
  # settled as if it had not survived; returns what those settled to.
  defp reattach do
    survivors = :persistent_term.get({__MODULE__, :survivors}, %{})
    :persistent_term.erase({__MODULE__, :survivors})

    failed =
      for {thread_id, survivor} <- survivors,
          result = adopt(thread_id, survivor),
          result != :ok do
        Logger.warning("could not reattach to the program of #{thread_id}: #{inspect(result)}")
        Durable.kill_dir(survivor.dir)
        thread_id
      end

    # As `run/0` does for the threads it settles.
    callers = Enum.uniq(failed ++ Enum.flat_map(failed, &delegator/1))
    reconcile_ended(callers -- (Map.keys(survivors) -- failed))
    if failed != [], do: keep(for thread_id <- failed, do: {thread_id, nil})

    settled =
      for thread_id <- failed do
        {_count, what} = settle(thread_id)
        HalC2.Streams.flush_shell(thread_id)
        {thread_id, what}
      end

    if settled != [], do: keep(settled)
    settled
  end

  # A stop the earlier MC was watching when it went is watched again, for every provider:
  # its deadline went with that MC (hal-c2#3374).
  defp adopt(thread_id, survivor) do
    with :ok <- survivor.snapshot.runtime.adopt(thread_id, survivor),
         do: HalC2.Orchestration.rewatch_stops(thread_id)
  catch
    kind, reason -> {kind, reason}
  end

  @doc """
  Settles one thread's interrupted turn: `{entities changed, what}`, where `what` is
  the run that was mid-turn on a provider thread that can resume, `:requeued` for a
  run that goes back to the queue (a wake that never started is cancelled instead,
  and passed over), `{:background, run, work}` when the thread's
  turn had finished and only the work it left running in the background was
  ended (`run` is that turn's), or nil.

  The own threads of the provider's subagents it ends (`HalC2.Orchestration.NativeSubagent`)
  are settled with it: they have no run of their own, so no sidebar row shows them
  active for `run/0` to find.
  """
  def settle(thread_id, trigger \\ :restart) do
    capturing = capturing(thread_id)

    {count, what, children} =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        changes =
          changes(state, Entities.now(), trigger, capturing) ++
            unsent(state) ++
            note(state, thread_id, "The server") ++ HalC2.Pi.ExtensionStatus.ended(state)

        requeued? =
          going_on(state) != [] or
            Enum.any?(
              StreamState.list(state, "run"),
              &(unstarted?(state, &1) and not lost_wake?(state, &1) and not unsent?(state, &1))
            )

        what =
          cond do
            requeued? -> :requeued
            (latest_run(state) || %{})["id"] in capturing -> nil
            true -> continuable(state) || ended_background(state)
          end

        children =
          for %{"origin" => "provider_native", "childThreadId" => child} = subagent <-
                StreamState.list(state, "subagent"),
              subagent["status"] in @active and is_binary(child),
              child not in unreadable(),
              do: child

        {changes, {length(changes), what, children}}
      end)

    settled =
      for child <- children, {count, _} = settle(child, trigger), count > 0 do
        HalC2.Streams.flush_shell(child)
        count
      end

    {count + Enum.sum(settled), what}
  end

  # The transcript entries of the messages `changes/4` holds: they were never sent.
  defp unsent(state) do
    for run <- StreamState.list(state, "run"),
        unsent?(state, run),
        id = "turn-item:user:#{run["userMessageId"]}",
        StreamState.fetch(state, "turn-item", id),
        do: {"turn-item", id, Patch.delete()}
  end

  # The background work of the thread's finished latest run that is still marked active
  # (`ended_work/2`): it ran in the provider process, which is gone. A thread whose
  # sessions were all released before the stop (`Orchestration.release_session/3`) is
  # not woken for it: that work was gone already, and only its records were left.
  defp ended_background(state) do
    with %{"status" => "completed"} = run <- latest_run(state),
         false <- released?(state),
         %{"nativeThreadRef" => %{}} <-
           StreamState.get(state, "provider-thread")[run["providerThreadId"]],
         [_ | _] = work <- ended_work(state, run) do
      {:background, run, work}
    else
      _ -> nil
    end
  end

  defp released?(state) do
    sessions = StreamState.list(state, "provider-session")
    sessions != [] and Enum.all?(sessions, &(&1["status"] == "stopped"))
  end

  @doc """
  The change that tells the agent, on its next turn, which background work of its
  finished turn ended with its provider process (`restartNote`, which
  `HalC2.Orchestration.Handoff` hands over until the provider takes it). Whatever ends
  that work between boots commits this with it, read from the state before: nothing
  later finds the work still running. None when the turn left none.
  """
  def background_note(state, thread_id), do: note(state, thread_id, "The process you ran in")

  # The same for what `stopped`. A restart's continuation about the work says so itself,
  # and its run takes the note unsaid.
  defp note(state, thread_id, stopped) do
    with %{"status" => "completed"} = run <- latest_run(state),
         [_ | _] = work <- ended_work(state, run),
         %{} = thread <- StreamState.get(state, "thread")[thread_id],
         text =
           stopped <>
             " stopped after your last turn, which ended the background work " <>
             "it had left running: " <>
             Enum.map_join(work, ", ", &named/1) <>
             ". None of it is running now; start again what you still need.",
         noted = thread |> Map.put("restartNote", text) |> Map.delete("restartNoteRunId"),
         %{} = patch <- Patch.diff(thread, noted) do
      [{"thread", thread_id, patch}]
    else
      _ -> []
    end
  end

  # What the run left running in the background, as the continuation names it: a
  # command by its command line, other work as `%{"kind", "label"}`. What a subagent
  # left running (its item's `parentItemId`) is the subagent's, which the thread waits
  # on: that is named instead, once, with the id to resume it by. A task the thread
  # delegated runs on in its own thread, so it is not named. A provider subagent's is of
  # the run that drives it now (`NativeSubagent.run/1`), which may have resumed it from a
  # cold run.
  defp ended_work(state, run) do
    items = ended_items(state, run)
    owners = for item <- items, owner = owner(state, item), into: %{}, do: {item["id"], owner}
    owning = MapSet.new(Map.values(owners), & &1.item)

    items
    |> Enum.reject(&(&1["id"] in owning))
    |> Enum.map(fn item ->
      case owners[item["id"]] do
        nil -> work(item)
        owner -> owner.work
      end
    end)
    |> Enum.uniq()
  end

  # The subagent that left `item` running, when its provider knows it by a name to
  # resume it by.
  defp owner(state, %{"parentItemId" => "turn-item:subagent:" <> id = item_id}) do
    with %{"origin" => "provider_native", "nativeTaskId" => name} = subagent
         when is_binary(name) <- StreamState.fetch(state, "subagent", id) do
      item = StreamState.fetch(state, "turn-item", item_id) || subagent
      %{item: item_id, work: Map.put(work(Map.put(item, "type", "subagent")), "id", name)}
    else
      _ -> nil
    end
  end

  defp owner(_state, _item), do: nil

  defp ended_items(state, %{"id" => run_id}) do
    delegated =
      for {id, %{"origin" => "app_owned"}} <- StreamState.get(state, "subagent"),
          into: MapSet.new(),
          do: id

    driven = NativeSubagent.driven(state)
    hot = StreamState.get(state, "turn-item")

    resumed =
      for {{"turn-item", id}, item} <-
            StreamState.lookup(state, for({{"turn-item", _} = key, ^run_id} <- driven, do: key)),
          not Map.has_key?(hot, id),
          do: item

    for %{"type" => type} = item <- StreamState.list(state, "turn-item") ++ resumed,
        type in @background and item["status"] in @active and
          Map.get(driven, {"turn-item", item["id"]}, item["runId"]) == run_id,
        item["nodeId"] not in delegated,
        do: item
  end

  @doc """
  Ends the background work a thread's finished latest run left marked running, once
  no provider process of the thread is left to run it: one killed, or out of memory,
  never ended it, and boot is otherwise the first to. The periodic check
  (`HalC2.Orchestration.IdleSessions`) calls it for a subagent no process drives whose
  task waits on that work (hal-c2#525), which then settles as interrupted
  (`cut_off?/1`). The thread's next turn hears what ended (`background_note/2`). Returns
  how many items it ended.
  """
  def end_orphaned_work(thread_id) do
    HalC2.Streams.transact(thread_id, :thread, fn state ->
      at = Entities.now()

      changes =
        with %{"status" => status} = run when status in ~w(completed failed interrupted cancelled) <-
               latest_run(state),
             false <- Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @running)) do
          for item <- ended_items(state, run),
              change =
                HalC2.Orchestration.upsert(
                  state,
                  "turn-item",
                  item["id"],
                  &Map.merge(NativeSubagent.drop_command(&1), %{
                    "status" => "interrupted",
                    "completedAt" => at,
                    "updatedAt" => at,
                    "streaming" => false,
                    "statusDetail" => @orphaned
                  })
                ),
              change != nil,
              do: change
        else
          _ -> []
        end

      note = if changes == [], do: [], else: background_note(state, thread_id)
      {changes ++ note, length(changes)}
    end)
  end

  # A command is named as it was run, lines and all, unless it is too long to name.
  defp work(%{"type" => "command_execution", "input" => input}) when is_binary(input),
    do: if(String.length(input) > @label_length, do: label(input), else: input)

  defp work(item) do
    kind =
      case item do
        %{"type" => "subagent"} -> "subagent"
        %{"type" => "command_execution"} -> "command"
        _ -> if BackgroundWork.monitor?(item), do: "monitor", else: "tool"
      end

    described = if is_map(item["input"]), do: item["input"]["description"]

    label =
      Enum.find_value([item["title"], described, item["prompt"], item["toolName"]], kind, fn
        text when is_binary(text) -> if String.trim(text) != "", do: label(text)
        _ -> nil
      end)

    %{"kind" => kind, "label" => label}
  end

  @doc """
  Whether the restart or shutdown that settled the thread ended `item` (`statusDetail`),
  or the provider process that ran it went away first (`end_orphaned_work/1`).
  A finished run whose background work one ended did not get to finish what it waited on.
  """
  def cut_off?(item),
    do: match?(@cut_off <> _, item["statusDetail"]) or item["statusDetail"] == @orphaned

  @doc """
  Marks `item` as ended because the provider process that ran it stopped (`cut_off?/1`).
  A provider runtime writes it with the end, so whoever reads the end knows its cause.
  """
  def cut_off(item), do: Map.put(item, "statusDetail", @orphaned)

  @doc """
  Whether the MC itself is stopping. A provider runtime that ends then leaves the
  background work it ran marked as it is, so the next boot ends it here and can ask
  the thread to continue; ended by the runtime it would look like work the user stopped.
  """
  def stopping?,
    do:
      match?({:stopping, _}, :init.get_status()) or
        :persistent_term.get({__MODULE__, :leaving}, false)

  @doc false
  # For tests of a stop in one VM, where `:init` is not stopping.
  def leaving(leaving?), do: HalC2.PersistentTerm.put({__MODULE__, :leaving}, leaving?)

  @doc """
  Whether `run` was accepted but never started, as its thread's stream `state` has them:
  no attempt of it reached the provider.
  """
  def unstarted?(state, run) do
    attempt = StreamState.get(state, "run-attempt")[run["activeAttemptId"]]

    run["status"] == "starting" and run["startedAt"] == nil and
      (attempt == nil or (attempt["status"] == "pending" and attempt["providerTurnId"] == nil))
  end

  @doc """
  Asks each thread whose turn the restart cut off to continue, when its project's
  `continueThreadsAfterServerUpdate` is on or the update the MC restarted for asked
  for it (`HalC2.Upgrade.continue_threads?/0`), and nothing newer was sent. Runs once the MC
  can start turns; an MC without automatic actions (`HAL_C2_MC_NO_AUTO_ACTIONS`) only
  ends the tasks of interrupted children.
  """
  def continue do
    failed = :persistent_term.get({__MODULE__, :failed}, []) ++ reattach()
    :persistent_term.erase({__MODULE__, :failed})

    runs =
      :persistent_term.get({__MODULE__, :continuable}, []) ++
        for {thread_id, %{} = run} <- failed, do: {thread_id, run}

    :persistent_term.erase({__MODULE__, :continuable})

    requeued =
      :persistent_term.get({__MODULE__, :requeued}, []) ++
        for {thread_id, :requeued} <- failed, do: thread_id

    :persistent_term.erase({__MODULE__, :requeued})

    background =
      :persistent_term.get({__MODULE__, :background}, []) ++
        for {thread_id, {:background, run, commands}} <- failed, do: {thread_id, run, commands}

    :persistent_term.erase({__MODULE__, :background})

    continued =
      if Application.get_env(:hal_c2, :auto_actions, true) do
        for thread_id <- requeued, not HalC2.Space.PageAgent.stopping?(thread_id) do
          HalC2.Orchestration.start_next(thread_id)
        end

        interrupted =
          for {thread_id, run} <- runs,
              not caller_stopped?(thread_id),
              continue?(thread_id, run) do
            text = @continue_text <> cut_subagents(thread_id, run)
            continuation(thread_id, run, text, @resumed_turn)
            thread_id
          end

        # A thread whose turn had finished hears what background work the restart
        # ended, so its agent can start it again rather than wait on it.
        waiting =
          for {thread_id, run, commands} <- background,
              not caller_stopped?(thread_id),
              continue?(thread_id, run) do
            continuation(thread_id, run, background_text(commands), @ended_background)
            thread_id
          end

        interrupted ++ waiting
      else
        []
      end

    # A child this boot interrupted and nothing continued will not report: its task ends.
    # One whose program could not be reattached was settled just now, not by `run/0`,
    # and its caller may be a program that was reattached, which `run/0` left out too.
    delegating =
      Enum.uniq(
        :persistent_term.get({__MODULE__, :delegating}, []) ++
          for({thread_id, _what} <- failed, id <- [thread_id | delegator(thread_id)], do: id)
      )

    :persistent_term.erase({__MODULE__, :delegating})
    # A task whose caller the user stopped ends cancelled, continued or not, its child
    # working or idle.
    for thread_id <- delegating, do: caller_stopped?(thread_id) or finish_stops(thread_id)
    for thread_id <- delegating, do: HalC2.Orchestration.Delegation.reconcile(thread_id, false)

    # A child whose queue this boot held and whose turn nothing continued tells its
    # caller, and a caller hears what it had not been given when the MC stopped, which
    # may start the caller's turn: an automatic action.
    if Application.get_env(:hal_c2, :auto_actions, true) do
      children = Enum.flat_map(delegating, &HalC2.Orchestration.Delegation.open_tasks/1)

      for thread_id <- Enum.uniq(delegating ++ children),
          do: HalC2.Orchestration.Delegation.held_queue(thread_id)

      for thread_id <- delegating, do: HalC2.Orchestration.Delegation.flush_pending(thread_id)
    end

    # A page's agent that is not going on says so on its page, whatever the crash lost.
    HalC2.Space.PageAgent.reconcile(continued)

    :ok = HalC2.Store.delete_meta(@shut_down_key)
  end

  # Whether a task `thread_id` works on was cancelled since its run `run` was asked for. The
  # cancel interrupts the child next, which an MC that stopped in between never did.
  defp task_cancelled?(thread_id, run) do
    Enum.any?(delegator(thread_id), fn parent ->
      HalC2.Streams.state(parent)
      |> StreamState.list("subagent")
      |> Enum.any?(
        &(&1["childThreadId"] == thread_id and &1["status"] == "cancelled" and
            (&1["completedAt"] || "") >= (run["requestedAt"] || ""))
      )
    end)
  end

  # Whether the user stopped the thread that delegated `thread_id`'s task, and the
  # restart came before the Stop cancelled the task (`Delegation.stop_delegated/1`):
  # the task is cancelled now, and its child not continued (upstream #27222).
  defp caller_stopped?(thread_id) do
    with [parent] <- delegator(thread_id),
         %{} = task <-
           Enum.find(
             StreamState.list(HalC2.Streams.state(parent), "subagent"),
             &(stop_requested?(&1) and &1["childThreadId"] == thread_id)
           ) do
      finish_stop(parent, task)
      true
    else
      _ -> false
    end
  end

  # The same from the caller's side, for its tasks whose children this boot did not
  # open, being idle.
  defp finish_stops(thread_id) do
    for task <- StreamState.list(HalC2.Streams.state(thread_id), "subagent"),
        stop_requested?(task),
        do: finish_stop(thread_id, task)

    false
  end

  # Finishes the Stop, then clears its mark, so no later boot does it again.
  defp finish_stop(parent, task) do
    stop(parent, task)
    HalC2.Orchestration.Delegation.unmark_stop(parent, task["id"])
  end

  # A task the boot already settled cancelled, its child being done, still loses what its
  # child had queued when the Stop came, as the cancel would have done.
  defp stop(_parent, %{"status" => "cancelled"} = task),
    do: HalC2.Orchestration.Delegation.unqueue_stopped(task)

  defp stop(parent, task) do
    if task["status"] not in ~w(completed failed interrupted cancelled),
      do: HalC2.Orchestration.Delegation.cancel(parent, task["id"])
  end

  defp stop_requested?(task),
    do: task["origin"] == "app_owned" and is_binary(task["stopRequestedAt"])

  # The thread that delegated `thread_id`'s task, when it is a subagent's.
  defp delegator(thread_id) do
    case get_in(StreamState.get(HalC2.Streams.state(thread_id), "thread"), [thread_id, "lineage"]) do
      %{"relationshipToParent" => "subagent", "parentThreadId" => parent}
      when is_binary(parent) ->
        [parent]

      _ ->
        []
    end
  end

  defp continue?(thread_id, run) do
    case HalC2.Shell.row(node(), thread_id) do
      {"thread", thread} -> wanted?(thread, thread_id, run) and not continued?(thread_id, run)
      _ -> false
    end
  end

  @doc """
  Whether the continuation `continue/0` recorded for `thread_id`'s run `run_id` is still
  wanted when its effect runs, which can be well after: the thread may have been
  archived, deleted, settled, snoozed, set to another provider, sent something newer, or
  had its project stop continuing threads since. One whose message is in already (a retry after it was
  sent) is, so the retry finds it sent.
  """
  def deliverable?(thread_id, run_id) do
    state = HalC2.Streams.state(thread_id)

    with %{} = thread <- StreamState.get(state, "thread")[thread_id],
         %{} = run <- StreamState.fetch(state, "run", run_id) do
      continued?(thread_id, run) or wanted?(thread, thread_id, run)
    else
      _ -> false
    end
  end

  @doc """
  The command that asks `thread_id` again what its run `run_id` was asked, a continuation
  that failed before its agent took it (`HalC2.Orchestration.ContinuationRetry`), or nil
  when the thread is not to be continued any more, as `deliverable?/2` decides it, or the
  task it worked on was stopped or cancelled. Its commit asks again
  (`continuation_refusal/2` in `HalC2.Orchestration`).
  """
  def retry(thread_id, run_id) do
    state = HalC2.Streams.state(thread_id)

    with %{} = thread <- StreamState.get(state, "thread")[thread_id],
         %{} = run <- StreamState.fetch(state, "run", run_id),
         %{"text" => text} = message <-
           StreamState.fetch(state, "message", run["userMessageId"]),
         true <- wanted?(thread, thread_id, run) and not caller_stopped?(thread_id),
         false <- task_cancelled?(thread_id, run) do
      thread_id
      |> continuation_command(run, text, message["notification"]["summary"] || @resumed_turn)
      |> Map.put("restartContinuationRetryOfRunId", run_id)
    else
      _ -> nil
    end
  end

  defp wanted?(thread, thread_id, run) do
    state = HalC2.Streams.state(thread_id)
    # `continue/0` holds the run as boot found it, before the restart ended it.
    run = StreamState.fetch(state, "run", run["id"]) || run
    goes_on?(state, thread, run) and not HalC2.Space.PageAgent.stopping?(thread_id)
  end

  @doc """
  Whether `thread` is to be continued from `run`, as its stream `state` has them. Reads no
  other stream, so a commit on the thread can ask it.
  """
  def goes_on?(state, thread, run) do
    thread["archivedAt"] == nil and thread["deletedAt"] == nil and not resting?(thread) and
      (HalC2.Settings.continue_threads?(thread["projectId"]) or HalC2.Upgrade.continue_threads?()) and
      same_provider?(thread, run) and
      latest?(state, run) and not HalC2.Orchestration.AwaitedWorktree.missing?(state, thread) and
      not waiting_on_user?(state, run) and not answered?(state, run) and
      not looping?(state, run)
  end

  # Upstream #18461: a thread the user settled, or snoozed until later, is not woken.
  defp resting?(thread) do
    thread["settledOverride"] == "settled" or
      (HalC2.Projection.JS.epoch_ms(thread["snoozedUntil"]) || 0) > System.os_time(:millisecond)
  end

  # Upstream #18461: a cut-off turn that was waiting on the user, for an approval, a
  # question or a secret, is not answered for: whether the request is still open (a
  # question answered with a message) or the restart closed it (`changes/4` expires it
  # as it ends the run).
  defp waiting_on_user?(state, %{"status" => "interrupted"} = run) do
    nodes = StreamState.get(state, "node")

    Enum.any?(StreamState.get(state, "runtime-request"), fn {_, request} ->
      (request["runId"] || nodes[request["nodeId"]]["runId"]) == run["id"] and
        (request["status"] == "pending" or
           (request["status"] == "expired" and request["resolvedAt"] == run["completedAt"]))
    end)
  end

  defp waiting_on_user?(_state, _run), do: false

  # Upstream #18461: a cut-off run whose provider turn had already ended was answered;
  # only its run was left to finish.
  defp answered?(state, %{"status" => "interrupted"} = run) do
    attempt = StreamState.get(state, "run-attempt")[run["activeAttemptId"]] || %{}
    turn = StreamState.get(state, "provider-turn")[attempt["providerTurnId"]] || %{}
    turn["status"] in ~w(completed failed cancelled)
  end

  defp answered?(_state, _run), do: false

  @chain_limit 3
  @chain_window_ms 5 * 60_000

  # Upstream #18461: a turn that brings the MC down would otherwise be continued after
  # every restart. After three continuations in a row with nothing from the user between
  # them, the thread waits for the user. Upstream #20306: a continued run that worked
  # longer than five minutes before the next restart breaks the chain, so a thread that
  # works across many updates keeps being continued. A cut-off run worked until its last
  # activity, however long the MC then stayed down. Upstream #25603: a run a lost process
  # cut off (`cutOffBy` "restart") counts however long it worked, so a turn that keeps
  # crashing the MC is not continued forever; a clean shutdown neither counts nor ends
  # the chain's count. Runs cut off before the mark keep the five-minute window.
  defp looping?(state, run), do: links(state, run, 0) >= @chain_limit

  # How many quick continuations in a row led to `run`, newest first.
  defp links(_state, _run, n) when n >= @chain_limit, do: n

  defp links(state, run, n) do
    with "message:restart-continuation:" <> source_id <- run["userMessageId"] || "",
         step when step != nil <- step(run) do
      case StreamState.fetch(state, "run", source_id) do
        nil -> n + step
        source -> links(state, source, n + step)
      end
    else
      _ -> n
    end
  end

  # What a continued run adds to its chain: 1, 0 for one a clean shutdown cut off or that
  # failed before it began, or nil when it worked long enough to end the chain.
  defp step(%{"cutOffBy" => "restart"}), do: 1
  defp step(%{"cutOffBy" => "shutdown"}), do: 0

  defp step(run) do
    cond do
      never_began?(run) -> 0
      quick?(run) -> 1
      true -> nil
    end
  end

  @doc "Whether `run` failed before its provider's turn began."
  def never_began?(run), do: run["status"] == "failed" and run["startedAt"] == nil

  # A run that ended (or, still settling, is ending now) within five minutes of starting.
  defp quick?(run) do
    started = HalC2.Projection.JS.epoch_ms(run["startedAt"] || run["requestedAt"])

    ended =
      HalC2.Projection.JS.epoch_ms(run["lastActivityAt"] || run["completedAt"]) ||
        System.os_time(:millisecond)

    started == nil or ended - started <= @chain_window_ms
  end

  # A thread set to another provider since would be continued on a conversation it left.
  defp same_provider?(thread, run) do
    instance = fn entity ->
      (entity["modelSelection"] || %{})["instanceId"] || entity["providerInstanceId"]
    end

    instance.(thread) in [nil, instance.(run)]
  end

  # A recovery that ran again (a boot cut short after it asked) asks once.
  defp continued?(thread_id, run),
    do:
      StreamState.fetch(
        HalC2.Streams.state(thread_id),
        "message",
        "message:restart-continuation:#{run["id"]}"
      ) != nil

  defp continuation(thread_id, run, text, summary) do
    HalC2.Orchestration.Effects.enqueue(
      thread_id,
      "provider-runtime.continue",
      %{"command" => continuation_command(thread_id, run, text, summary), "runId" => run["id"]}
    )
  end

  # The timeline shows `summary` for it, and the prompt once opened, rather than a message
  # of the user's (upstream #17723). Its kind is one every client knows: a TUI refuses the
  # whole thread over a kind it does not.
  defp continuation_command(thread_id, run, text, summary) do
    %{
      "type" => "message.dispatch",
      "commandId" => "command:restart-continuation:#{run["id"]}",
      "threadId" => thread_id,
      "messageId" => "message:restart-continuation:#{run["id"]}",
      "text" => text,
      "attachments" => [],
      # What a steer changed the turn to, rather than what it began on.
      "modelSelection" => SelectionChange.ran_on(run),
      "dispatchMode" => %{"type" => "start_immediately"},
      "createdBy" => "agent",
      "creationSource" => "server",
      "notification" => %{
        "source" => %{"kind" => "background_task"},
        "outcome" => "updated",
        "summary" => summary,
        "detail" => text
      }
    }
    # What was cut off goes on in the mode it was sent in.
    |> Map.merge(Map.take(run, ["interactionMode"]))
  end

  # A label in a continuation: one line, at most @label_length characters, cut on a
  # whole character. A label cut inside an emoji left half of it, and Codex dropped
  # the whole continuation it could not read (upstream #29647).
  defp label(text) do
    text = text |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(text) > @label_length,
      do: String.slice(text, 0, @label_length - 1) <> "…",
      else: text
  end

  # The provider's own subagents the restart cut off under `run`, each by the name its
  # provider resumes it by (`nativeTaskId`; one without is not named). They ran in the
  # provider process, so the agent that waited on them would wait for good.
  defp cut_subagents(thread_id, run) do
    state = HalC2.Streams.state(thread_id)

    names =
      for %{"origin" => "provider_native", "nativeTaskId" => name} = subagent when is_binary(name) <-
            StreamState.list(state, "subagent"),
          NativeSubagent.run(subagent) == run["id"],
          item = StreamState.fetch(state, "turn-item", "turn-item:subagent:#{subagent["id"]}"),
          is_map(item) and cut_off?(item),
          do: item |> work() |> Map.put("id", name) |> named()

    if names == [],
      do: "",
      else:
        " The restart also ended what you were waiting on: #{Enum.join(names, ", ")}. None #{@resume}."
  end

  defp background_text([command]) when is_binary(command),
    do:
      "The server stopped, which ended the background command `#{command}`. " <>
        "Start it again if you still need it, then continue where you left off."

  defp background_text(work) do
    if Enum.all?(work, &is_binary/1) do
      "The server stopped, which ended these background commands: " <>
        Enum.map_join(work, ", ", &"`#{&1}`") <>
        ". Start them again if you still need them, then continue where you left off."
    else
      {resumed, started} = Enum.split_with(work, &match?(%{"id" => _}, &1))

      "The server stopped, which ended the background work this thread was waiting on: " <>
        Enum.map_join(started ++ resumed, ", ", &named/1) <>
        case {started, resumed} do
          {_, []} ->
            ". Start again what you still need, then continue where you left off."

          {[], _} ->
            ". None #{@resume}, then continue where you left off."

          _ ->
            ". Start again what you still need. No subagent named here with an id " <>
              "#{@resume}, then continue where you left off."
        end
    end
  end

  defp named(command) when is_binary(command), do: "the command `#{command}`"
  defp named(%{"id" => id} = work), do: named(Map.delete(work, "id")) <> " (id `#{id}`)"
  defp named(%{"kind" => kind, "label" => label}), do: "the #{kind} \"#{label}\""

  # A message the user sent since takes precedence; a held one does not when it
  # was made before `run` (a run that passed a held queue was sent after it, and
  # is numbered below it since the renumbering). A held run made after `run` —
  # a message queued behind it, held by this very settle — still counts as
  # newer-sent, so no continuation jumps it: creation order (the order of
  # `StreamState.list/2`) tells the two apart where the ordinal no longer can. A wake
  # that never started (`lost_wake?/2`) is nobody's message, and one cancelled before it
  # started waits for nothing.
  defp latest?(state, run) do
    runs = StreamState.list(state, "run")
    made = Map.new(Enum.with_index(runs, &{&1["id"], &2}))

    Enum.all?(runs, fn other ->
      lost_wake?(state, other) or HalC2.Projection.Shell.cancelled_unstarted?(other) or
        (HalC2.Projection.Shell.held_never_started?(other) and
           made[other["id"]] <= made[run["id"]]) or
        (other["ordinal"] || 0) <= (run["ordinal"] || 0)
    end)
  end

  # The thread's latest run, passing over held queued runs: a run that passed a held
  # queue is numbered below the held run it passed (`Orchestration.start_ordinal/3`). A
  # queue that is not held was sent after the latest run that began, and is latest.
  # A wake that never started (`lost_wake?/2`) and a message of the user's that never
  # reached its provider (`unsent?/2`, held from now on) are passed over too: the run
  # before them is the one whose work the restart ended.
  defp latest_run(state),
    do:
      state
      |> StreamState.list("run")
      |> Enum.reject(&(lost_wake?(state, &1) or unsent?(state, &1)))
      |> HalC2.Projection.Shell.latest_run()

  # A wake (`HalC2.Orchestration.Wake`) whose run had not reached its provider when
  # the MC stopped (queued or still starting), or that the restart cancelled for it.
  # Its run replays what the provider process had sent by itself, and that process is
  # gone, so the restart cancels it rather than requeueing or holding it, and continues
  # from the run before it.
  defp lost_wake?(state, run) do
    (run["status"] in ~w(queued cancelled) or unstarted?(state, run)) and
      run["startedAt"] == nil and
      is_binary(run["userMessageId"]) and
      match?(
        %{"providerWake" => true},
        StreamState.fetch(state, "message", run["userMessageId"])
      )
  end

  # The queued runs that bring the caller delegated results its newest turn was interrupted
  # before, by anything but the user's Stop (`Delegation`, hal-c2#3173): they start after
  # the restart, as they would have without it. A stop an earlier MC recorded does not say
  # whose it was, and holds them.
  defp going_on(state) do
    {queued, begun} =
      state |> StreamState.list("run") |> Enum.split_with(&(&1["status"] == "queued"))

    newest = Enum.max_by(begun, &(&1["ordinal"] || 0), fn -> %{} end)

    if match?(%{"stopDelegated" => false}, stop_requested(state, newest)) and
         newest["status"] in ["interrupted" | @active_runs],
       do:
         for(
           run <- queued,
           run["queueHeld"] != true,
           match?(
             %{"delegatedCompletion" => %{}},
             StreamState.fetch(state, "message", run["userMessageId"])
           ),
           do: run["id"]
         ),
       else: []
  end

  # A run the user had asked to stop is not continued: the restart only finished the stop.
  defp continuable(state) do
    with %{"status" => "running"} = run <- latest_run(state),
         false <- stopped?(state, run),
         %{"nativeThreadRef" => %{}} <-
           StreamState.get(state, "provider-thread")[run["providerThreadId"]] do
      run
    else
      _ -> nil
    end
  end

  defp stopped?(state, run), do: stop_requested(state, run) != nil

  defp stop_requested(state, run),
    do: StreamState.get(state, "turn-item")["turn-item:run:#{run["id"]}:signal:interrupt-request"]

  # Whether the user wrote the message `run` was started for (`HalC2.Search.typed?/2`).
  # A message the user sent whose run never reached its provider, which the restart
  # holds in the queue as not yet sent (upstream #30560).
  defp unsent?(state, run), do: unstarted?(state, run) and user_sent?(state, run)

  defp user_sent?(state, run) do
    message = StreamState.get(state, "message")[run["userMessageId"]]
    thread = StreamState.get(state, "thread")[run["threadId"]] || %{}

    is_map(message) and message["createdBy"] in [nil, :null, "user"] and
      message["creationSource"] != "server" and HalC2.Search.typed?(message, thread)
  end

  # It begins anew when it leaves the queue: in the thread's mode then, unless its message
  # named one.
  defp requeue(run) do
    run = if run["interactionModeFromThread"] == true, do: Entities.modeless(run), else: run

    Map.merge(run, %{
      "status" => "queued",
      "queuePosition" => 0,
      "queueHeld" => false,
      "activeAttemptId" => nil
    })
  end

  # Runs whose provider turn ended but whose checkpoint the MC stopped capturing. The
  # capture runs again at boot (`HalC2.Orchestration.Effects`) and completes the run,
  # so the restart leaves them be (apps/server ProviderRuntimeRecovery.ts).
  defp capturing(thread_id) do
    for %{"type" => "checkpoint.capture", "status" => status, "args" => %{"runId" => run_id}} <-
          HalC2.Orchestration.Effects.effects(thread_id),
        status in ~w(pending running),
        into: MapSet.new(),
        do: run_id
  end

  # A kind's entities to settle. Messages of older runs too, read from disk a page
  # at a time: an MC from before recovery settled runs could leave one streaming, or
  # a steer on it, whose run has gone cold since.
  defp entities(state, "message"),
    do: state |> StreamState.rows(kinds: ["message"]) |> Stream.map(fn {_, id, m} -> {id, m} end)

  defp entities(state, kind), do: StreamState.get(state, kind)

  # A cut-off run's end, with when it was last seen working (`lastActivityAt`): its
  # newest turn item, message or attempt before the restart touched them, else its
  # start. `completedAt` is the boot's, so it counts the time the MC was down.
  defp worked(state, run, done) do
    own =
      for kind <- ~w(turn-item message),
          {_, entity} <- StreamState.get(state, kind),
          entity["runId"] == run["id"],
          do: entity["updatedAt"]

    attempt = StreamState.get(state, "run-attempt")[run["activeAttemptId"]] || %{}

    [run["startedAt"], run["requestedAt"], attempt["updatedAt"] | own]
    |> Enum.filter(&HalC2.Projection.JS.epoch_ms/1)
    |> Enum.max_by(&HalC2.Projection.JS.epoch_ms/1, fn -> nil end)
    |> case do
      nil -> done
      last -> Map.put(done, "lastActivityAt", last)
    end
  end

  # A run still waiting for its workspace had asked its provider nothing yet, so the next
  # run is handed its message (`Handoff`).
  defp unread(%{"status" => "preparing"}), do: %{"unsent" => true}
  defp unread(_run), do: %{}

  # A question its provider was waiting on live: the provider is gone, but the user can
  # still answer it. A secret has no such answer: a message would put it in the chat.
  defp question?(request) do
    request["status"] == "pending" and request["kind"] == "user_input" and
      not HalC2.Orchestration.SecretRequests.secret?(request) and
      not HalC2.Orchestration.TurnWriter.message_request?(request)
  end

  defp changes(state, at, trigger, capturing) do
    done = %{"status" => "interrupted", "completedAt" => at}

    # What a capturing run still owns: itself, its attempts, provider turn, nodes and items.
    left =
      for {id, run} <- StreamState.get(state, "run"),
          id in capturing,
          attempt = StreamState.get(state, "run-attempt")[run["activeAttemptId"]] || %{},
          own <- [id, attempt["providerTurnId"]],
          own != nil,
          into: MapSet.new(),
          do: own

    going_on = going_on(state)

    wakes =
      for run <- StreamState.list(state, "run"),
          run["status"] != "cancelled" and lost_wake?(state, run),
          into: MapSet.new(),
          do: run["id"]

    cancelled = %{"status" => "cancelled", "completedAt" => at}
    ended = if trigger == :shutdown, do: "shut down", else: "restarted"
    detail = "#{@cut_off}#{ended} before the provider work completed."

    delegated =
      for {id, %{"origin" => "app_owned"}} <- StreamState.get(state, "subagent"),
          into: MapSet.new(),
          do: id

    # Questions answered with a message need no provider: they stay open. So do the
    # questions the ended program was waiting on, which are answered with a message
    # from now on, in a new run on the same conversation (upstream #19229).
    asked =
      for {id, request} <- StreamState.get(state, "runtime-request"),
          HalC2.Orchestration.TurnWriter.message_request?(request) or
            question?(request),
          into: MapSet.new(),
          do: id

    question_nodes =
      for {_, request} <- StreamState.get(state, "runtime-request"),
          question?(request),
          into: MapSet.new(),
          do: request["nodeId"]

    patches =
      for {kind, fun} <- [
            {"run",
             fn run ->
               cond do
                 run["id"] in wakes ->
                   Map.merge(run, Map.put(cancelled, "queuePosition", nil))

                 run["id"] in going_on ->
                   nil

                 # Queued messages wait for the user to resume the queue.
                 run["status"] == "queued" ->
                   Map.put(run, "queueHeld", true)

                 # A message the user sent that never reached its provider waits first in
                 # the held queue, as not yet sent, for the user to send on (upstream
                 # #30560); what the MC sent goes first and starts again.
                 unsent?(state, run) ->
                   Map.put(requeue(run), "queueHeld", true)

                 unstarted?(state, run) ->
                   requeue(run)

                 run["status"] in @active_runs ->
                   run
                   |> Map.merge(worked(state, run, done))
                   |> Map.put("cutOffBy", Atom.to_string(trigger))
                   |> Map.merge(unread(run))

                 true ->
                   nil
               end
             end},
            {"run-attempt",
             fn attempt ->
               cond do
                 attempt["status"] not in @active -> nil
                 attempt["runId"] in wakes -> Map.merge(attempt, cancelled)
                 true -> Map.merge(attempt, done)
               end
             end},
            {"provider-turn", &if(&1["status"] in @active, do: Map.merge(&1, done))},
            {"node",
             fn node ->
               cond do
                 node["status"] not in @active or node["id"] in delegated ->
                   nil

                 # As a question asked without stopping the turn: nothing waits on it.
                 node["id"] in question_nodes ->
                   Map.merge(node, %{"status" => "completed", "completedAt" => at})

                 true ->
                   Map.merge(node, done)
               end
             end},
            {"subagent",
             &if(&1["origin"] == "provider_native" and &1["status"] in @active,
               do: Map.merge(NativeSubagent.drop_command(&1), Map.put(done, "updatedAt", at))
             )},
            {"turn-item",
             &if(
               &1["status"] in @active and &1["nodeId"] not in delegated and
                 &1["requestId"] not in asked,
               do:
                 Map.merge(NativeSubagent.drop_command(&1), %{
                   "status" => "interrupted",
                   "completedAt" => at,
                   "updatedAt" => at,
                   "streaming" => false,
                   "statusDetail" => detail
                 })
             )},
            {"message",
             &if(
               &1["streaming"] == true or Map.has_key?(&1, "steer") or
                 Map.has_key?(&1, "steerWaiting"),
               do:
                 &1
                 |> Map.drop(["steer", "steerWaiting"])
                 |> Map.merge(%{"streaming" => false, "updatedAt" => at})
             )},
            # The provider that asked is gone, so nobody can answer an approval now. A
            # clean shutdown cancelled it; a restart finds it expired. A question goes on
            # as one answered with a message.
            {"runtime-request",
             &cond do
               question?(&1) ->
                 Map.put(&1, "responseCapability", %{"type" => "message"})

               &1["status"] == "pending" and &1["id"] not in asked ->
                 Map.merge(&1, %{
                   "status" => if(trigger == :shutdown, do: "cancelled", else: "expired"),
                   "responseCapability" => %{
                     "type" => "not_resumable",
                     "reason" => "The server #{ended} before this runtime request was resolved."
                   },
                   "resolvedAt" => at
                 })

               true ->
                 nil
             end},
            # The wakeup Claude scheduled went with its process.
            {"provider-thread",
             fn thread ->
               thread =
                 if thread["pendingBackgroundTasks"] in [nil, []],
                   do: thread,
                   else: BackgroundWork.put_wakeup(thread, false)

               if thread["status"] == "active",
                 do: Map.merge(thread, %{"status" => "idle", "updatedAt" => at}),
                 else: thread
             end}
          ],
          {id, entity} <- entities(state, kind),
          id not in left and entity["runId"] not in capturing,
          next = fun.(entity),
          next != nil,
          patch = Patch.diff(entity, next),
          patch != :unchanged,
          do: {kind, id, patch}

    patches ++ notices(state, patches, at, ended, detail)
  end

  # Upstream #27192: a run the MC cut off looked like one the user or its provider
  # stopped. Each says so once, in the thread; a queued run that never started does not.
  defp notices(state, patches, at, ended, detail) do
    title = if ended == "shut down", do: "Server shut down", else: "Server restarted"
    items = StreamState.get(state, "turn-item")

    cut =
      for {"run", id, patch} <- patches,
          run = Patch.apply(StreamState.fetch(state, "run", id), patch),
          run["cutOffBy"] != nil,
          not Map.has_key?(items, "turn-item:server-stop:#{id}"),
          do: run

    # Numbered only when there is a notice to number: a settle that cut nothing off (a
    # message left streaming in a run gone to disk) need not read the thread's items.
    first = if cut == [], do: 0, else: HalC2.Orchestration.next_ordinal(state)

    for {run, n} <- Enum.with_index(cut) do
      id = "turn-item:server-stop:#{run["id"]}"

      ids = %{
        thread: run["threadId"],
        run: run["id"],
        root_node: run["rootNodeId"],
        provider_thread: run["providerThreadId"]
      }

      item =
        Entities.turn_item(ids, id, "system_notice", first + n, "completed", at, %{
          "title" => title,
          "message" => detail
        })

      HalC2.Orchestration.create("turn-item", id, item)
    end
  end
end
