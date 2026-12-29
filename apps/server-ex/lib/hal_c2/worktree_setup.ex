defmodule HalC2.WorktreeSetup do
  @moduledoc """
  Preparing a new thread's git worktree before its first turn (`subscribeWorktreeSetup`,
  `worktreeSetup.cancel`, `worktreeSetup.retry`).

  A thread launched with the `worktree` strategy gets a `preparing` run; a worker then
  fetches the base branch when asked, adds the worktree on a temporary
  `hal-c2/<hex>` branch (`temporary_branch/2`, renamed in the background from the
  first message), fills its submodules, runs the project's setup script in a terminal
  when the project is trusted (otherwise skips it with why), and releases the run
  (`HalC2.Orchestration.release_prepared/2`). Its progress is a `WorktreeSetupSnapshot`
  that subscribers get on every change. Until the agent starts the setup can be
  cancelled, which removes the worktree and cancels the run. One that failed before the
  agent can be retried: the same run goes on from the worktree, if it got that far.

  Snapshots live in memory: after a restart a thread that got its worktree shows no setup.
  A finished one stays readable for half a minute, so a late subscriber sees how it ended,
  then goes. One that can be retried stays until the retry, or until the thread goes on
  without it. A crash of this server fails the runs it was preparing, as nothing would be
  left to release them. A message that waits for a worktree nobody makes any more is read
  from the thread's stream and shown as a failed setup to retry (`awaited/1`).

  What a setup makes before its thread has the worktree is noted in the store first
  (`note_claim/2`), so a setup cut short by the MC's end is cleared when the server starts
  again, and by the thread's next setup (`clear_left/2`).
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration
  alias HalC2.Orchestration.AwaitedWorktree
  alias HalC2.Store

  # A `submodules` stage joins after `checkout` when the worktree has submodules.
  @stages ~w(fetch checkout setup-script agent)
  @tail_lines 5
  # What a client is shown (packages/contracts/src/worktreeSetup.ts) and what a script
  # that never ends a line can make the worker hold.
  @line_max 400
  @detail_max 200
  @error_max 1_000
  @partial_max 4_096
  @retention 30_000
  # The claims of setups whose thread does not have its worktree yet, in the store's own
  # table: they name folders of this machine, so they do not move with the thread.
  @claims "worktree_setup:"
  # How long a shell's startup may take before the script has begun. A script that has
  # begun may take as long as it likes.
  @start_timeout 60_000
  # A killed process is gone at once, unless it is in native code.
  @killed_within 5_000
  # The escape sequences of ECMA-48: colours and cursor movement (CSI, whose parameters may
  # hold colons), titles and other strings, and the short ones (DEC's save and restore).
  # Then whatever control characters are left.
  @terminal_control ~r/\e\[[0-?]*[ -\/]*[@-~]|\e[\]PX^_][^\a\e]*(?:\a|\e\\)|\e[ -\/]*[0-~]/
  @stray_control ~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/
  @import_required "the checkout's setup script was not run; import or save the setup action under Settings › Project › Actions first"
  @lost "The worktree setup stopped before it finished. Retry the setup to try again."
  @awaited "This thread has no worktree yet, and a message waits for it. Retry the setup to make the worktree and run the message."
  @untrusted "the project is not trusted, so its setup script was not run; trust it under Settings › Project to allow repository commands"

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # --- API -------------------------------------------------------------------------

  @doc """
  Starts preparing `thread_id`'s worktree for its `run_id`; `strategy` is the
  launch's `worktree` workspace strategy. The run is recorded by now and a repeated
  launch does not start it again, so with this server down (restarting after a crash) the
  run fails rather than wait for good.
  """
  def start(thread_id, run_id, project, strategy, message_text) do
    # No timeout: the call then exits only with the server gone, never with a setup that
    # starts later for a run failed here.
    GenServer.call(
      __MODULE__,
      {:start, thread_id, run_id, project, strategy, message_text},
      :infinity
    )
  catch
    # The call's arguments, the user's message among them, stay out of the log.
    :exit, {reason, {GenServer, :call, _}} ->
      Logger.warning("worktree setup for #{thread_id} could not start: #{inspect(reason)}")
      # Refused when the server failed it as it went (`terminate/2`).
      Orchestration.fail_prepared(thread_id, run_id, "failed", failure(@lost), hold_queue: true)
      :ok
  end

  @doc """
  Adds `pid` as a subscriber under `ref` (`HalC2.Watchers`); returns the snapshot, or nil
  when none is tracked and no message waits for the thread's worktree (`awaited/1`).
  """
  def subscribe(thread_id, pid, ref \\ nil) do
    with nil <- GenServer.call(__MODULE__, {:subscribe, thread_id, pid, ref}),
         %{} = launch <- awaiting_known(thread_id),
         do: GenServer.call(__MODULE__, {:awaited, thread_id, launch})
  end

  @doc """
  A message waits for the worktree the thread could not get
  (`HalC2.Orchestration.AwaitedWorktree`). Unless its failed setup is still here to
  retry, one takes its place, made from what the thread's stream has: the setup was
  stopped, or went with the MC that ran it.
  """
  def awaited(thread_id),
    do: GenServer.cast(__MODULE__, {:awaited, thread_id, awaiting(thread_id)})

  # A client may ask about a thread that is not here, whose stream must not start.
  defp awaiting_known(thread_id) do
    with {"thread", _} <- HalC2.Shell.row(node(), thread_id),
         do: awaiting(thread_id),
         else: (_ -> nil)
  end

  # What a retry would set up, read in the caller: a busy thread does not keep the server.
  defp awaiting(thread_id) do
    state = HalC2.Streams.state(thread_id)

    with %{} = thread <- HalC2.StreamState.get(state, "thread")[thread_id],
         %{"id" => run_id} = run <- AwaitedWorktree.run(state, thread),
         {"project", project} <- HalC2.Shell.row(node(), thread["projectId"]) do
      message = HalC2.StreamState.fetch(state, "message", run["userMessageId"]) || %{}
      strategy = AwaitedWorktree.strategy(state, thread)
      %{run_id: run_id, launch: {project, strategy, message["text"] || ""}}
    else
      _ -> nil
    end
  end

  def unsubscribe(thread_id, pid, ref \\ nil),
    do: GenServer.cast(__MODULE__, {:unsubscribe, thread_id, pid, ref})

  @doc "`worktreeSetup.cancel`: stops a setup that has not handed off to the agent."
  def cancel(%{"threadId" => thread_id}),
    do:
      {:ok,
       %{
         "cancelled" =>
           GenServer.call(__MODULE__, {:cancel, thread_id}, HalC2.Vcs.worktree_timeout() + 60_000)
       }}

  @doc """
  `worktreeSetup.retry`: runs again a setup that failed before the agent started, in the
  worktree it made, or one that a message still waits for (`awaited/1`). A thread that
  has gone on without it cannot.
  """
  def retry(%{"threadId" => thread_id}) do
    retried =
      GenServer.call(__MODULE__, {:retry, thread_id}) or
        case awaiting_known(thread_id) do
          nil ->
            GenServer.cast(__MODULE__, {:awaited, thread_id, nil})
            false

          launch ->
            GenServer.call(__MODULE__, {:awaited, thread_id, launch})
            GenServer.call(__MODULE__, {:retry, thread_id})
        end

    {:ok, %{"retried" => retried}}
  end

  @doc """
  The thread went on without its setup: a new turn, or it was deleted or moved. A failed
  setup goes now; a running one is marked, so that its failure is not kept for a retry.
  """
  def superseded(thread_id), do: GenServer.cast(__MODULE__, {:superseded, thread_id})

  @doc """
  The user stopped `run_id` before its agent started (`run.interrupt`): its setup stops
  as a cancel stops it, even past the point a cancel is refused, as the run can no
  longer be released.
  """
  def interrupted(thread_id, run_id),
    do: GenServer.cast(__MODULE__, {:interrupted, thread_id, run_id})

  @doc """
  The setup's last step: starts the agent on the prepared run. `:interrupted` when the
  user stopped the run first, or archiving the thread cancelled it, so the setup ends
  as cancelled rather than failed. A run cancelled any other way (the setup's own
  clean-up) is not this setup's to release, and the setup fails.
  """
  def release(thread_id, run_id) do
    case Orchestration.release_prepared(thread_id, run_id) do
      :ok ->
        :ok

      {:error, reason} ->
        if stopped?(HalC2.Streams.state(thread_id), thread_id, run_id),
          do: :interrupted,
          else: {:error, "The agent could not start: #{message(reason)}"}
    end
  end

  # The user's stop (`run.interrupt`), or the archive that cancelled the run with its
  # preparation (`Orchestration.archived_queue/3`): the archive and the cancel commit
  # together, so a cancelled run on an archived thread is the archive's.
  defp stopped?(state, thread_id, run_id) do
    case HalC2.StreamState.get(state, "run")[run_id] do
      %{"status" => "interrupted"} ->
        true

      %{"status" => "cancelled"} ->
        HalC2.StreamState.get(state, "thread")[thread_id]["archivedAt"] != nil

      _ ->
        false
    end
  end

  # --- server ----------------------------------------------------------------------

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {:ok, %{setups: %{}, watchers: %{}, sweeper: nil}, {:continue, :sweep}}
  end

  # Apart from the server, whose setups wait for it (`await_exit/1`): a branch a new setup
  # makes is not one an earlier attempt left.
  @impl true
  def handle_continue(:sweep, state) do
    sweeper =
      if Process.whereis(Store) do
        spawn_link(fn ->
          for {@claims <> thread_id, _} <- Store.metas(Store.path(), @claims),
              do: attempt(thread_id, fn -> clear_left(thread_id) end)
        end)
      end

    {:noreply, %{state | sweeper: sweeper}}
  end

  @impl true
  def handle_call({:start, thread_id, run_id, project, strategy, text}, _from, state) do
    server = self()
    worker = spawn_link(fn -> run(server, thread_id, run_id, project, strategy, text) end)

    state =
      track(state, thread_id, %{
        setup(state, thread_id, run_id, {project, strategy, text})
        | worker: worker
      })

    {:reply, :ok, state}
  end

  def handle_call({:subscribe, thread_id, pid, ref}, _from, state) do
    thread_watchers = HalC2.Watchers.add(Map.get(state.watchers, thread_id, %{}), pid, ref)
    watchers = Map.put(state.watchers, thread_id, thread_watchers)
    {:reply, get_in(state.setups, [thread_id, :snapshot]), %{state | watchers: watchers}}
  end

  def handle_call({:awaited, thread_id, launch}, _from, state) do
    state = await(state, thread_id, launch)
    {:reply, get_in(state.setups, [thread_id, :snapshot]), state}
  end

  # The removal can take minutes, and every other thread's setup talks to this server, so
  # it runs apart and the caller gets its answer when it has finished.
  def handle_call({:cancel, thread_id}, from, state) do
    case state.setups[thread_id] do
      %{cancellable: true, worker: worker} = setup when is_pid(worker) ->
        {:noreply, stop(state, thread_id, setup, from)}

      # Already going ahead; the clicks a slow removal draws are not refused.
      %{cancelling: true, snapshot: %{"phase" => "running"}} ->
        {:reply, true, state}

      _ ->
        {:reply, false, state}
    end
  end

  def handle_call({:retry, thread_id}, _from, state) do
    with %{snapshot: snapshot, run_id: run_id, launch: launch} = setup <-
           state.setups[thread_id],
         true <- can_retry?(setup),
         :ok <- Orchestration.retry_prepared(thread_id, run_id) do
      server = self()
      path = snapshot["worktreePath"]
      worker = spawn_link(fn -> rerun(server, thread_id, run_id, launch, path) end)
      state = put_in(state.setups[thread_id], retried(%{setup | awaited: false}, worker))
      broadcast(state, thread_id)
      {:reply, true, state}
    else
      _ -> {:reply, false, state}
    end
  end

  # Progress from the worker: snapshot changes, and notes on what to undo.
  # A cancel can end the setup while the worker's last word waits in the queue.
  def handle_call({:update, thread_id, fun}, _from, state) do
    if get_in(state.setups, [thread_id, :snapshot, "phase"]) == "running",
      do: {:reply, :ok, update(state, thread_id, fun)},
      else: {:reply, :ok, state}
  end

  # What `claim/4` found, known before `git worktree add` so a cancel during the checkout
  # still removes what the add made, and only that.
  def handle_call({:claim, thread_id, claim}, _from, state) when is_map(claim) do
    state =
      if setup = state.setups[thread_id],
        do: put_in(state.setups[thread_id], Map.merge(setup, claim)),
        else: state

    {:reply, :ok, state}
  end

  # A worker from before the lock, running across a release upgrade: it claims only a
  # folder that was free.
  def handle_call({:claim, thread_id, path, new_branch}, from, state),
    do:
      handle_call(
        {:claim, thread_id, %{claimed: path, fresh: true, new_branch: new_branch, lock: nil}},
        from,
        state
      )

  # Started here so that no cancel falls between the task starting and it being known.
  # A cancel can kill the worker while this call waits in the queue.
  def handle_call({:name_branch, thread_id, path, old, text}, {worker, _}, state) do
    case state.setups[thread_id] do
      %{worker: ^worker, run_id: run_id} ->
        naming = rename_later(thread_id, run_id, path, old, text)
        {:reply, :ok, put_in(state.setups[thread_id].naming, naming)}

      _ ->
        {:reply, :ok, state}
    end
  end

  # What a cancel deletes follows the name; HEAD says nothing, as the script can move it.
  # Known before git takes it, as a cancel can come at any point of the rename: then the
  # branch has one name or the other. `to` nil is a rename that failed.
  def handle_call({:renaming, thread_id, run_id, to}, _from, state) do
    case state.setups[thread_id] do
      %{run_id: ^run_id, new_branch: branch} = setup when is_binary(branch) ->
        {:reply, :ok, put_in(state.setups[thread_id], %{setup | renaming: to})}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:renamed, thread_id, run_id}, _from, state) do
    case state.setups[thread_id] do
      %{run_id: ^run_id, renaming: name} = setup when is_binary(name) ->
        setup = %{setup | new_branch: name, renaming: nil}
        {:reply, :ok, put_in(state.setups[thread_id], setup)}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call(:sweeper, _from, state), do: {:reply, state.sweeper, state}

  def handle_call({:naming, thread_id}, _from, state),
    do: {:reply, get_in(state.setups, [thread_id, :naming]), state}

  def handle_call({:uncancellable, thread_id}, _from, state) do
    state =
      if state.setups[thread_id],
        do: put_in(state.setups[thread_id].cancellable, false),
        else: state

    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:unsubscribe, thread_id, pid, ref}, state) do
    watchers =
      case HalC2.Watchers.remove(Map.get(state.watchers, thread_id, %{}), pid, ref) do
        empty when empty == %{} -> Map.delete(state.watchers, thread_id)
        thread_watchers -> Map.put(state.watchers, thread_id, thread_watchers)
      end

    {:noreply, %{state | watchers: watchers}}
  end

  def handle_cast({:awaited, thread_id, launch}, state),
    do: {:noreply, await(state, thread_id, launch)}

  def handle_cast({:interrupted, thread_id, run_id}, state) do
    case state.setups[thread_id] do
      %{run_id: ^run_id, worker: worker} = setup when is_pid(worker) ->
        {:noreply, stop(state, thread_id, setup, nil)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:superseded, thread_id}, state) do
    case state.setups[thread_id] do
      %{snapshot: %{"phase" => "failed"} = snapshot} ->
        {:noreply, if(retryable?(snapshot), do: forget(state, thread_id), else: state)}

      %{snapshot: %{"phase" => "running"}} ->
        {:noreply, put_in(state.setups[thread_id].superseded, true)}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:EXIT, sweeper, _reason}, %{sweeper: sweeper} = state),
    do: {:noreply, %{state | sweeper: nil}}

  def handle_info({:EXIT, worker, reason}, state) do
    case Enum.find(state.setups, fn {_, setup} -> setup.worker == worker end) do
      {thread_id, setup} ->
        state = put_in(state.setups[thread_id].worker, nil)

        state =
          case reason do
            :normal ->
              state

            # Its release lost the race with the user's stop.
            {:shutdown, :interrupted} ->
              stop(state, thread_id, %{setup | worker: nil}, nil)

            {:shutdown, {:failed, message}} ->
              clear_failed(state, thread_id, setup, message)

            {:shutdown, {:cleared, message}} ->
              state = update_in(state.setups[thread_id], &unclaimed/1)
              failed(state, thread_id, setup, message)

            other ->
              Logger.warning("worktree setup for #{thread_id} crashed: #{inspect(other)}")
              clear_failed(state, thread_id, setup, "Worktree setup failed.")
          end

        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:cancelled, thread_id, run_id, from}, state) do
    if from, do: GenServer.reply(from, true)

    case state.setups[thread_id] do
      %{run_id: ^run_id, snapshot: %{"phase" => "running"}} ->
        {:noreply, update(state, thread_id, &finish(&1, "cancelled", nil))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:expire, thread_id, ref}, state) do
    case state.setups[thread_id] do
      %{expiry: {_, ^ref}} ->
        # What was sent meanwhile, or was queued behind it, may wait for the worktree.
        Task.start(fn ->
          GenServer.cast(__MODULE__, {:awaited, thread_id, awaiting_known(thread_id)})
        end)

        {:noreply, forget(state, thread_id)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    watchers =
      for {id, w} <- state.watchers,
          w = HalC2.Watchers.down(w, ref, pid),
          w != %{},
          into: %{},
          do: {id, w}

    {:noreply, %{state | watchers: watchers}}
  end

  # A crash takes every setup with it. A clean stop is the MC's own, which settles its
  # preparing runs as interrupted (`Orchestration.Recovery`).
  @impl true
  def terminate(reason, _state) when reason in [:normal, :shutdown], do: :ok
  def terminate({:shutdown, _}, _state), do: :ok

  def terminate(_crash, state) do
    for {thread_id, %{snapshot: %{"phase" => "running"} = snapshot} = setup} <- state.setups do
      attempt(thread_id, fn ->
        Orchestration.fail_prepared(thread_id, setup.run_id, "failed", failure(@lost),
          hold_queue: snapshot["worktreePath"] == nil
        )
      end)
    end
  end

  # A server updated in place by a release upgrade from before subscriptions had refs kept each
  # thread's watchers as a set of pids, watched without one.
  @impl true
  def code_change(_old, state, _extra) do
    watchers =
      Map.new(state.watchers, fn
        {id, %MapSet{} = pids} ->
          {id, Enum.reduce(pids, %{}, &HalC2.Watchers.add(&2, &1, nil))}

        entry ->
          entry
      end)

    # One from before retries has no launch to run again, so it ends like any other.
    setups =
      Map.new(state.setups, fn {id, setup} ->
        setup = Map.put_new(setup, :superseded, not is_map_key(setup, :launch))
        setup = Map.put_new(setup, :fresh, Map.get(setup, :claimed) != nil)
        # Without its start, a branch made before the upgrade stays.
        setup = setup |> Map.put_new(:lock, nil) |> Map.put_new(:start, nil)
        {id, Map.put_new(setup, :awaited, false)}
      end)

    state = Map.put_new(state, :sweeper, nil)
    {:ok, %{state | watchers: watchers, setups: setups}}
  end

  # Puts a failed setup a retry can run in the thread's place for one, unless one is
  # running, just made the worktree, or is there to retry already. Without a `launch`
  # nothing waits any more, and the one put there goes.
  defp await(state, thread_id, nil) do
    case state.setups[thread_id] do
      %{awaited: true} -> forget(state, thread_id)
      _ -> state
    end
  end

  defp await(state, thread_id, %{run_id: run_id, launch: launch}) do
    case state.setups[thread_id] do
      %{snapshot: %{"phase" => phase}} when phase in ["running", "done"] ->
        state

      %{run_id: ^run_id, snapshot: %{"phase" => "failed"}} = setup ->
        if can_retry?(setup), do: state, else: put_awaited(state, thread_id, run_id, launch)

      _ ->
        put_awaited(state, thread_id, run_id, launch)
    end
  end

  defp put_awaited(state, thread_id, run_id, launch) do
    setup = setup(state, thread_id, run_id, launch)
    snapshot = finish(setup.snapshot, "failed", @awaited)
    track(state, thread_id, %{setup | snapshot: snapshot, awaited: true})
  end

  # A setup of `launch` as it starts, with no worker yet.
  defp setup(state, thread_id, run_id, {project, strategy, _text} = launch) do
    previous = state.setups[thread_id]

    snapshot = %{
      "threadId" => thread_id,
      "phase" => "running",
      "startedAt" => now(),
      "endedAt" => nil,
      "branch" => strategy["branch"],
      "baseRef" => strategy["baseRef"],
      "worktreePath" => nil,
      "setupScript" => nil,
      "stages" => Enum.map(@stages, &stage/1),
      "error" => nil,
      # Clients keep the highest they saw, so a replacing setup counts on.
      "sequence" => if(previous, do: previous.snapshot["sequence"] + 1, else: 0)
    }

    %{
      snapshot: snapshot,
      worker: nil,
      run_id: run_id,
      launch: launch,
      root: project["workspaceRoot"],
      claimed: nil,
      fresh: false,
      new_branch: nil,
      start: nil,
      lock: nil,
      naming: nil,
      renaming: nil,
      cancelling: false,
      cancellable: true,
      superseded: false,
      awaited: false
    }
  end

  # Takes the place of the thread's setup before it, whose way out is called off.
  defp track(state, thread_id, setup) do
    with %{expiry: {timer, _}} <- state.setups[thread_id], do: Process.cancel_timer(timer)
    state = put_in(state.setups[thread_id], setup)
    broadcast(state, thread_id)
    state
  end

  defp forget(state, thread_id) do
    state = %{state | setups: Map.delete(state.setups, thread_id)}

    HalC2.Watchers.notify(
      Map.get(state.watchers, thread_id, %{}),
      {:hal_c2_worktree_setup, thread_id, nil}
    )

    state
  end

  # A setup that failed after it claimed its folder and before its worktree was recorded
  # may have left either: a checkout hook that fails leaves both the worktree and the
  # branch git made, and a retry would trip on them (upstream #29781). They go first, apart
  # from this server, in the worker's place. A recorded worktree stays, for the retry.
  defp clear_failed(state, thread_id, setup, message) do
    if setup.cancellable and is_binary(setup.claimed) and is_binary(setup.lock) and
         setup.snapshot["worktreePath"] == nil do
      worker =
        spawn_link(fn ->
          attempt(thread_id, fn -> HalC2.Git.stop_children(setup.claimed) end)
          attempt(thread_id, fn -> remove_workspace(thread_id, setup) end)
          exit({:shutdown, {:cleared, message}})
        end)

      put_in(state.setups[thread_id], %{setup | worker: worker, cancellable: false})
    else
      failed(state, thread_id, setup, message)
    end
  end

  defp unclaimed(setup),
    do: %{setup | claimed: nil, fresh: false, new_branch: nil, start: nil, lock: nil}

  # A delegated child's caller hears of this failure at once and may hand the task to
  # another agent, so its first message is not run later: the agent's stage ends here.
  # Without a worktree, what was queued behind it waits for a retry.
  defp failed(state, thread_id, setup, message) do
    delegated = Orchestration.delegated?(thread_id)
    hold = setup.snapshot["worktreePath"] == nil

    Orchestration.fail_prepared(thread_id, setup.run_id, "failed", failure(message),
      hold_queue: hold
    )

    update(state, thread_id, fn snapshot ->
      ended = finish(snapshot, "failed", message)
      if delegated, do: set_stage(ended, "agent", "skipped", %{}), else: ended
    end)
  end

  # How a preparation failure is recorded on the run.
  defp failure(message),
    do: %{
      "class" => "validation_error",
      "message" => message,
      "code" => nil,
      "retryable" => false
    }

  defp update(state, thread_id, fun) do
    case state.setups[thread_id] do
      nil ->
        state

      setup ->
        snapshot = fun.(setup.snapshot) |> Map.update!("sequence", &(&1 + 1))
        setup = %{setup | snapshot: snapshot}
        state = put_in(state.setups[thread_id], retain(setup, thread_id))
        broadcast(state, thread_id)
        state
    end
  end

  # A setup that ended starts its way out, once.
  defp retain(%{snapshot: %{"phase" => "running"}} = setup, _thread_id), do: setup
  defp retain(%{expiry: _} = setup, _thread_id), do: setup

  defp retain(setup, thread_id) do
    if not setup.superseded and retryable?(setup.snapshot) do
      setup
    else
      ref = make_ref()
      after_ms = Application.get_env(:hal_c2, :worktree_setup_retention, @retention)
      timer = Process.send_after(self(), {:expire, thread_id, ref}, after_ms)
      Map.put(setup, :expiry, {timer, ref})
    end
  end

  # Failed before the agent's stage began: the run's message has not reached an agent.
  defp retryable?(%{"phase" => "failed", "stages" => stages}),
    do: Enum.any?(stages, &(&1["id"] == "agent" and &1["status"] == "pending"))

  defp retryable?(_snapshot), do: false

  @doc "Whether `setup` may run again: it failed before its agent, its worker has ended, and the thread waits for it."
  def can_retry?(%{worker: nil, superseded: false, snapshot: snapshot}),
    do: retryable?(snapshot)

  def can_retry?(_setup), do: false

  @doc "`setup` as a retry leaves it, with `worker` running it."
  def retried(setup, worker),
    do: %{setup | snapshot: again(setup.snapshot), worker: worker, cancellable: true}

  # `snapshot` as a retry starts it: what the worktree's being there settled stays.
  defp again(snapshot) do
    kept = if snapshot["worktreePath"], do: ~w(fetch checkout submodules), else: []

    stages =
      Enum.map(snapshot["stages"], &if(&1["id"] in kept, do: &1, else: stage(&1["id"])))

    %{
      snapshot
      | "phase" => "running",
        "endedAt" => nil,
        "error" => nil,
        "setupScript" => nil,
        "stages" => stages
    }
    |> Map.update!("sequence", &(&1 + 1))
  end

  defp broadcast(state, thread_id) do
    snapshot = state.setups[thread_id].snapshot

    HalC2.Watchers.notify(
      Map.get(state.watchers, thread_id, %{}),
      {:hal_c2_worktree_setup, thread_id, snapshot}
    )
  end

  # Stops the setup's worker, then cleans up apart; `from`, when a cancel asked, hears
  # when that is done.
  defp stop(state, thread_id, setup, from) do
    if worker = setup.worker do
      Process.unlink(worker)
      stop_process(worker)
    end

    stop_process(setup.naming)
    server = self()

    spawn_link(fn ->
      try do
        cleanup(thread_id, setup)
      after
        send(server, {:cancelled, thread_id, setup.run_id, from})
      end
    end)

    setup = %{setup | worker: nil, cancellable: false, cancelling: true}
    put_in(state.setups[thread_id], setup)
  end

  # A cancelled setup leaves nothing behind: no worktree, no workspace on the thread.
  # Each step goes ahead whatever became of the one before it.
  defp cleanup(thread_id, setup) do
    if path = setup.snapshot["worktreePath"] || setup.claimed do
      attempt(thread_id, fn ->
        HalC2.Terminal.close(%{
          "threadId" => thread_id,
          "terminalId" => "setup",
          "deleteHistory" => true
        })
      end)

      # A checkout cut short leaves what git started still writing.
      attempt(thread_id, fn -> HalC2.Git.stop_children(path) end)
    end

    attempt(thread_id, fn -> remove_workspace(thread_id, setup) end)

    # The worktree is gone, so what was queued behind it is held.
    attempt(thread_id, fn ->
      Orchestration.fail_prepared(thread_id, setup.run_id, "cancelled", nil, hold_queue: true)
    end)
  end

  defp attempt(thread_id, fun) do
    fun.()
  rescue
    error -> Logger.warning("worktree cleanup for #{thread_id}: #{Exception.message(error)}")
  catch
    :exit, reason ->
      # The server's end stopping a step's git ends the cleanup, as it would have
      # outside git, rather than going on to the next step.
      HalC2.Git.exit_if_stopped()
      Logger.warning("worktree cleanup for #{thread_id}: #{inspect(reason)}")
  end

  defp remove_workspace(thread_id, setup) do
    if discard(setup) != [] do
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => thread_id,
        "worktreePath" => nil,
        "branch" => nil
      })
    end

    forget_claim(thread_id)
  end

  @doc """
  Stores a setup's `claim` (`claim/5`) in the repository `root` until its thread has the
  worktree (`forget_claim/1`), for `clear_left/2` to find when this MC ends before.
  """
  def note_claim(thread_id, root, claim),
    do: Store.put_meta(@claims <> thread_id, JSON.encode!(Map.put(claim, :root, root)))

  @doc "The thread has the setup's worktree, or nothing of the setup is left."
  def forget_claim(thread_id), do: Store.delete_meta(@claims <> thread_id)

  @doc """
  Takes away what a setup of `thread_id` that never ended left (`discard/1`), found by
  the claim it stored. `recorded` is the thread's worktree: when it is the setup's, the
  setup got that far and the worktree is only unlocked. A repository that is not there
  now, on a drive not mounted, keeps the claim for the next time.
  """
  def clear_left(thread_id, recorded) do
    with json when is_binary(json) <- Store.meta(Store.path(), @claims <> thread_id) do
      %{"root" => root, "claimed" => path, "lock" => lock} = left = JSON.decode!(json)

      if match?({:ok, _}, HalC2.Git.ok(root, ~w(rev-parse --git-dir))) do
        HalC2.Git.stop_children(path)

        if is_binary(recorded) and recorded in [path | HalC2.Vcs.locked_worktrees(root, lock)] do
          HalC2.Vcs.release_worktree(root, lock)
        else
          discard(%{
            snapshot: %{},
            root: root,
            claimed: path,
            fresh: left["fresh"],
            new_branch: left["new_branch"],
            start: left["start"],
            lock: lock,
            renaming: nil
          })
        end

        forget_claim(thread_id)
      end
    end

    :ok
  end

  defp clear_left(thread_id) do
    thread = HalC2.Streams.get(thread_id, "thread", thread_id)
    clear_left(thread_id, thread["worktreePath"])
  end

  @doc """
  What a setup claims before its `git worktree add` of `branch` at `path`, locked with
  `lock`: the folder (`claimed`), whether it was free (`fresh`), the branch when the add
  will make it (`new_branch`, nil when it was there before), and the commit `start` it
  will make it at, or nil when that is unknown. Merged into the setup.
  """
  def claim(root, path, branch, start, lock) do
    %{
      claimed: path,
      fresh: not File.exists?(path),
      new_branch: if(not HalC2.Vcs.branch?(root, branch), do: branch),
      start: start,
      lock: lock
    }
  end

  @doc """
  Takes away the worktree `setup` made, with the branch it made, and returns the
  worktree's paths. A folder that was free is all the setup's and goes whole; one that
  was there loses only the worktree. Until the setup has recorded its worktree, the one
  git registered with the setup's lock is the setup's; a worktree another process
  registered in the claimed folder meanwhile stays, and its branch with it. A branch
  that was there before the setup stays, and so does one that has commits by now.

  Git makes the branch before it registers the worktree, so the branch goes without one
  too. One somebody else made since the claim, at the same commit and on no checkout, reads
  the same and goes with it.
  """
  def discard(setup) do
    paths = own_worktrees(setup)

    for path <- paths do
      if setup.fresh do
        HalC2.Vcs.clear_worktree(setup.root, path)
      else
        HalC2.Git.run(setup.root, ["worktree", "unlock", path])
        HalC2.Vcs.remove_worktree(%{"cwd" => setup.root, "path" => path, "force" => true})
      end
    end

    if branch = made_branch(setup),
      do: HalC2.Vcs.delete_new_branch(setup.root, branch, setup.start)

    paths
  end

  # A rename cut short leaves the branch under one name or the other. While it has the old
  # one, a branch with the new one is somebody else's.
  defp made_branch(%{new_branch: nil}), do: nil
  defp made_branch(%{new_branch: branch, renaming: nil}), do: branch

  defp made_branch(%{new_branch: branch, renaming: name, root: root}),
    do: if(HalC2.Vcs.branch?(root, branch), do: branch, else: name)

  defp own_worktrees(%{snapshot: %{"worktreePath" => path}}) when is_binary(path), do: [path]
  # Claimed by a worker from before the lock: what is in the folder is taken to be its.
  defp own_worktrees(%{claimed: path, lock: nil}), do: List.wrap(path)
  defp own_worktrees(%{root: root, lock: lock}), do: HalC2.Vcs.locked_worktrees(root, lock)

  # Gone when this returns, so nothing it would write lands after the cancel's own.
  defp stop_process(nil), do: :ok

  defp stop_process(pid) do
    Process.exit(pid, :kill)
    await_exit(pid, @killed_within)
  end

  defp await_exit(pid, timeout \\ :infinity)
  defp await_exit(nil, _timeout), do: :ok

  defp await_exit(pid, timeout) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      timeout -> Process.demonitor(ref, [:flush])
    end
  end

  # --- the worker ------------------------------------------------------------------

  defp run(server, thread_id, run_id, project, strategy, text) do
    root = project["workspaceRoot"]
    set = fn fun -> GenServer.call(server, {:update, thread_id, fun}) end
    status = fn id, status, extra -> set.(&set_stage(&1, id, status, extra)) end
    Orchestration.progress_prepared(thread_id, run_id, "worktree")

    # What an earlier attempt, of any thread, left when the MC ended: its branch may be the
    # one asked for here.
    await_exit(GenServer.call(server, :sweeper))
    clear_left(thread_id)

    # A base or branch that git would read as an option never reaches git.
    for ref <- [strategy["baseRef"], strategy["branch"]],
        is_binary(ref) and String.starts_with?(ref, "-"),
        do: fail("\"#{ref}\" is not a valid branch name.")

    # Fetch first when asked, from the remote the base tracks, and start from what
    # came: a remote that lacks the branch leaves its stale tracking ref unused.
    start_ref =
      case strategy["startFromOrigin"] == true && fetch_source(root, strategy["baseRef"]) do
        {remote, branch} ->
          status.("fetch", "running", %{})
          fetched = fetch(root, remote, branch)
          status.("fetch", "done", %{})
          ref = "#{remote}/#{branch}"

          if fetched == :ok and
               match?(
                 {:ok, _},
                 HalC2.Git.ok(root, ["rev-parse", "--verify", "refs/remotes/#{ref}"])
               ),
             do: ref,
             else: strategy["baseRef"]

        _ ->
          status.("fetch", "skipped", %{})
          strategy["baseRef"]
      end

    # A saved base that no longer resolves gives way, and the setup shows what it used.
    start_ref =
      with true <- strategy["fallbackBase"] == true,
           used when used != start_ref <- usable_base(root, start_ref, strategy) do
        set.(&Map.put(&1, "baseRef", used))
        used
      else
        _ -> start_ref
      end

    status.("checkout", "running", %{})

    # Named here: git's own words for it are "invalid reference" (upstream #34452).
    start =
      case commit(root, start_ref) do
        {:ok, sha} ->
          sha

        :none ->
          fail("Could not create the worktree: the base branch \"#{start_ref}\" was not found.")

        :unknown ->
          nil
      end

    # A client may name the worktree's temporary branch itself (the terminal client
    # does); it is renamed like the MC's own.
    temporary =
      case strategy["branch"] do
        nil -> temporary_branch(root, nil)
        requested -> if temporary?(requested), do: temporary_branch(root, requested)
      end

    branch = temporary || strategy["branch"]

    path =
      case HalC2.Vcs.worktree_path(root, branch) do
        {:ok, path} -> path
        {:error, detail} -> fail("Could not create the worktree: #{detail}")
      end

    lock = HalC2.Vcs.worktree_lock()
    claim = claim(root, path, branch, start, lock)
    note_claim(thread_id, root, claim)
    GenServer.call(server, {:claim, thread_id, claim})

    {path, branch} =
      case HalC2.Vcs.create_worktree(
             %{
               "cwd" => root,
               "refName" => start_ref,
               "newRefName" => branch,
               "path" => path,
               "submodules" => false
             },
             on_progress: &status.("checkout", "running", %{"percent" => &1}),
             # A big checkout, or a slow post-checkout hook, takes what it takes: a
             # deadline killed it and left its branch for the retry to trip on
             # (upstream #23802). The user's cancel stops git and its hook.
             timeout: :infinity,
             lock: lock
           ) do
        {:ok, %{"worktree" => %{"path" => path, "refName" => branch}}} ->
          {path, branch}

        {:error, error} ->
          # Somebody else made it after the claim looked, so it is not this setup's.
          if HalC2.Vcs.branch_taken?(error, branch),
            do: GenServer.call(server, {:claim, thread_id, %{claim | new_branch: nil}})

          fail("Could not create the worktree: #{message(error)}")
      end

    # The thread has it before the setup does: a retry goes on from the setup's worktree,
    # and the agent must not start on a thread that lacks it. Until then the lock finds it.
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => thread_id,
        "worktreePath" => path,
        "branch" => branch
      })

    set.(&Map.merge(&1, %{"worktreePath" => path, "branch" => branch}))
    HalC2.Vcs.release_worktree(root, lock)
    forget_claim(thread_id)

    status.("checkout", "done", %{"percent" => 100})
    submodules(root, path, set, status)

    if branch == temporary,
      do: GenServer.call(server, {:name_branch, thread_id, path, branch, text})

    script_and_agent(server, thread_id, run_id, project, path)
  end

  # A retry goes on from the worktree when the setup got that far. The project is read
  # again, as the retry may be for a script the user has just corrected.
  defp rerun(server, thread_id, run_id, {project, strategy, text}, path) do
    project =
      case HalC2.Shell.row(node(), project["id"]) do
        {"project", row} -> row
        _ -> project
      end

    if path,
      do: script_and_agent(server, thread_id, run_id, project, path),
      else: run(server, thread_id, run_id, project, strategy, text)
  end

  defp script_and_agent(server, thread_id, run_id, project, path) do
    root = project["workspaceRoot"]
    set = fn fun -> GenServer.call(server, {:update, thread_id, fun}) end
    status = fn id, status, extra -> set.(&set_stage(&1, id, status, extra)) end
    Orchestration.progress_prepared(thread_id, run_id, "setup")

    {setup, wait} =
      case setup_script(project, root, path) do
        :none ->
          status.("setup-script", "skipped", %{})
          {nil, nil}

        {:skip, reason} ->
          status.("setup-script", "skipped", %{"detail" => reason})
          {nil, nil}

        {:run, script} ->
          status.("setup-script", "running", %{})
          {script, start_script(thread_id, root, path, script, set)}
      end

    # A blocking script finishes before the agent starts.
    if wait && setup["async"] == false, do: await_script(wait, status, set, fatal: true)

    # So does the branch's rename: an agent reads its branch as it starts, and would go on
    # with the temporary name (upstream #34781). Text generation's own deadline ends one
    # that hangs, and a cancel still stops the setup meanwhile.
    # Past the text writer's own deadline and a minute for git the agent starts anyway, and
    # the name changes under it.
    await_exit(
      GenServer.call(server, {:naming, thread_id}),
      HalC2.TextGeneration.timeout() + 60_000
    )

    GenServer.call(server, {:uncancellable, thread_id})
    status.("agent", "running", %{})

    case release(thread_id, run_id) do
      :ok -> status.("agent", "done", %{})
      :interrupted -> exit({:shutdown, :interrupted})
      {:error, message} -> fail(message)
    end

    if wait && setup["async"] != false, do: await_script(wait, status, set, fatal: false)
    set.(&finish(&1, "done", nil))
  end

  # Submodules get their own stage, shown only when the worktree has any.
  defp submodules(root, path, set, status) do
    if File.exists?(Path.join(path, ".gitmodules")) do
      set.(&add_stage(&1, "submodules", after: "checkout"))
      status.("submodules", "running", %{})

      case HalC2.Vcs.init_submodules(root, path) do
        :ok ->
          status.("submodules", "done", %{})

        :none ->
          status.("submodules", "skipped", %{})

        {:error, detail} ->
          status.("submodules", "warning", %{"detail" => message(detail)})
      end
    end
  end

  defp origin?(root), do: match?({:ok, _}, HalC2.Git.ok(root, ~w(remote get-url origin)))

  @doc """
  The commit a new worktree starts from when its base was saved earlier (a scheduled
  task's, `"fallbackBase"` in its strategy; upstream #31747): `ref` while it names a
  commit, else the default branch of the remote the base was on (or the primary
  remote), fetched first when the strategy starts from origin, else the checkout's
  commit. With none of them, `ref`, for git to report. A base someone asks for now is
  never replaced: the launch refuses it or git fails on it.
  """
  def usable_base(root, ref, strategy) do
    with false <- is_binary(ref) and match?({:ok, _}, commit(root, ref)),
         nil <- remote_default(root, strategy),
         {:ok, sha} <- commit(root, "HEAD") do
      sha
    else
      default when is_binary(default) -> default
      _ -> ref
    end
  end

  # The commit `ref` names: `:none` when git says there is none, `:unknown` when it could
  # not look.
  defp commit(root, ref) when is_binary(ref) do
    args = ~w(rev-parse --verify --quiet --end-of-options)

    case HalC2.Git.run(root, args ++ [ref <> "^{commit}"]) do
      {:ok, %{status: 0, out: sha}} -> {:ok, String.trim(sha)}
      {:ok, %{status: 1}} -> :none
      _ -> :unknown
    end
  end

  defp commit(_root, _ref), do: :unknown

  defp remote_default(root, strategy) do
    remote =
      case fetch_source(root, strategy["baseRef"]) do
        {remote, _} -> remote
        _ -> HalC2.Git.primary_remote(root)
      end

    with "refs/remotes/" <> name = full <- recorded_default(root, remote) do
      if strategy["startFromOrigin"] == true do
        [^remote, branch] = String.split(name, "/", parts: 2)
        HalC2.Git.ok(root, ["fetch", "--", remote, branch])
      end

      if ref?(root, full), do: name
    end
  end

  # `refs/remotes/<remote>/<branch>` for the branch the remote's HEAD names, when it
  # names a commit. `rev-parse`, not `symbolic-ref`: a HEAD left on a branch the remote
  # deleted fails.
  defp recorded_default(root, remote) when is_binary(remote) do
    head = "refs/remotes/#{remote}/HEAD"

    with {:ok, out} <-
           HalC2.Git.ok(root, ["rev-parse", "--verify", "--quiet", "--symbolic-full-name", head]),
         full when full != head <- String.trim(out),
         true <- String.starts_with?(full, "refs/remotes/#{remote}/") do
      full
    else
      _ -> nil
    end
  end

  defp recorded_default(_root, _remote), do: nil

  defp ref?(root, ref),
    do: match?({:ok, _}, HalC2.Git.ok(root, ["rev-parse", "--verify", "--quiet", ref]))

  @default_base "origin/HEAD"

  @doc """
  The base a saved strategy names when nobody chose one: the project's default branch,
  whichever that is when the run starts (`default_base/1`). It is git's own name for it,
  so it reads as what it means wherever a saved base is shown.
  """
  def default_base, do: @default_base

  @doc """
  The project's default branch now, as a base for a new worktree (upstream #27983): the
  one the primary remote records, else that remote's main or master, else the local main
  or master. With none of those, "main", which `usable_base/3` replaces by the
  checkout's commit.
  """
  def default_base(root) do
    remote = HalC2.Git.primary_remote(root)

    remotes =
      if remote, do: ["refs/remotes/#{remote}/main", "refs/remotes/#{remote}/master"], else: []

    found =
      recorded_default(root, remote) ||
        Enum.find(remotes ++ ["refs/heads/main", "refs/heads/master"], &ref?(root, &1))

    case found do
      "refs/remotes/" <> name -> name
      "refs/heads/" <> name -> name
      nil -> "main"
    end
  end

  @doc """
  Whether `project` can take the new worktree a launch asks for, asked before its thread is
  made: `{:error, message}` when its folder is outside any git repository (Upstream
  #34279), or when git cannot make the branch the launch names because another is in its
  way (Upstream #29328). A temporary branch gives way by itself (`temporary_branch/2`).
  """
  @spec check_launch(map, map) :: :ok | {:error, String.t()}
  def check_launch(%{"workspaceRoot" => root} = project, %{"type" => "worktree"} = strategy) do
    branch = strategy["branch"]

    cond do
      outside_git?(root) ->
        {:error,
         "The project \"#{project["title"]}\" (#{root}) is not a git repository, so it has no " <>
           "worktrees. Launch in its folder instead (workspaceStrategy type \"root\")."}

      not is_binary(branch) or branch == "" or temporary?(branch) ->
        :ok

      other = HalC2.Git.branch_in_the_way(root, branch) ->
        {:error,
         "Git cannot make the branch \"#{branch}\" in \"#{project["title"]}\" beside its branch " <>
           "\"#{other}\". Use a name that is not under an existing branch and holds none."}

      true ->
        :ok
    end
  end

  def check_launch(_project, _strategy), do: :ok

  # Only when git says so: one that fails otherwise, or cannot run, leaves the launch to
  # its setup, which shows what is wrong.
  defp outside_git?(root) do
    with true <- File.dir?(root),
         {:ok, %{status: status, err: err}} when status != 0 <-
           HalC2.Git.run(root, ~w(rev-parse --git-dir)) do
      err =~ "not a git repository"
    else
      _ -> false
    end
  end

  # The question `check_remote_base/2` asks never opens a prompt: a sign-in only the user
  # could answer is no answer.
  @no_prompt [
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_ASKPASS", "false"},
    {"SSH_ASKPASS_REQUIRE", "never"},
    {"GCM_INTERACTIVE", "never"}
  ]

  @doc """
  Whether a launch that fetches first can still get its base, asked before its thread is
  made: `{:error, message}` when the remote answers that it has no such branch
  (hal-c2#3146). The remote is asked only when its answer decides the launch. A base
  with a local branch, tag or commit of its own starts from that when the fetch brings
  nothing, and a saved one (`"fallbackBase"`) gives way (`usable_base/3`). A remote that
  gives no clear answer within `HalC2.Vcs.status_fetch_wait/0` (offline, a refused
  sign-in) leaves the launch to its setup.

  Runs git in the calling process, the caller's own request.
  """
  @spec check_remote_base(Path.t(), map) :: :ok | {:error, String.t()}
  def check_remote_base(
        root,
        %{"type" => "worktree", "startFromOrigin" => true, "baseRef" => base} = strategy
      )
      when is_binary(base) and base != "" do
    with true <- strategy["fallbackBase"] != true,
         # The setup refuses one git would read as an option.
         false <- String.starts_with?(base, "-"),
         {remote, ref, sources} <- only_remote(root, base),
         {:ok, %{status: 2}} <-
           HalC2.Git.run(root, ["ls-remote", "--exit-code", "--", remote | sources],
             timeout: HalC2.Vcs.status_fetch_wait(),
             max_bytes: 64 * 1024,
             env: @no_prompt
           ) do
      {:error, missing_base(root, base, remote, ref)}
    else
      _ -> :ok
    end
  end

  def check_remote_base(_root, _strategy), do: :ok

  defp missing_base(root, base, remote, ref) do
    "refs/remotes/" <> name = ref
    lost = if full_name(root, ref), do: "has deleted", else: "does not have"

    advice =
      case HalC2.Git.ok(root, ["symbolic-ref", "--quiet", "refs/remotes/#{remote}/HEAD"]) do
        {:ok, head} when head in [ref, ref <> "\n"] ->
          "Run `git remote set-head #{remote} --auto` in #{root} to point \"#{remote}/HEAD\" at its default branch now, " <>
            "or launch from that branch."

        _ ->
          "Launch from a branch it still has."
      end

    "The base ref \"#{base}\" names \"#{name}\", a branch the remote \"#{remote}\" #{lost}. " <>
      advice
  end

  # `{remote, tracking ref, the remote's refs}` when only the remote's copy of `base` can
  # start a worktree: `base` is a remote-tracking ref, or names nothing here but the
  # branch the setup would fetch. nil when anything local does.
  defp only_remote(root, base) do
    case full_name(root, base) do
      "refs/remotes/" <> _ = ref ->
        Enum.find_value(HalC2.Git.remotes(root), fn remote ->
          case sources(root, remote, ref) do
            [] -> nil
            sources -> {remote, ref, sources}
          end
        end)

      nil ->
        # A commit the checkout lacks can be fetched by its full id, which no ref names.
        with false <- Regex.match?(~r/^([0-9a-f]{40}|[0-9a-f]{64})$/i, base),
             {remote, branch} <- fetch_source(root, base),
             true <- remote in HalC2.Git.remotes(root) do
          branch = String.replace_prefix(branch, remote <> "/", "")
          {remote, "refs/remotes/#{remote}/#{branch}", [branch]}
        else
          _ -> nil
        end

      _local ->
        nil
    end
  end

  # The full name of the ref `name` stands for, "" for a commit named another way, or nil
  # when it names nothing.
  defp full_name(root, name) do
    args = ~w(rev-parse --verify --quiet --symbolic-full-name --end-of-options)

    case HalC2.Git.ok(root, args ++ [name]) do
      {:ok, out} -> String.trim(out)
      _ -> nil
    end
  end

  # The refs of `remote` its fetch refspecs copy to the tracking ref `ref`. Not always a
  # branch: GitHub's `refs/pull/*/head` is often fetched to `refs/remotes/origin/pr/*`.
  defp sources(root, remote, ref) do
    case HalC2.Git.ok(root, ["config", "--get-all", "remote.#{remote}.fetch"]) do
      {:ok, out} ->
        for spec <- String.split(out, "\n", trim: true),
            [from, to] <- [spec |> String.trim_leading("+") |> String.split(":", parts: 2)],
            source = source(from, String.split(to, "*", parts: 2), ref),
            do: source

      _ ->
        []
    end
  end

  defp source(from, [ref], ref), do: from

  # `*` may stand for nothing, as in the rule a pull request's checkout adds.
  defp source(from, [before, rest], ref) do
    middle = byte_size(ref) - byte_size(before) - byte_size(rest)

    if middle >= 0 and String.starts_with?(ref, before) and String.ends_with?(ref, rest),
      do: String.replace(from, "*", binary_part(ref, byte_size(before), middle))
  end

  defp source(_from, _to, _ref), do: nil

  # The remote and branch `base` tracks, a remote-tracking ref (`origin/main`), else
  # origin's branch of its name; nil without any of those.
  defp fetch_source(root, base) do
    config = &HalC2.Git.ok(root, ["config", "--get", "branch.#{base}.#{&1}"])

    with {:ok, remote} <- config.("remote"),
         remote when remote not in ["", "."] <- String.trim(remote),
         {:ok, merge} <- config.("merge") do
      {remote, String.replace_prefix(String.trim(merge), "refs/heads/", "")}
    else
      _ -> remote_tracking(root, base) || if(origin?(root), do: {"origin", base})
    end
  end

  defp remote_tracking(root, base) when is_binary(base) do
    with {:ok, _} <-
           HalC2.Git.ok(root, ["rev-parse", "--verify", "--quiet", "refs/remotes/#{base}"]),
         {:ok, remotes} <- HalC2.Git.ok(root, ~w(remote)) do
      remotes
      |> String.split("\n", trim: true)
      |> Enum.sort_by(&byte_size/1, :desc)
      |> Enum.find_value(fn remote ->
        case String.split(base, remote <> "/", parts: 2) do
          ["", branch] when branch != "" -> {remote, branch}
          _ -> nil
        end
      end)
    else
      _ -> nil
    end
  end

  defp remote_tracking(_root, _base), do: nil

  # A fetch that lost a ref's lock to another fetch (a background `git fetch` of the
  # editor's, say) is tried once more; one that still cannot update the ref fails the
  # setup, as starting from the old ref would quietly start from the wrong commit. A
  # git whose exit never reached the MC (`HalC2.Git.run/3`'s error) is tried once more
  # too, and fails the setup the second time: what it did to the ref is unknown.
  # `:gone` when the remote no longer has the branch: the rest of it is fetched instead,
  # and the tracking ref left of the branch is not what the remote has.
  defp fetch(root, remote, branch, tries \\ 2) do
    case HalC2.Git.ok(root, ["fetch", "--", remote, branch]) do
      {:ok, _} ->
        :ok

      {:error, reason} when is_binary(reason) and tries > 1 ->
        Logger.warning("fetching #{branch} from #{remote} for a worktree: #{reason}; retrying")
        fetch(root, remote, branch, tries - 1)

      {:error, reason} when is_binary(reason) ->
        fail("Could not fetch \"#{branch}\" from \"#{remote}\": #{reason}. Try again.")

      {:error, {_, err}} when is_binary(err) ->
        cond do
          err =~ "couldn't find remote ref" ->
            with :ok <- HalC2.Vcs.Fetches.fetch(root, remote, :infinity), do: :gone

          not (err =~ "cannot lock ref") ->
            :error

          tries > 1 ->
            fetch(root, remote, branch, tries - 1)

          true ->
            fail(
              "Could not fetch \"#{branch}\" from \"#{remote}\": a local reference could not be updated. Another git command may be running; try again."
            )
        end

      _ ->
        :error
    end
  end

  # `hal-c2/<8 hex>`, or `hal-c2-<8 hex>` in a repository with a branch named `hal-c2`,
  # where git cannot put a branch under `hal-c2/`. Clients generate `hal-c2/<uuid>` too.
  @temporary ~r/^hal-c2[\/-](?:[0-9a-f]{8}|[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})$/

  @doc "Whether `branch` is a worktree's temporary branch, renamed from the first message."
  def temporary?(branch), do: Regex.match?(@temporary, String.downcase(String.trim(branch)))

  @doc """
  A temporary branch git can create in `root`: `requested` (a client's) when nothing is
  in its way, else `hal-c2/<hex>`, else `hal-c2-<hex>`.
  """
  def temporary_branch(root, requested) do
    hex = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    [requested, "hal-c2/" <> hex, "hal-c2-" <> hex]
    |> Enum.reject(&is_nil/1)
    |> Enum.find(&(not HalC2.Git.branch_path_taken?(root, &1)))
    |> Kernel.||("hal-c2-" <> hex)
  end

  @doc """
  The script to run in a new worktree at `path`: `{:run, script}` for the first of the
  project's saved actions marked to run on worktree creation. An untrusted project
  returns `{:skip, reason}` before either its saved or checked-in script can run. Once
  trusted, a checked-in script still waits to be imported or saved; no marked script
  returns `:none`. Like the clients' import, the first marked script wins; the file has
  no per-platform field, so a Windows variant has to come after the POSIX one.
  """
  def setup_script(project, _root, path) do
    saved = Enum.find(saved_scripts(project), &setup?/1)
    declared = if saved, do: nil, else: Enum.find(HalC2.ProjectFile.scripts(path), &setup?/1)

    cond do
      saved == nil and declared == nil -> :none
      not HalC2.Projects.trusted?(project) -> {:skip, @untrusted}
      saved -> {:run, saved}
      true -> {:skip, @import_required}
    end
  end

  defp setup?(script), do: script["runOnWorktreeCreate"] == true

  # The project's actions as the clients resolve them (`resolveProjectScripts`): its own
  # list in settings, else the environment's defaults once the legacy fields are folded.
  # Before that, the legacy `projectScriptOverrides` map an older version left (null there
  # meant the defaults; what is not null is carried over as the MC starts,
  # `HalC2.Settings.CarryOver`), else the scripts its row carries, else the defaults. TS
  # clients write that map back too, with `projectSettingsFolded`: it only repeats the
  # overrides there, so a project they lack was reset.
  defp saved_scripts(project) do
    {settings, _} = HalC2.Settings.get()
    id = project["id"]
    defaults = settings["defaultProjectScripts"] || []
    legacy = settings["projectScriptOverrides"] || %{}
    own = project["scripts"] || []

    cond do
      is_list(
        scripts = get_in(settings, ["projectSettingsOverrides", id, "defaultProjectScripts"])
      ) ->
        scripts

      settings["projectSettingsFolded"] == true ->
        defaults

      is_map_key(legacy, id) and not is_map_key(settings, "projectSettingsFolded") ->
        legacy[id] || defaults

      true ->
        if own == [], do: defaults, else: own
    end
  end

  @doc """
  What a setup script's terminal adds to its environment: where the project and the
  worktree are, as project scripts the clients run see them (the T3CODE_ names are what
  scripts written before the rename use). It can run before a client attaches, so
  nothing advertises truecolor: tools that probe for it wait on a reply nobody sends.
  """
  def script_env(root, path) do
    %{
      "COLORTERM" => "",
      "HAL_C2_PROJECT_ROOT" => root,
      "T3CODE_PROJECT_ROOT" => root,
      "HAL_C2_WORKTREE_PATH" => path,
      "T3CODE_WORKTREE_PATH" => path
    }
  end

  @doc """
  What the terminal's shell runs for `command`: it prints `sentinel` and `start` on a
  line of its own as it begins, so what the shell's startup prints before that is not its
  output, and `sentinel` with its exit status as it ends. The script is one quoted word,
  so a syntax error in it is its exit status and not the wrapper's, and it may end in a
  comment or hold a here-document. It runs in a child, so it may `exit`: a subshell that
  keeps the functions the user's shell startup defined, or for fish and Nushell, which
  have none, a new one of them.
  """
  def wrap_script(command, shell, sentinel) do
    body = command |> String.trim_trailing() |> String.replace(~r/\r\n?/, "\n")
    start = "printf '\\n#{sentinel}start\\n'"

    case HalC2.Terminal.shell_name(shell || "") do
      "fish" ->
        # In fish's single quotes a backslash escapes a quote or a backslash.
        quoted = body |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")

        "#{start}; #{shell} -c '#{quoted}'; printf '\\n#{sentinel}%s\\n' $status"

      # No `$?` and no `printf` (upstream #29461): a command that fails is an error to
      # catch, and its status is in the environment, below zero for a signal.
      "nu" ->
        run = "^$nu.current-exe --login --commands #{nu_string(body)}"
        shown = "if $e != null and $e.exit_code? == null { print -e $e.msg }"
        failed = "if $env.LAST_EXIT_CODE == 0 { $env.LAST_EXIT_CODE = 1 }"
        code = "$env.LAST_EXIT_CODE"

        Enum.join(
          [
            ~s(print "\\n#{sentinel}start"),
            "#{code} = 0",
            "try { #{run} } catch {|e| #{shown}; #{failed} }",
            "let hal_c2_status = if #{code} < 0 { 128 - #{code} } else { #{code} }",
            ~s[print $"\\n#{sentinel}($hal_c2_status)"]
          ],
          "; "
        )

      # An interactive zsh takes `#` for a command unless told, before it reads the line.
      "zsh" ->
        "setopt interactive_comments\n" <> subshell(start, body, sentinel)

      _ ->
        subshell(start, body, sentinel)
    end
  end

  defp subshell(start, body, sentinel) do
    quoted = String.replace(body, "'", "'\\''")
    "( #{start}; eval '#{quoted}' ); printf '\\n#{sentinel}%s\\n' \"$?\""
  end

  # `text` in Nushell's double quotes, which take backslash escapes and no variables.
  defp nu_string(text) do
    escaped =
      Regex.replace(~r/["\\\x00-\x1f]/, text, fn
        char when char in [~S("), "\\"] -> "\\" <> char
        <<code>> -> "\\u{#{Integer.to_string(code, 16)}}"
      end)

    ~s("#{escaped}")
  end

  # What follows the script in its terminal: the shell again, for whoever opens it.
  defp then_shell(shell) do
    program = "'" <> String.replace(shell || "/bin/sh", "'", "'\\''") <> "'"

    case HalC2.Terminal.shell_name(shell || "") do
      "zsh" -> "exec #{program} -o nopromptsp"
      "nu" -> "exec #{nu_string(shell)}"
      _ -> "exec #{program}"
    end
  end

  @doc """
  Adds `data` from a terminal to `partial`, the line it was still writing: `{lines,
  partial}`. A carriage return ends a line too, so a redrawn progress bar is one line per
  redraw. Lines come without terminal control; of an endless line only the tail is kept.
  """
  def script_lines(partial, data) do
    {lines, [rest]} = (partial <> data) |> String.split(~r/\r\n|\r|\n/) |> Enum.split(-1)

    rest =
      if byte_size(rest) > @partial_max,
        do: String.slice(rest, -@partial_max..-1//1),
        else: rest

    {Enum.map(lines, &plain/1), rest}
  end

  defp plain(line) do
    line
    |> String.replace(@terminal_control, "")
    |> String.replace(@stray_control, "")
    |> String.trim_trailing()
  end

  # Runs the script in the thread's "setup" terminal; its exit status comes back as a
  # line the wrapper prints after it, under a token nothing the script prints can know.
  # The script is the shell's argument, as anything typed into a starting shell can be
  # read by whatever its startup runs. A retry's script gets a shell of its own too.
  # Nil when cmd.exe is all there is: it cannot say when a script ends (upstream #23576).
  defp start_script(thread_id, root, path, script, set) do
    # Written for the shell that starts, which is not `SHELL` when that is not there or
    # names its options too ("/usr/bin/fish --login").
    shell = with [program | _] <- HalC2.Terminal.shell(), do: program

    if shell && HalC2.Terminal.shell_name(shell) == "cmd" do
      terminal(:close, [%{"threadId" => thread_id, "terminalId" => "setup"}])
      detail = "cmd.exe is not supported for setup scripts. Install PowerShell and try again."
      set.(&set_stage(&1, "setup-script", "failed", %{"detail" => detail}))
      if script["async"] == false, do: fail(detail)
    else
      start_script(thread_id, root, path, script, set, shell)
    end
  end

  defp start_script(thread_id, root, path, script, set, shell) do
    sentinel = "__hal_c2_setup_#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}_"
    command = wrap_script(script["command"], shell, sentinel) <> "\n" <> then_shell(shell)
    terminal = %{"threadId" => thread_id, "terminalId" => "setup"}

    input =
      Map.merge(terminal, %{
        "cwd" => path,
        "command" => command,
        "env" => Map.merge(%{"NO_COLOR" => "1", "FORCE_COLOR" => "0"}, script_env(root, path))
      })

    with {:ok, _} <- terminal(:close, [Map.put(terminal, "deleteHistory", true)]),
         {:ok, %{"status" => status}} when status != "error" <- terminal(:attach, [input, self()]) do
      set.(
        &Map.put(&1, "setupScript", %{
          "name" => script["name"],
          "command" => script["command"],
          "terminalId" => "setup"
        })
      )

      {thread_id, sentinel, now_ms() + start_timeout()}
    else
      _ -> fail("Could not start the setup script.")
    end
  end

  defp start_timeout,
    do: Application.get_env(:hal_c2, :worktree_setup_start_timeout, @start_timeout)

  defp now_ms, do: System.monotonic_time(:millisecond)

  # The terminal service may be down; that is a script that cannot start.
  defp terminal(fun, args) do
    apply(HalC2.Terminal, fun, args)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp await_script({thread_id, sentinel, deadline}, status, set, opts) do
    script = %{start: sentinel <> "start", exit: ~r/^#{sentinel}(\d+)$/, deadline: deadline}

    case read_script({thread_id, "setup"}, script, set) do
      :not_started ->
        # Its shell goes too, or the script could still begin after this says it did not.
        terminal(:close, [%{"threadId" => thread_id, "terminalId" => "setup"}])
        status.("setup-script", "failed", %{"detail" => "did not start"})

        if opts[:fatal] do
          seconds = div(start_timeout(), 1000)
          fail("The setup script did not start within #{seconds} seconds.")
        end

      # Nothing is left to read in a shell whose script went well; a failed one stays open
      # with its error.
      {0, tail} ->
        terminal(:close, [%{"threadId" => thread_id, "terminalId" => "setup"}])
        status.("setup-script", "done", %{"detail" => "exited with 0", "tail" => tail})

      {nil, tail} ->
        status.("setup-script", "failed", %{
          "detail" => "exited with no exit code",
          "tail" => tail
        })

        if opts[:fatal], do: fail("Setup script exited with no exit code.")

      {code, tail} ->
        status.("setup-script", "failed", %{"detail" => "exited with #{code}", "tail" => tail})
        if opts[:fatal], do: fail("Setup script exited with #{code}.")
    end
  end

  # Reads the terminal from the wrapper's first line to its last or the terminal's end,
  # which leaves no exit status, keeping the last lines as the stage's tail. Without that
  # first line by the deadline, nothing is running and nothing will end: `:not_started`.
  # Until then the tail is what the shell's startup prints, the line it is still writing
  # included, as it may be asking the user something in the setup terminal. `set` gets
  # each change to the snapshot.
  @doc false
  def read_script(key, script, set), do: collect(key, script, false, "", [], set)

  defp collect(key, script, started, partial, tail, set) do
    wait = if started, do: :infinity, else: max(script.deadline - now_ms(), 0)

    receive do
      {:hal_c2_terminal, ^key, %{"type" => "output", "data" => data}} ->
        {lines, rest} = script_lines(partial, data)
        was = if started, do: tail, else: shown(script, tail, partial)

        case from_start(started, lines, script.start) do
          {true, lines} when started ->
            output(key, script, lines, rest, tail, set)

          # The script begins: what the startup printed leaves the tail.
          {true, lines} ->
            if was != [], do: set.(&set_stage(&1, "setup-script", "running", %{"tail" => []}))
            output(key, script, lines, rest, [], set)

          {false, startup} ->
            next = tail(tail, startup)
            shown = shown(script, next, rest)

            if shown != was,
              do: set.(&set_stage(&1, "setup-script", "running", %{"tail" => shown}))

            collect(key, script, false, rest, next, set)
        end

      {:hal_c2_terminal, ^key, %{"type" => type}} when type in ~w(exited closed) ->
        {nil, tail}

      {:hal_c2_terminal, ^key, _event} ->
        collect(key, script, started, partial, tail, set)
    after
      wait -> :not_started
    end
  end

  defp output(key, script, lines, partial, tail, set) do
    {output, rest} = Enum.split_while(lines, &(not Regex.match?(script.exit, &1)))
    next = tail(tail, output)

    case rest do
      [last | _] ->
        [_, code] = Regex.run(script.exit, last)
        {String.to_integer(code), next}

      [] ->
        if next != tail,
          do: set.(&set_stage(&1, "setup-script", "running", %{"tail" => next}))

        collect(key, script, true, partial, next, set)
    end
  end

  # The startup's lines and the one it is still writing, unless that is the start line
  # arriving in pieces.
  defp shown(script, tail, partial) do
    line = plain(partial)
    if String.starts_with?(script.start, line), do: tail, else: tail(tail, [line])
  end

  defp from_start(true, lines, _start), do: {true, lines}

  defp from_start(false, lines, start) do
    case Enum.split_while(lines, &(&1 != start)) do
      {startup, []} -> {false, startup}
      {_startup, [_start | lines]} -> {true, lines}
    end
  end

  defp tail(tail, lines) do
    shown = lines |> Enum.reject(&(&1 == "")) |> Enum.map(&String.slice(&1, 0, @line_max))
    Enum.take(tail ++ shown, -@tail_lines)
  end

  # The temporary branch gets a name from the first message, while the setup script runs.
  # The worktree works on its temporary branch if that fails. A cancel stops it.
  defp rename_later(thread_id, run_id, path, old, text) do
    {:ok, naming} =
      Task.start(fn ->
        renaming = &GenServer.call(__MODULE__, {:renaming, thread_id, run_id, &1})

        with {:ok, %{"branch" => generated}} <- HalC2.TextGeneration.branch_name(path, text || ""),
             name when name != "" <- sanitize(generated) do
          case HalC2.Vcs.rename_branch(path, old, name, renaming) do
            {:ok, new} ->
              HalC2.Vcs.Watch.refresh(path)
              GenServer.call(__MODULE__, {:renamed, thread_id, run_id})

              Orchestration.dispatch(%{
                "type" => "thread.metadata.update",
                "threadId" => thread_id,
                "branch" => new,
                "worktreePath" => path
              })

            {:error, reason} ->
              renaming.(nil)

              Orchestration.warn_prepared(
                thread_id,
                run_id,
                "The branch was not renamed",
                message(reason)
              )
          end
        else
          {:error, reason} ->
            Logger.warning("branch name not generated: #{HalC2.ProviderEnding.summary(reason)}")

          _ ->
            :ok
        end
      end)

    naming
  end

  defp sanitize(raw) do
    raw
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/['"`]/, "")
    |> String.replace(~r/[^a-z0-9\/_-]+/, "-")
    |> String.replace(~r/\/+/, "/")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
    |> String.slice(0, 64)
  end

  # --- snapshots -------------------------------------------------------------------

  defp stage(id),
    do: %{
      "id" => id,
      "status" => "pending",
      "startedAt" => nil,
      "endedAt" => nil,
      "percent" => nil,
      "detail" => nil,
      "tail" => []
    }

  defp add_stage(snapshot, id, after: previous) do
    index = Enum.find_index(snapshot["stages"], &(&1["id"] == previous)) + 1
    %{snapshot | "stages" => List.insert_at(snapshot["stages"], index, stage(id))}
  end

  @doc false
  def set_stage(snapshot, id, status, extra) do
    at = now()

    stages =
      Enum.map(snapshot["stages"], fn
        %{"id" => ^id} = stage ->
          stage
          |> Map.merge(extra)
          |> Map.update!("detail", &clamp(&1, @detail_max))
          |> Map.put("status", status)
          |> then(
            &if(status == "running" and &1["startedAt"] == nil,
              do: Map.put(&1, "startedAt", at),
              else: &1
            )
          )
          |> then(
            &if(status in ~w(done skipped failed warning),
              do: Map.put(&1, "endedAt", at),
              else: &1
            )
          )

        stage ->
          stage
      end)

    %{snapshot | "stages" => stages}
  end

  @doc """
  `snapshot` ended as `phase` (`done`, `failed` or `cancelled`) with `error`. A stage still
  running ends with it; one that never started stays as it was.
  """
  def finish(snapshot, phase, error) do
    at = now()
    settled = if phase == "cancelled", do: "skipped", else: phase

    stages =
      Enum.map(snapshot["stages"], fn
        %{"status" => "running"} = stage -> %{stage | "status" => settled, "endedAt" => at}
        stage -> stage
      end)

    Map.merge(snapshot, %{
      "phase" => phase,
      "endedAt" => at,
      "error" => clamp(error, @error_max),
      "stages" => stages
    })
  end

  defp clamp(nil, _max), do: nil

  defp clamp(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  defp fail(message), do: exit({:shutdown, {:failed, message}})

  defp message(%{"message" => message}), do: message
  defp message(%{"detail" => detail}) when is_binary(detail), do: detail
  defp message(reason), do: HalC2.ProviderEnding.words(reason)

  defp now, do: HalC2.Orchestration.Entities.now()
end
