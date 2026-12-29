defmodule HalC2.Flows.Live do
  @moduledoc """
  One per flow that is on, or that is running (a flow that is off still runs by hand):
  it holds the flow's triggers and runs it one run at a time.

  Its triggers are armed while the flow is on: a schedule trigger is a timer record
  (`HalC2.ScheduledTasks.put_flow_task/1`), and Slack, tool and GitHub triggers are
  entries in the `HalC2.Flows.Triggers` registry that `HalC2.Flows.slack_event/1`,
  `HalC2.Flows.tools/0` and `HalC2.Flows.GitHubPoll` look up. They go with the process.
  A GitHub trigger is also an arm record in the store's meta
  (`flow-github-arm:<flowId>:<nodeId>`): the repository it watches, the moment it
  hears from, the turning on it was armed under (the flow's `enabledId`, new each
  time it is turned on from off) and an id naming that arming. The MC restarting
  arms it again from the same moment, so what happened while it was down still
  starts the flow. A flow turned on hears from when it was (`enabledAt`), however
  late its Live arms it; a node added, pointed elsewhere or let go of a hold after
  its Live armed the flow hears from then, and one added or pointed elsewhere
  before, from then too: the commit that points a node at a repository stamps it
  `boundAt` (`bind/2`). A Live stopping drops only the
  records of its own arms, so one a Live started after it wrote stays. A schedule's
  record stays
  when the flow goes off, turned off with it, so its next run and run history — what
  the scheduled tasks settings show for a scheduled task's flow — survive a pause;
  it goes only when its node or its flow does (`HalC2.Flows.boot/0`, `HalC2.Flows.drop/1`).

  Each trigger carries a key; the first run a key starts is kept as a receipt in the
  store's meta (`flow-receipt:<flowId>:<key>`), so a trigger delivered again (a Slack
  retry, a schedule fired twice) answers the same run instead of starting another, as
  `HalC2.Orchestration.dispatch_once` does for messages. A receipt outlives its run, on
  a clock of its own, so a key delivered again after its run was pruned still starts
  nothing: it stays `@receipts_s` from when it was written. A GitHub one stays
  `@github_receipts_s`, and after that until no look of its repository can deliver it
  again (`HalC2.Flows.GitHubPoll.checked/0`): the poller delivers an event again until
  its repository's cursor moves past it, however many runs that look started.
  Receipts are swept as runs are pruned, and go with their flow (`HalC2.Flows.drop/1`).
  A trigger that arrives while a run is going waits; triggers from the same source
  that `coalesce` join one queued run, and each other source queues its own. A run
  waiting on a proposal (`HalC2.Flows.Nodes.Proposal`) is not going: it gives up its
  turn as it starts to wait (`waits/2`), so the next run goes, and once decided it
  walks on beside whatever run is going then. A flow that needs runs kept apart past
  a proposal says so with a lock (`HalC2.Flows.Nodes.Lock`). Only a
  trigger fired by hand starts a flow that is off or held: one armed as the flow was
  turned off is refused.

  A run's task is linked to its Live, so a Live that crashes takes its run with it, and
  ends what it was running and had queued as it goes. One killed outright cannot, so a
  Live starting takes over its flow's runs: it waits for a task the last one left to be
  gone, then ends what that one left queued, running or waiting, before it accepts a
  trigger. A run waiting on a proposal (`HalC2.Flows.Nodes.Proposal`) is the exception
  to each: whatever stops, it waits on, and the flow's next Live takes it up again.
  """

  use GenServer, restart: :temporary

  alias HalC2.Flows
  alias HalC2.Flows.{GitHubEvents, GitHubPoll, Nodes, Run}
  alias HalC2.{Patch, ScheduledTasks, Store, StreamState, Streams}

  @runs_kept 20
  # A week: far longer than any source delivers a key again (Slack retries within
  # minutes, a schedule's timer fires an overdue time again as the MC starts, and a
  # tool call's key is its own), and short enough that a busy flow's receipts, swept
  # as its runs are pruned, do not pile up.
  @receipts_s 7 * 86_400
  # Far longer than a repository's looks can fail and deliver the same events again.
  @github_receipts_s 30 * 86_400
  @ended ~w(completed failed cancelled)
  @stopped "The flow stopped during this run."
  @trigger_kinds [:schedule, :slack, :mcp, :alert, :github, :turn, :page]

  def start_link(flow_id), do: GenServer.start_link(__MODULE__, flow_id, name: via(flow_id))

  defp via(flow_id), do: {:via, Registry, {HalC2.Flows.Registry, flow_id}}

  # No registry yet (scheduled tasks boot before the flows) means no Live either. The
  # registry forgets a Live a moment after it stops: one found there that has stopped
  # is no Live, or a flow whose Live just died would not be started again.
  defp whereis(flow_id) do
    with reg when is_pid(reg) <- Process.whereis(HalC2.Flows.Registry),
         [{pid, _}] <- Registry.lookup(HalC2.Flows.Registry, flow_id),
         true <- Process.alive?(pid) do
      pid
    else
      _ -> nil
    end
  end

  @doc "Whether the flow has a Live, one still starting among them."
  def running?(flow_id), do: whereis(flow_id) != nil

  @doc """
  The flow's Live, started if needed. One that cannot start exits with
  `{:not_started, message}`, the message a person reads.
  """
  def ensure(flow_id) do
    case DynamicSupervisor.start_child(HalC2.Flows.Lives, {__MODULE__, flow_id}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
      {:error, reason} -> exit({:not_started, not_started(reason)})
    end
  end

  defp not_started({error, _stack}) when is_exception(error),
    do: "The flow could not start: " <> Exception.message(error)

  defp not_started(reason), do: "The flow could not start: " <> inspect(reason)

  @doc """
  Why a call to a flow's Live exited with `reason`, for a log line or an error a person
  reads: without the call, which holds the trigger's values.
  """
  def exit_text({:not_started, message}) when is_binary(message), do: message
  def exit_text({reason, {GenServer, :call, _}}), do: exit_text(reason)
  def exit_text({%{__exception__: true} = error, _}), do: inspect(error.__struct__)
  def exit_text(reason) when is_atom(reason), do: Exception.format_exit(reason)
  def exit_text(_reason), do: "it stopped"

  @doc """
  Cancels the flow's run and what waited, disarms its triggers, and stops it. The Live
  drops its own arm records as it stops, before another can start and write its own.
  """
  def stop(flow_id) do
    case whereis(flow_id) do
      nil ->
        # A Live that crashed while its flow was on left its arms: they end here
        # too, each only as it was read, not as a Live started since wrote it.
        for {meta, text} <- Store.metas(Store.path(), arm_prefix(flow_id)),
            Store.meta(Store.path(), meta) == text,
            do: Store.delete_meta(meta)

      pid ->
        GenServer.call(pid, :shutdown)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Brings the flow's Live in line with whether the flow is on now: armed while it
  is, and otherwise stopped as `stop/1` does. It is decided in the Live, started if
  need be, so a flow turned off and on again at once ends as the last turn left it,
  however their calls cross: the arm records are only ever written and dropped there.
  A Live busy past the wait arms once it is free. Answers `{:error, message}` when the
  flow is on and its Live could not start or stopped before arming it; the GitHub
  poller starts it again each round (`HalC2.Flows.GitHubPoll`).
  """
  def sync(flow_id) do
    live_call(flow_id, :sync, Application.get_env(:hal_c2, :flow_live_sync_ms, 5_000))
  catch
    :exit, {:timeout, _} ->
      :ok

    :exit, reason ->
      if Flows.get(flow_id)["enabled"] == true do
        {:error, not_armed(reason)}
      else
        # A flow turned on meanwhile has its timers armed again after these writes.
        disable_timers(flow_id)
        if Flows.get(flow_id)["enabled"] == true, do: rearm(flow_id), else: :ok
      end
  end

  defp not_armed({:not_started, message}), do: message

  defp not_armed(_reason),
    do: "The flow could not start: it stopped before its triggers were armed. HAL-C2 tries again."

  @doc """
  Arms the flow's triggers again after its nodes changed. A flow that is on with no
  Live (Lives are temporary: one crashed, or stopped before taking a run) gets one,
  as `sync/1` starts it, or its edit would arm nothing.
  """
  def rearm(flow_id) do
    case whereis(flow_id) do
      nil -> if Flows.get(flow_id)["enabled"] == true, do: sync(flow_id), else: :ok
      pid -> GenServer.call(pid, :rearm)
    end
  catch
    :exit, _ -> :ok
  end

  @doc """
  Fires the flow from one of its sources: `%{node_id, payload, key, summary, coalesce}`,
  and `by_hand: true` for a run the user asked for, which a flow that is off still takes.
  Answers the run it started, or the one its key already started.

  A GitHub trigger also carries the `arm` it was heard under (`armed/1`): one its node
  no longer holds (the node now watches another repository, has other settings, or
  was armed again), or heard before this Live armed the flow's latest turning on, is
  refused with `{:error, :rearmed}` unless its key already started a run.
  """
  def fire(flow_id, trigger), do: live_call(flow_id, {:fire, trigger, false}, 5_000)

  @doc "`fire/2`, answered once the run ends: `{:ok, run, tool_answer}`."
  def call(flow_id, trigger), do: live_call(flow_id, {:fire, trigger, true}, :infinity)

  @doc """
  Non-blocking `call/2` for callers waiting on `HalC2.Pump`: queues the run and
  immediately returns `{:waiting, live_pid}` (or `{:error, ...}`), sending
  `{:hal_c2_flow_call, ref, {:ok, run, tool_answer}}` to `pid` once the run ends.
  """
  def begin_call(flow_id, trigger, ref, pid \\ self()),
    do: live_call(flow_id, {:fire, trigger, {:notify, pid, ref}}, 5_000)

  @doc """
  `call/2` for a run that must not be lost: `{:error, :not_started}` when the flow's
  Live stopped before it took the run (`ensure/1` handed out a Live that was already
  gone or stopped with the call still unread), so the caller can fire it again. A
  Live that stops after taking it exits the caller as `call/2` does: the run may have
  begun, and firing it again could run it twice.

  The Live tells the caller `{:taken, ref}` as it queues the run, before the run
  starts; it reaches the caller before the Live's `:DOWN` does, so an exit without
  it means the run never began.
  """
  def take(flow_id, trigger, tries \\ 3) do
    ref = make_ref()
    pid = ensure(flow_id)
    # Tests stop the Live here, between handing it out and its taking the call.
    if hook = Application.get_env(:hal_c2, :flow_live_before_take), do: hook.(pid)

    try do
      answer = GenServer.call(pid, {:fire, Map.put(trigger, :taken, ref), true}, :infinity)
      taken(ref)
      answer
    catch
      :exit, {reason, {GenServer, :call, _}} ->
        cond do
          taken(ref) -> exit({reason, {GenServer, :call, [pid]}})
          # One stopping as it went idle, as in `live_call/4`: a new one takes it.
          reason in [:noproc, :normal] and tries > 1 -> take(flow_id, trigger, tries - 1)
          true -> {:error, :not_started}
        end
    end
  end

  defp taken(ref) do
    receive do
      {:taken, ^ref} -> true
    after
      0 -> false
    end
  end

  # A Live of a flow that is off stops once it is idle; one asked as it stopped is
  # started again.
  defp live_call(flow_id, message, timeout, tries \\ 3) do
    GenServer.call(ensure(flow_id), message, timeout)
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal] and tries > 1 ->
      live_call(flow_id, message, timeout, tries - 1)

    # The caller's crash log would show the message, which holds what the trigger passed on.
    :exit, {reason, {GenServer, :call, [live, ^message | _]}} ->
      exit({reason, {GenServer, :call, [live]}})
  end

  @doc """
  Tells the flow's Live that its run `run_id`, the caller, waits on a proposal: the
  run gives up its turn, and the flow's next run goes. Called from the run's task.
  """
  def waits(flow_id, run_id) do
    case whereis(flow_id) do
      nil -> :ok
      pid -> send(pid, {:waits, run_id, self()})
    end

    :ok
  end

  @doc """
  Cancels a run that is queued or going; one that ended stays as it ended. A flow
  with no Live has no run going, but may have one waiting on a proposal, which its
  next Live would take up again: that one ends here, so nothing does.
  """
  def cancel(flow_id, run_id) do
    case whereis(flow_id) do
      nil -> cancel_left(flow_id, run_id)
      pid -> GenServer.call(pid, {:cancel, run_id})
    end
  catch
    # A Live that stopped as it was asked runs nothing any more.
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal] ->
      cancel_left(flow_id, run_id)
  end

  defp cancel_left(flow_id, run_id) do
    case Streams.get(Flows.stream_id(flow_id), "flowRun", run_id) do
      %{"status" => status} when status not in @ended ->
        stop_turns(Run.cancel(flow_id, run_id))
        prune(flow_id)

      _ ->
        :ok
    end

    {:ok, %{}}
  end

  @doc """
  The triggers armed of `kind` (`:schedule`, `:slack`, `:mcp`, `:alert`, `:github`, `:turn`, `:page`): `{flowId, nodeId, config}`,
  and for `:github` `{flowId, nodeId, config, {repositoryKey, since, id}}`, the arm.
  None before flows start (`HalC2.Flows.Supervisor`), as MCP and Slack ask regardless.
  """
  def armed(kind) do
    if Process.whereis(HalC2.Flows.Triggers) do
      for {_pid, entry} <- Registry.lookup(HalC2.Flows.Triggers, kind), do: entry
    else
      []
    end
  rescue
    # The registry stopped after the check (the Flows tree restarting): nothing is armed.
    ArgumentError -> []
  end

  @doc """
  The `:turn` or `:page` triggers armed right now, each `{flowId, nodeId, config, id}`
  with the id of its activation: an arming of the node that a re-enable, a hold let go
  or new settings replace with a new id. Read just after an event commits, it is the
  set that event may start (`fire/2` with `:activation`). Kept under its own registry
  key, so `armed/1`'s entries stay the `{flowId, nodeId, config}` builds before matched.
  """
  def activations(kind) when kind in [:turn, :page], do: armed({:activation, kind})

  def receipt_prefix(flow_id), do: "flow-receipt:#{flow_id}:"

  @doc "The run the trigger key `key` started in the flow, or nil."
  def receipt(flow_id, key),
    do: receipt_run(Store.meta(Store.path(), receipt_prefix(flow_id) <> key))

  # A receipt is `{"run", "at"}`, the seconds it was written at; one written before
  # receipts had a time is its run's id alone.
  defp receipt_run(nil), do: nil

  defp receipt_run(text) do
    case JSON.decode(text) do
      {:ok, %{"run" => run}} -> run
      _ -> text
    end
  end

  defp put_receipt(meta, run_id),
    do:
      Store.put_meta(
        meta,
        JSON.encode!(%{"run" => run_id, "at" => GitHubEvents.unix(GitHubPoll.now())})
      )

  def arm_prefix(flow_id), do: "flow-github-arm:#{flow_id}:"

  @doc "The meta key of the `enabledId` a flow's Lives last armed under (`arm/1`)."
  def armed_key(flow_id), do: "flow-github-on:#{flow_id}"

  @doc """
  `{changes, reply}` with each GitHub node `changes` points at another repository,
  or at none, stamped `boundAt` now, in the commit that does it
  (`HalC2.Flows.transact/2`), so commits stamp in their order: arming it anew hears
  from no earlier, however late its Live gets to it. Any other change keeps the stamp.

  Each node `changes` adds, or gives another type, settings or visibility, gets a new
  `revision` too, which nothing else changes: a turn or page event read under an
  activation armed at another revision is refused at its append (`queue/3`), so one
  read before an edit and its undo is not taken as the node's again.
  """
  def bind(state, {changes, reply}) do
    at = GitHubPoll.now()
    nodes = StreamState.get(state, "flowNode")

    changes =
      for change <- changes do
        with {"flowNode", id, patch} when is_map(patch) <- change,
             was = nodes[id],
             next when next != nil <- Patch.apply(was, patch),
             stamped = stamp(was, next, at),
             false <- stamped == next do
          {"flowNode", id, Patch.diff(was, stamped)}
        else
          _ -> change
        end
      end

    {changes, reply}
  end

  defp stamp(was, next, at) do
    bound = if(watches(was) == watches(next), do: was["boundAt"], else: at)

    revision =
      if was != nil and
           Map.take(was, ~w(type config hidden)) == Map.take(next, ~w(type config hidden)),
         do: was["revision"],
         else: HalC2.Environment.uuid4()

    Enum.reduce([{"boundAt", bound}, {"revision", revision}], next, fn
      {key, nil}, node -> Map.delete(node, key)
      {key, value}, node -> Map.put(node, key, value)
    end)
  end

  # The repository a node is armed on, or nil (`arm/1`).
  defp watches(%{"type" => "trigger.github"} = node),
    do: if(node["hidden"] != true, do: Nodes.GitHub.repository(node["config"] || %{})["key"])

  defp watches(_node), do: nil

  def task_id(flow_id, node_id), do: "flow:#{flow_id}:#{node_id}"

  # --- server ------------------------------------------------------------------------

  @impl true
  def init(flow_id) do
    Process.flag(:trap_exit, true)
    waiting = take_over(flow_id)

    state = %{
      flow_id: flow_id,
      running: nil,
      # Runs waiting on a proposal, by id, which gave up their turn (`waits/2`).
      parked: %{},
      queue: Enum.map(waiting, &resumed/1),
      tasks: MapSet.new(),
      github: %{},
      registrations: MapSet.new(),
      armed: Store.meta(Store.path(), armed_key(flow_id))
    }

    {:ok, state |> arm() |> next()}
  end

  # A run that waits on a proposal, taken up again: it walks on from where it stood.
  defp resumed(run),
    do: %{
      run_id: run["id"],
      node_id: nil,
      payload: nil,
      coalesce: false,
      waiters: [],
      resume: true
    }

  # A Live that stopped without ending its runs (it crashed, or the processes around it
  # restarted) left them to this one: its task is stopped, and what it left going ends,
  # but for a run waiting on a proposal (`Run.proposal_waits?/1`), which this one takes
  # up again. Answers those runs, oldest first.
  defp take_over(flow_id) do
    # Each of its runs' tasks, the one going and those waiting beside it.
    runs = [{{{:run, flow_id, :_}, :"$1", :_}, [], [:"$1"]}]

    for pid <- Registry.select(HalC2.Flows.Registry, runs) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      # A killed process is gone at once; the bound only keeps a stuck VM from hanging here.
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 -> :ok
      end
    end

    {waiting, left} =
      Streams.transact(Flows.stream_id(flow_id), :flow, fn stream ->
        {waiting, left} =
          stream
          |> StreamState.list("flowRun")
          |> Enum.filter(&(&1["status"] not in @ended))
          |> Enum.split_with(&Run.proposal_waits?/1)

        changes =
          Enum.map(left, &{"flowRun", &1["id"], Patch.diff(&1, Run.cut_off(&1, @stopped))})

        {changes, {Enum.sort_by(waiting, &{&1["startedAt"], &1["id"]}), left}}
      end)

    Enum.each(left, &stop_turns/1)
    waiting
  end

  # A crash logs the state and the last message, and both hold what triggers passed on.
  @impl true
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &shown_state/1)
    |> Map.replace_lazy(:message, &shown_message/1)
  end

  defp shown_state(%{queue: queue} = state),
    do: %{state | queue: Enum.map(queue, &Map.delete(&1, :payload))}

  defp shown_state(state), do: state

  defp shown_message({:fire, trigger, wait?}),
    do: {:fire, Map.take(trigger, [:node_id, :key]), wait?}

  defp shown_message({ref, {_run, _answer}}) when is_reference(ref), do: {ref, :ran}

  defp shown_message({:DOWN, ref, :process, pid, {:shutdown, _}}),
    do: {:DOWN, ref, :process, pid, :shutdown}

  defp shown_message(message), do: message

  @impl true
  def handle_call(:rearm, _from, state), do: {:reply, :ok, arm(state)}

  def handle_call(:sync, from, state) do
    if enabled?(state.flow_id),
      do: {:reply, :ok, arm(state)},
      else: handle_call(:shutdown, from, state)
  end

  def handle_call(:shutdown, _from, state) do
    state = Enum.reduce(state.queue, state, &drop_queued(&2, &1))
    drop_arms(state)
    state = Enum.reduce(Map.values(state.parked), state, &cancel_parked(&2, &1))
    state = state |> cancel_running() |> disarm()
    {:stop, :normal, :ok, state}
  end

  def handle_call({:fire, trigger, wait?}, from, state) do
    receipt = receipt_prefix(state.flow_id) <> trigger.key
    flow = Flows.get(state.flow_id)
    armed = on?(trigger, flow)

    # A GitHub delivery read under an arm its node no longer holds, or before this
    # Live armed the flow's latest turning on, waits for the poller to read it anew;
    # so does one whose node has settings this Live has not armed again for yet
    # (`queue/3`).
    #
    # A turn or page event starts only the activation it was read under
    # (`activations/1`): one this Live has since dropped, re-armed or not yet armed
    # for the flow's latest turning on has no such registration. Neither does an MCP
    # tool call matched to a registration this Live has since armed again without.
    stale? =
      (activated?(trigger) and state.armed != (flow || %{})["enabledId"]) or
        (Map.has_key?(trigger, :arm) and state.github[trigger.node_id] != trigger.arm) or
        (Map.has_key?(trigger, :activation) and
           not MapSet.member?(state.registrations, trigger.activation)) or
        (Map.has_key?(trigger, :mcp) and
           not MapSet.member?(state.registrations, {:mcp, trigger.mcp}))

    case receipt_run(Store.meta(Store.path(), receipt)) do
      run_id when is_binary(run_id) ->
        {:reply, {:ok, run_id}, state} |> idle()

      nil when stale? ->
        {:reply, {:error, :rearmed}, state} |> idle()

      nil when not armed ->
        {:reply, {:error, %{"message" => "The flow is turned off."}}, state} |> idle()

      nil ->
        waiters =
          case wait? do
            true -> [from]
            {:notify, _pid, _ref} = notify -> [notify]
            false -> []
          end

        queued =
          case trigger.coalesce &&
                 Enum.find(state.queue, &(&1.coalesce and &1.node_id == trigger.node_id)) do
            %{run_id: run_id} ->
              {run_id, update_queued(state, run_id, &%{&1 | waiters: &1.waiters ++ waiters})}

            _ ->
              queue(state, trigger, waiters)
          end

        case queued do
          :edited ->
            {:reply, {:error, :rearmed}, state} |> idle()

          :off ->
            {:reply, {:error, %{"message" => "The flow is turned off."}}, state} |> idle()

          {run_id, queued} ->
            admit(state, queued, trigger, run_id, receipt, from, wait?)
        end
    end
  end

  def handle_call({:cancel, run_id}, _from, state) do
    state =
      cond do
        match?(%{run_id: ^run_id}, state.running) -> state |> cancel_running() |> next()
        parked = state.parked[run_id] -> cancel_parked(state, parked)
        queued = Enum.find(state.queue, &(&1.run_id == run_id)) -> drop_queued(state, queued)
        true -> state
      end

    prune(state.flow_id)

    {:reply, {:ok, %{}}, state} |> idle()
  end

  @impl true
  def handle_info({ref, {run, answer}}, %{running: %{ref: ref} = running} = state) do
    Process.demonitor(ref, [:flush])
    answer_waiters(running.waiters, {:ok, run, answer})
    prune(state.flow_id)
    {:noreply, next(%{state | running: nil})} |> idle()
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{running: %{ref: ref} = running} = state) do
    {run, answer} = ended(state.flow_id, running.run_id, reason)
    answer_waiters(running.waiters, {:ok, run, answer})
    prune(state.flow_id)
    {:noreply, next(%{state | running: nil})} |> idle()
  end

  # The run going waits on a proposal: it gives up its turn. Only its own task says so,
  # so a message from one that ended since, or was cancelled, changes nothing.
  def handle_info(
        {:waits, run_id, pid},
        %{running: %{run_id: run_id, pid: pid} = running} = state
      ),
      do:
        {:noreply, next(%{state | running: nil, parked: Map.put(state.parked, run_id, running)})}

  def handle_info({ref, {run, answer}}, state) when is_reference(ref) do
    case parked(state, ref) do
      nil ->
        {:noreply, state}

      parked ->
        Process.demonitor(ref, [:flush])
        answer_waiters(parked.waiters, {:ok, run, answer})
        prune(state.flow_id)
        {:noreply, %{state | parked: Map.delete(state.parked, parked.run_id)}} |> idle()
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, state) do
    case parked(state, ref) do
      nil ->
        {:noreply, state}

      parked ->
        {run, answer} = ended(state.flow_id, parked.run_id, reason)
        answer_waiters(parked.waiters, {:ok, run, answer})
        prune(state.flow_id)
        {:noreply, %{state | parked: Map.delete(state.parked, parked.run_id)}} |> idle()
    end
  end

  def handle_info(:rearm, state) do
    flow = Flows.get(state.flow_id)

    state =
      if match?(%{"enabled" => true}, flow), do: arm(state), else: state

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A run that parked (`Run.parked/3`) walks on with no task frames left to answer, and
  # ends its process with what it came to; any other end is a crash.
  defp ended(_flow_id, _run_id, {:shutdown, {:ran, {run, answer}}}), do: {run, answer}
  defp ended(flow_id, run_id, reason), do: {Run.crashed(flow_id, run_id, reason), nil}

  # A Live from before runs waiting on a proposal gave up their turn has none parked,
  # and one from before diffed trigger registrations reads its live ones from the registry.
  # It arms again once upgraded, so its turn and page triggers gain their activations.
  @impl true
  def code_change(_old, state, _extra) do
    send(self(), :rearm)

    {:ok,
     state
     |> Map.put_new(:parked, %{})
     |> Map.put_new_lazy(:registrations, &current_registrations/0)}
  end

  defp current_registrations do
    if Process.whereis(HalC2.Flows.Triggers) do
      for kind <- Registry.keys(HalC2.Flows.Triggers, self()) |> Enum.uniq(),
          entry <- Registry.values(HalC2.Flows.Triggers, kind, self()),
          into: MapSet.new(),
          do: {kind, entry}
    else
      MapSet.new()
    end
  end

  # A Live that crashes stops its run's task and ends its runs, rather than leave them to
  # look as if they were going, but for a run waiting on a proposal, which the flow's
  # next Live takes up again (`Flows.decide_run/1` starts one). A stop it chose ended them already, and the runs of one
  # its supervisor stops end as flows start again (`HalC2.Flows.Boot`).
  @impl true
  def terminate(reason, _state) when reason in [:normal, :shutdown], do: :ok
  def terminate({:shutdown, _}, _state), do: :ok

  def terminate(_reason, state) do
    # The task supervisor is gone when the flows' processes restart around this crash;
    # the link stops the task then, and the runs must still end.
    going = if(state.running, do: [state.running], else: []) ++ Map.values(state.parked)

    for %{pid: pid} <- going do
      try do
        Task.Supervisor.terminate_child(HalC2.Flows.Tasks, pid)
      catch
        :exit, _ -> :ok
      end
    end

    ids = MapSet.new(Enum.map(going ++ state.queue, & &1.run_id))

    left =
      Streams.transact(Flows.stream_id(state.flow_id), :flow, fn stream ->
        # A run whose receipt ended already (its task crashed, or the flows restarted
        # around it) has nothing to change: a patch of no change would stop the stream.
        # A run waiting on a proposal waits on: the flow's next Live takes it up again.
        left =
          for run <- StreamState.list(stream, "flowRun"),
              run["id"] in ids,
              run["status"] not in @ended,
              not Run.proposal_waits?(run),
              do: run

        {Enum.map(left, &{"flowRun", &1["id"], Patch.diff(&1, Run.cut_off(&1, @stopped))}), left}
      end)

    Enum.each(left, &stop_turns/1)
  end

  # A Live of a flow that is off, started to run it by hand, stops once it has nothing
  # left to run.
  defp idle({:noreply, state} = reply) do
    if idle?(state),
      do: {:stop, :normal, state},
      else: reply
  end

  defp idle({:reply, answer, state} = reply) do
    if idle?(state),
      do: {:stop, :normal, answer, state},
      else: reply
  end

  defp idle?(state),
    do:
      state.running == nil and state.queue == [] and state.parked == %{} and
        not enabled?(state.flow_id)

  defp enabled?(flow_id), do: match?(%{"enabled" => true}, Flows.get(flow_id))

  # --- runs --------------------------------------------------------------------------

  # A run not by hand is admitted only by a read after its append (`queue/3`): a
  # turning off that committed before it refuses the run it raced, leaving a
  # cancelled record of it and no receipt; one after it shuts the accepted run down
  # (`sync/1`). Either way no run starts for a flow already off. A GitHub, turn or
  # page delivery read under this Live's turning on (`state.armed`) is refused as
  # `:rearmed` once a later one committed: turned off and on again before that read,
  # the flow is on, but not as the delivery was read under.
  defp admit(state, queued, trigger, run_id, receipt, from, wait?) do
    flow = Flows.get(state.flow_id)

    refused =
      cond do
        Map.get(trigger, :by_hand, false) -> nil
        not on?(trigger, flow) -> %{"message" => "The flow is turned off."}
        activated?(trigger) and flow["enabledId"] != state.armed -> :rearmed
        true -> nil
      end

    cond do
      refused == nil ->
        started(queued, trigger, run_id, receipt, from, wait?)

      # A run this fire joined (`coalesce`), which the shutdown the turning off sends
      # this Live drops with the rest.
      Enum.any?(state.queue, &(&1.run_id == run_id)) ->
        {:reply, {:error, refused}, state} |> idle()

      true ->
        refuse(state, queued, run_id, refused)
    end
  end

  # Cancels the run a refused fire appended. One the store would not cancel stays
  # tracked, never runnable: this Live stops with it, and its crash clean-up
  # (`terminate/2`) ends it, or the flow's next Live takes it over (`take_over/1`).
  defp refuse(state, queued, run_id, refused) do
    Run.cancel(state.flow_id, run_id)
    {:reply, {:error, refused}, state} |> idle()
  catch
    kind, reason ->
      entry = Enum.find(queued.queue, &(&1.run_id == run_id))

      {:stop, {:not_cancelled, kind, reason}, {:error, refused},
       %{state | queue: [entry | state.queue]}}
  end

  # A delivery read under one turning on of its flow: a GitHub one, or a turn or page
  # one.
  defp activated?(trigger), do: Map.has_key?(trigger, :arm) or Map.has_key?(trigger, :activation)

  defp started(state, trigger, run_id, receipt, from, wait?) do
    put_receipt(receipt, run_id)
    # `take/2`'s caller learns the run is taken before it can start.
    if ref = trigger[:taken], do: send(elem(from, 0), {:taken, ref})
    with {pid, message} <- trigger[:tell], do: send(pid, message)
    state = next(state)

    case wait? do
      true -> {:noreply, state}
      {:notify, _pid, _ref} -> {:reply, {:waiting, self()}, state}
      false -> {:reply, {:ok, run_id}, state}
    end
  end

  # A run of `trigger` may start: by hand, or its flow on and not held.
  defp on?(trigger, flow),
    do: Map.get(trigger, :by_hand, false) or match?(%{"enabled" => true, "held" => nil}, flow)

  defp as_armed(node, [{_, _, _}]), do: {node["type"], node["config"] || %{}, node["revision"]}
  defp as_armed(node, _armed), do: {node["type"], node["config"] || %{}}

  # A new run for `trigger`, or `:edited` for a GitHub, turn, page or MCP delivery whose
  # node is gone or now has another type or settings than this Live armed it with:
  # an edit commits before its flow's Live arms again (`Flows.transact/2`), so that is
  # decided in the flow's stream with the run's append, which no edit comes between.
  # So is `:off`, for a run not by hand of a flow off or held as the append is decided,
  # which leaves no record of a run for a turning off that committed before it. It is
  # not what admits the run: the index commits apart from this stream, so a turning off
  # can still land between that read and the append (`admit/7` reads after it).
  defp queue(state, trigger, waiters) do
    run_id = HalC2.Environment.uuid4()

    # What the node was armed as, with its `revision` (`bind/2`) for a turn or page
    # activation: one edited and edited back since is not the node it was read under.
    armed =
      case trigger do
        %{arm: _} ->
          for {_, node_id, config, _} <- Registry.values(HalC2.Flows.Triggers, :github, self()),
              node_id == trigger.node_id,
              do: {"trigger.github", config}

        %{activation: {{:activation, kind}, {_, _, config, {revision, _}}}} ->
          [{"trigger.#{kind}", config, revision}]

        # One armed before activation ids carried the revision (`code_change/3`).
        %{activation: {{:activation, kind}, {_, _, config, _}}} ->
          [{"trigger.#{kind}", config}]

        # The tool registration an agent's call matched (`HalC2.Flows.call_tool/2`).
        %{mcp: {_, _, config}} ->
          [{"trigger.mcpTool", config}]

        _ ->
          nil
      end

    reply =
      Streams.transact(Flows.stream_id(state.flow_id), :flow, fn stream ->
        node = Flows.graph(stream).nodes[trigger.node_id]
        # Read once: a turning off that commits after it is `admit/7`'s to see.
        flow = Flows.get(state.flow_id)

        cond do
          not on?(trigger, flow) ->
            {[], :off}

          armed != nil and armed != [node && as_armed(node, armed)] ->
            {[], :edited}

          true ->
            gone = pruned(stream, @runs_kept - 1)

            run =
              Run.queued(
                state.flow_id,
                run_id,
                trigger.node_id,
                trigger.key,
                Flows.shown_summary(flow, node, trigger),
                Map.get(trigger, :by_hand, false)
              )

            {[
               {"flowRun", run_id, Patch.diff(nil, run)}
               | Enum.map(gone, &{"flowRun", &1, Patch.delete()})
             ], {:ok, gone}}
        end
      end)

    with {:ok, gone} <- reply do
      forget(state.flow_id, gone)

      entry = %{
        run_id: run_id,
        node_id: trigger.node_id,
        payload: trigger.payload,
        coalesce: trigger.coalesce,
        waiters: waiters
      }

      # An agent's tool call runs its source only as the call matched it: renamed or
      # edited while the call waits behind another run, it fails instead
      # (`Run.execute/5`).
      entry =
        case armed do
          [{"trigger.mcpTool", config}] -> Map.put(entry, :expect, {"trigger.mcpTool", config})
          _ -> entry
        end

      {run_id, %{state | queue: state.queue ++ [entry]}}
    end
  end

  # Drops the oldest runs that ended past the newest `@runs_kept`, once a run ended: runs
  # queued behind a long one may have kept more than that.
  defp prune(flow_id) do
    gone =
      Streams.transact(Flows.stream_id(flow_id), :flow, fn stream ->
        gone = pruned(stream, @runs_kept)
        {Enum.map(gone, &{"flowRun", &1, Patch.delete()}), gone}
      end)

    forget(flow_id, gone)
  end

  # The oldest runs that ended, past the newest `keep`.
  defp pruned(stream, keep) do
    stream
    |> StreamState.list("flowRun")
    |> Enum.sort_by(&StreamState.created(stream, "flowRun", &1["id"]), :desc)
    |> Enum.drop(keep)
    |> Enum.filter(&(&1["status"] in @ended))
    |> Enum.map(& &1["id"])
  end

  # A pruned run's file goes with it, and receipts on their own clock: each once it is
  # `@receipts_s` old, but for GitHub's, which go once they are `@github_receipts_s` old
  # and no look of their repository can deliver them again (`GitHubPoll.checked/0`): a
  # look failing on the same events for longer, or not yet reaching them, still does.
  # A receipt from before receipts had a time goes with its run. The watches are read
  # only for a flow that has GitHub receipts.
  defp forget(_flow_id, []), do: :ok

  defp forget(flow_id, gone) do
    ids = MapSet.new(gone)
    Enum.each(gone, &Flows.State.drop_run(flow_id, &1))
    prefix = receipt_prefix(flow_id)
    now = GitHubEvents.unix(GitHubPoll.now())

    {github, other} =
      Store.metas(Store.path(), prefix)
      |> Enum.split_with(fn {meta, _} -> String.starts_with?(meta, prefix <> "github:") end)

    for {meta, text} <- other,
        outlived?(text, ids, now - @receipts_s),
        do: Store.delete_meta(meta)

    if github != [] do
      window = {now - @github_receipts_s, GitHubPoll.checked()}

      for {meta, text} <- github,
          expired?(String.replace_prefix(meta, prefix <> "github:", ""), text, window),
          do: Store.delete_meta(meta)
    end

    :ok
  end

  defp outlived?(text, ids, oldest) do
    case JSON.decode(text) do
      {:ok, %{"at" => at}} when is_integer(at) -> at < oldest
      _ -> MapSet.member?(ids, receipt_run(text))
    end
  end

  # A GitHub key is `github:<node>:<repository key>:<number>:<kind>...`. A repository no
  # longer watched delivers nothing again; one armed whose feeds have no cursor yet (its
  # first looks failing) may deliver all it heard again, so its receipts stay. A comment
  # is the comments feed's, and the rest the issues feed's.
  defp expired?(key, text, {oldest, checked}) do
    rest = key |> String.split(":", parts: 2) |> List.last()

    case JSON.decode(text) do
      {:ok, %{"at" => at}} when is_integer(at) ->
        at < oldest and
          case Enum.find(checked, fn {repo, _} -> String.starts_with?(rest, repo <> ":") end) do
            nil -> true
            {_repo, nil} -> false
            {repo, feeds} -> at < (feeds[feed(rest, repo)] || at)
          end

      _ ->
        true
    end
  end

  defp feed(rest, repo) do
    case rest |> String.replace_prefix(repo <> ":", "") |> String.split(":") do
      [_number, "commented" | _] -> "comments"
      _ -> "issues"
    end
  end

  defp update_queued(state, run_id, fun),
    do: %{state | queue: Enum.map(state.queue, &if(&1.run_id == run_id, do: fun.(&1), else: &1))}

  defp next(%{running: nil, queue: [entry | rest]} = state) do
    # Linked: the run goes if its Live does. A node that fails ends only its node (the
    # run catches it), and a task that crashes is a `:DOWN` here, as the Live traps exits.
    task =
      if entry[:resume],
        do: Task.Supervisor.async(HalC2.Flows.Tasks, Run, :resume, [state.flow_id, entry.run_id]),
        else:
          Task.Supervisor.async(HalC2.Flows.Tasks, Run, :execute, [
            state.flow_id,
            entry.run_id,
            entry.node_id,
            entry.payload,
            entry[:expect]
          ])

    running = %{run_id: entry.run_id, ref: task.ref, pid: task.pid, waiters: entry.waiters}
    %{state | running: running, queue: rest}
  end

  defp next(state), do: state

  defp cancel_running(%{running: nil} = state), do: state

  defp cancel_running(%{running: running} = state) do
    cancel_task(state, running)
    %{state | running: nil}
  end

  defp cancel_parked(state, parked) do
    cancel_task(state, parked)
    %{state | parked: Map.delete(state.parked, parked.run_id)}
  end

  defp cancel_task(state, %{ref: ref, pid: pid, run_id: run_id, waiters: waiters}) do
    Process.demonitor(ref, [:flush])
    Task.Supervisor.terminate_child(HalC2.Flows.Tasks, pid)
    run = Run.cancel(state.flow_id, run_id)
    stop_turns(run)
    answer_waiters(waiters, {:ok, run, nil})
  end

  defp parked(state, ref), do: Enum.find_value(state.parked, fn {_, p} -> p.ref == ref && p end)

  # An agent node a cancel or a stop cut off leaves a turn going on its thread; stop
  # only the turns this run started — and every item's turn a for each started
  # (`itemThreads`) — so turns anyone else started in those threads go on. `run` is the
  # receipt as it was before it ended, or as it ended.
  defp stop_turns(%{"id" => run_id} = run) do
    for {node_id, %{"status" => status} = entry} <- run["nodes"] || %{},
        status in ~w(running waiting cancelled),
        {target_node_id, thread} <- node_threads(node_id, entry),
        do:
          Task.start(fn ->
            HalC2.Flows.Nodes.AgentRun.stop_turn(thread, {run_id, target_node_id})
          end)
  end

  defp stop_turns(_run), do: :ok

  defp node_threads(node_id, entry) do
    own = if is_binary(entry["threadId"]), do: [{node_id, entry["threadId"]}], else: []

    items =
      for {item, thread} <- entry["itemThreads"] || %{},
          is_binary(thread),
          do: {"#{node_id}:#{item}", thread}

    own ++ items
  end

  defp drop_queued(state, entry) do
    run = Run.cancel(state.flow_id, entry.run_id)
    answer_waiters(entry.waiters, {:ok, run, nil})
    %{state | queue: Enum.reject(state.queue, &(&1.run_id == entry.run_id))}
  end

  defp answer_waiters(waiters, answer) do
    Enum.each(waiters, fn
      {:notify, pid, ref} -> send(pid, {:hal_c2_flow_call, ref, answer})
      from -> GenServer.reply(from, answer)
    end)
  end

  # --- triggers ----------------------------------------------------------------------

  # Registers the triggers of a flow that is on and not held, and saves its schedules;
  # drops what is no longer armed.
  defp arm(state) do
    flow = Flows.get(state.flow_id)

    nodes =
      if match?(%{"enabled" => true, "held" => nil}, flow),
        do: Map.values(Flows.graph(Streams.state(Flows.stream_id(state.flow_id))).nodes),
        else: []

    {tasks, desired} =
      for node <- Enum.sort_by(nodes, & &1["id"]), reduce: {MapSet.new(), MapSet.new()} do
        {tasks, regs} -> arm_node(state.flow_id, flow, node, tasks, regs)
      end

    for id <- MapSet.difference(state.tasks, tasks), do: ScheduledTasks.delete(%{"id" => id})

    # The poller looks at a repository once for every flow on it; a node naming
    # none it could ask about arms nothing until its settings name one.
    #
    # The first arming under a turning on hears from when the flow was turned on,
    # however long its Live took to get there; a later one (a node added, pointed
    # elsewhere, or a hold let go), by this Live or one before it, hears from now.
    now = GitHubPoll.now()
    floor = if(state.armed != flow["enabledId"], do: flow["enabledAt"] || now, else: now)

    {github, desired} =
      for %{"type" => "trigger.github"} = node <- nodes,
          config <- [node["config"] || %{}],
          repo <- [Nodes.GitHub.repository(config)],
          repo != nil,
          reduce: {%{}, desired} do
        {github, regs} ->
          arm = arm_of(state.flow_id, node, {repo["key"], flow["enabledId"]}, config, floor)
          reg = {:github, {state.flow_id, node["id"], config, arm}}
          {Map.put(github, node["id"], arm), MapSet.put(regs, reg)}
      end

    # Register new/changed triggers before removing stale ones, leaving unchanged
    # registrations untouched so synchronous setup above never opens a zero-trigger gap.
    current = Map.get_lazy(state, :registrations, &current_registrations/0)
    revisions = Map.new(nodes, &{&1["id"], &1["revision"]})
    desired = with_activations(desired, current, revisions, state.armed == flow["enabledId"])

    for {kind, entry} <- MapSet.difference(desired, current),
        do: Registry.register(HalC2.Flows.Triggers, kind, entry)

    # Match by exact equality (`=:=` with `{:const, entry}`): an ETS map pattern
    # matches any superset map, so passing `entry` directly would also remove a
    # newly-registered entry whose config gained keys.
    for {kind, entry} <- MapSet.difference(current, desired),
        do:
          Registry.unregister_match(HalC2.Flows.Triggers, kind, :"$1", [
            {:"=:=", :"$1", {:const, entry}}
          ])

    # A node that watches nothing now, or is gone, keeps no arm.
    prefix = arm_prefix(state.flow_id)

    for {meta, _} <- Store.metas(Store.path(), prefix),
        not Map.has_key?(github, String.replace_prefix(meta, prefix, "")),
        do: Store.delete_meta(meta)

    # Kept for the next Live, so one started after a crash knows its turning on armed.
    on = flow["enabledId"]
    if on != nil and on != state.armed, do: Store.put_meta(armed_key(state.flow_id), on)

    Map.merge(state, %{tasks: tasks, github: github, registrations: desired, armed: on})
  end

  # A GitHub node's arm, `{repositoryKey, since, id}`: its record's when the node still
  # watches the same repository with the same settings under the same turning on
  # (`enabledId`: the Live started again, or another node was edited). Otherwise a
  # new record with a new id, which every delivery read under the old one fails
  # (`fire/2`), so a node armed again within the second it was last armed, when its
  # `since` is the same, still tells the two apart. New settings on the same repository
  # keep `since`; a new repository, the flow turned on again, or the node pointed
  # away and back since (`boundAt` past `since`), starts from `floor`, even when this
  # Live never saw it go off.
  defp arm_of(flow_id, node, {key, enabled}, config, floor) do
    meta = arm_prefix(flow_id) <> node["id"]
    settings = :erlang.phash2(config)
    bound = node["boundAt"]

    found =
      with text when is_binary(text) <- Store.meta(Store.path(), meta),
           {:ok, %{"key" => ^key, "since" => since} = record} when is_binary(since) <-
             JSON.decode(text),
           true <- record["enabledId"] == enabled and since >= (bound || since),
           do: record,
           else: (_ -> nil)

    case found do
      %{"since" => since, "id" => id, "settings" => ^settings} when is_binary(id) ->
        {key, since, id}

      _ ->
        since = (found && found["since"]) || max(floor, bound)
        id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

        record = %{
          "key" => key,
          "since" => since,
          "id" => id,
          "settings" => settings,
          "enabledId" => enabled
        }

        Store.put_meta(meta, JSON.encode!(record))
        {key, since, id}
    end
  end

  defp arm_node(flow_id, flow, %{"type" => "trigger.schedule"} = node, tasks, regs) do
    id = task_id(flow_id, node["id"])
    config = node["config"] || %{}

    ScheduledTasks.put_flow_task(%{
      "id" => id,
      "title" => flow["name"],
      "flow" => %{"flowId" => flow_id, "nodeId" => node["id"]},
      "schedule" => Nodes.Schedule.schedule(config)
    })

    {MapSet.put(tasks, id), MapSet.put(regs, {:schedule, {flow_id, node["id"], config}})}
  end

  defp arm_node(flow_id, _flow, %{"type" => "trigger.slack"} = node, tasks, regs) do
    {tasks, MapSet.put(regs, {:slack, {flow_id, node["id"], node["config"] || %{}}})}
  end

  defp arm_node(flow_id, _flow, %{"type" => "trigger.alert"} = node, tasks, regs) do
    {tasks, MapSet.put(regs, {:alert, {flow_id, node["id"], node["config"] || %{}}})}
  end

  defp arm_node(flow_id, _flow, %{"type" => "trigger.turn"} = node, tasks, regs) do
    {tasks, MapSet.put(regs, {:turn, {flow_id, node["id"], node["config"] || %{}}})}
  end

  defp arm_node(flow_id, _flow, %{"type" => "trigger.page"} = node, tasks, regs) do
    {tasks, MapSet.put(regs, {:page, {flow_id, node["id"], node["config"] || %{}}})}
  end

  defp arm_node(flow_id, _flow, %{"type" => "trigger.mcpTool"} = node, tasks, regs) do
    config = node["config"] || %{}

    regs =
      if Nodes.McpTool.name(config),
        do: MapSet.put(regs, {:mcp, {flow_id, node["id"], config}}),
        else: regs

    {tasks, regs}
  end

  defp arm_node(_flow_id, _flow, _node, tasks, regs), do: {tasks, regs}

  # Each `:turn` and `:page` registration with its activation (`activations/1`): the
  # one it had while its `{kind, flow, node, config}` and the node's `revision`
  # (`bind/2`) are unchanged under the same turning on, a new id otherwise. The id is
  # `{revision, n}`, so its append can tell the node was edited since (`queue/3`).
  defp with_activations(desired, current, revisions, same_turning_on?) do
    held =
      for {{:activation, kind}, {flow_id, node_id, config, id}} <- current,
          same_turning_on?,
          into: %{},
          do: {{kind, flow_id, node_id, config}, id}

    for {kind, {flow_id, node_id, config}} <- desired,
        kind in [:turn, :page],
        into: desired do
      revision = revisions[node_id]

      id =
        case held[{kind, flow_id, node_id, config}] do
          {^revision, _} = id -> id
          _ -> {revision, System.unique_integer([:positive, :monotonic])}
        end

      {{:activation, kind}, {flow_id, node_id, config, id}}
    end
  end

  # This Live's arm records, each only while it still names this Live's arm.
  defp drop_arms(state) do
    for {node_id, {_key, _since, id}} <- state.github,
        meta <- [arm_prefix(state.flow_id) <> node_id],
        text when is_binary(text) <- [Store.meta(Store.path(), meta)],
        match?({:ok, %{"id" => ^id}}, JSON.decode(text)),
        do: Store.delete_meta(meta)
  end

  defp disarm(state) do
    for kind <- @trigger_kinds ++ [{:activation, :turn}, {:activation, :page}],
        do: Registry.unregister(HalC2.Flows.Triggers, kind)

    disable_timers(state.flow_id)
    Map.merge(state, %{tasks: MapSet.new(), github: %{}, registrations: MapSet.new()})
  end

  # Every timer record of the flow goes off with it, one a Live before this one
  # armed included.
  defp disable_timers(flow_id) do
    if Process.whereis(ScheduledTasks) do
      for %{"flow" => %{"flowId" => ^flow_id}, "enabled" => true} = task <-
            ScheduledTasks.flow_tasks(),
          do: ScheduledTasks.set_enabled(%{"id" => task["id"], "enabled" => false})
    end

    :ok
  end
end
