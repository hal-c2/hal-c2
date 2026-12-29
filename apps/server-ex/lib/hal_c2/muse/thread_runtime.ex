defmodule HalC2.Muse.ThreadRuntime do
  @moduledoc """
  Runs one thread's turns on a Muse Code host (`muse serve`, `HalC2.Muse`) and
  writes them into the thread's log.

  One host serves the thread while its instance, access mode, checkout and the
  project's workspace trust stay the same (the sandbox and Muse's workspace trust
  are fixed when the host starts). The thread's native
  conversation is a Muse session, whose id HAL-C2 mints: a new host resumes it
  (`session/resume`), and a session Muse no longer has is started again. A
  message is a `turn/start` (`/compact` is `session/compact`), whose id is the
  command id HAL-C2 sent; Muse's items stream into turn items by revision, and
  `turn/completed` ends the turn. Approvals and questions arrive as
  notifications and are answered with `approval/decide` and `userInput/answer`.
  Steering is `turn/steer`, interrupt `turn/interrupt`. Muse cannot rewind a
  session, so rollback is refused.

  Muse also starts turns by itself, as when a workflow or a background command it
  left running ends. A running run shows such a turn as its own (`joined`). With no run
  it is a *wake* (`wakes`): what Muse says in it is held until the run
  `HalC2.Orchestration.Wake` asks for comes, which replays it and follows the turn to
  its end. A message of the user's that gets there first takes the turn over instead,
  as its run would have joined it, and the wake's run then shows nothing. A wake with
  no run to come is stopped: Muse is never at work where nobody sees it.

  The subagents and workflows it runs (`HalC2.Muse.Children`) are the thread's
  provider-native subagents, and go on after the turn that started them.
  """

  use GenServer, restart: :temporary

  require Logger

  import HalC2.Orchestration.TurnWriter

  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderEnding
  alias HalC2.Subprocess.Durable
  alias HalC2.Muse
  alias HalC2.Muse.Children
  alias HalC2.Orchestration
  alias HalC2.Orchestration.{AppliedModel, Entities, FileDiff, NativeSubagent, UnreadSteers}

  @state_version 8
  @registry HalC2.Muse.Registry
  # Muse's "overloaded" and "backpressured": the command may be sent again.
  @retryable [-32001, -32031]
  # Tools whose work shows elsewhere (the todo list, the question), unless they fail.
  @hidden_tools ~w(write_todos request_user_input workflow)
  # Muse's own bookkeeping, not part of the conversation shown.
  @skipped_items ~w(userMessage reminderChild)
  @child_kinds Children.kinds()
  # Why a session/resume came without the session's history: Muse can stream none of it.
  @no_view "projectionUnavailable"
  # Approvals already answered, kept to know a repeat of one by.
  @answered_kept 128
  # Muse caps a question's free-text answer.
  @max_free_text 500

  @spec start_turn(String.t(), map) :: :ok
  def start_turn(thread_id, turn),
    do: thread_id |> ensure() |> GenServer.call({:start_turn, turn}, 120_000)

  @spec interrupt(String.t(), String.t() | nil) :: :ok | :held | {:error, String.t()}
  def interrupt(thread_id, run_id) do
    case lookup(thread_id) do
      nil -> {:error, "no active Muse turn in this thread"}
      pid -> HalC2.RuntimeStop.call(pid, {:interrupt, run_id}, 35_000)
    end
  end

  @doc """
  The thread's access changed. A running turn takes Muse's approval mode for it at once,
  and on full access the prompts it has open are accepted. The sandbox is the host's,
  so it follows with the next turn's host. Sent without waiting: the thread record
  already holds the change, and a busy Muse must not hold up the user's switch.
  """
  @spec set_runtime_mode(String.t(), String.t()) :: :ok
  def set_runtime_mode(thread_id, mode) do
    case lookup(thread_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:runtime_mode, mode})
    end
  end

  @doc """
  A `turn/steer` into the running turn, built from `%{text, attachments}` like a turn's.
  `:held` when the runtime did not answer in time and may still take it. Non-timeout
  exits propagate and must be treated as a refusal; see `HalC2.RuntimeSteer`.
  """
  @spec steer(String.t(), String.t(), map) :: :ok | :held | {:error, String.t()}
  def steer(thread_id, run_id, message) do
    case lookup(thread_id) do
      nil -> {:error, "no active Muse turn in this thread"}
      pid -> steer_call(pid, run_id, message)
    end
  end

  # `HalC2.RuntimeSteer` owns which timeout means held; the budget stays the
  # public calls' 35s, so a command never outlives its caller. One divergence
  # from `RuntimeSteer`'s model: the handler's `command/5` catches a nested
  # `Connection.call` timeout itself, closes the connection and answers a
  # refusal (`{:error, "Muse Code did not answer turn/steer"}`) instead of
  # propagating the exit, so a steer that may still land is taken back out of
  # the turn while its session drops — the host is out of step either way.
  defp steer_call(pid, run_id, message) do
    timeout = Application.get_env(:hal_c2, :muse_steer_timeout_ms, 35_000)
    HalC2.RuntimeSteer.call(pid, run_id, message, timeout)
  end

  @spec respond(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def respond(thread_id, request_id, response) do
    case lookup(thread_id) do
      nil -> {:error, "no pending request"}
      pid -> HalC2.RuntimeRespond.call(pid, request_id, response, 35_000)
    end
  end

  @spec rollback(String.t(), map) :: {:error, String.t()}
  def rollback(_thread_id, _plan), do: {:error, "Muse Code cannot rewind its conversation."}

  @doc """
  The queued run waiting for a turn Muse started by itself was cancelled: the turn has
  no run to come, and is stopped if Muse is still at it.
  """
  @spec queued_run_cancelled(String.t(), String.t()) :: :ok
  def queued_run_cancelled(thread_id, message_id) do
    if pid = lookup(thread_id), do: send(pid, {:wake_refused, message_id})
    :ok
  end

  # A deleted thread gets no runtime, not even one asked for just before the delete
  # (#612): whatever asked for it gets `:noproc` (`ensure/1`).
  def start_link(thread_id) do
    if Orchestration.thread_deleted?(thread_id), do: :ignore, else: start_runtime(thread_id)
  end

  defp start_runtime(thread_id),
    do:
      GenServer.start_link(__MODULE__, thread_id, name: {:via, Registry, {@registry, thread_id}})

  defp lookup(thread_id) do
    with registry when registry != nil <- Process.whereis(@registry),
         [{pid, _}] <- Registry.lookup(@registry, thread_id) do
      pid
    else
      _ -> nil
    end
  end

  defp ensure(thread_id) do
    case DynamicSupervisor.start_child(HalC2.Plugins.sessions("muse"), {__MODULE__, thread_id}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
      :ignore -> exit({:noproc, {__MODULE__, :start_link, [thread_id]}})
    end
  end

  # --- server ------------------------------------------------------------------

  @doc "Goes on with the program an earlier MC left running (`HalC2.Subprocess.Durable`)."
  def adopt(thread_id, survivor),
    do: GenServer.call(ensure(thread_id), {:adopt, survivor}, 30_000)

  @impl true
  def init(thread_id) do
    # Its exit, however it ends, is the storage sweep's cue (`HalC2.StorageCleanup`).
    HalC2.StorageCleanup.watch_session(thread_id)
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       v: @state_version,
       thread_id: thread_id,
       conn: nil,
       # What the host was started for: a change is a new host.
       host: nil,
       # Whether the host granted session MCP (HAL-C2's tools).
       mcp?: false,
       # Muse's session id, the thread's native conversation.
       session: nil,
       model: nil,
       turn: nil,
       # The Muse turn this run drives (its command id), and turns Muse started on its
       # own that this run shows too.
       native: nil,
       joined: MapSet.new(),
       # Turns Muse started on its own with no run to show them, oldest first, each
       # until its run comes: `%{id, message, by, buffer, open, cut}`, with the message
       # its run answers, the ids of the run before it, the notifications so far (newest
       # first), whether Muse is still at it and the failure that cut it short. Only the
       # last can be open, and only between turns: a turn that starts takes it over.
       wakes: [],
       # Muse's turns that are over, newest first: what still comes of one starts nothing.
       ended: [],
       # A `/compact`: the compaction item ends the turn instead of `turn/completed`.
       compact: false,
       items: %{},
       # Muse's items as last seen (itemId -> item), for revisions and deltas.
       muse: %{},
       # Muse's subagents and workflows, and those live as the thread shows them
       # (`HalC2.Orchestration.NativeSubagent`), by their key in `children`.
       children: Children.new(),
       subs: %{},
       # Approvals settled (their id) and requirements of them answered for the user
       # (`{id, requirement}`), newest first: Muse saying one again asks nobody again.
       answered: [],
       buffer: %{},
       flush_timer: nil,
       interrupted: false,
       usage: %{},
       # Whether Muse has started this run's turn (turn/started); before then, context
       # usage is still the last turn's.
       started: false,
       # The ids of the run that ended last.
       last_ids: nil,
       # Those of the last one Muse had started, for usage it reports after it: a run it
       # refused to start has none.
       usage_ids: nil,
       # Open prompts: request id -> {:approval, approval} | {:question, user input}, each
       # with the ids of the turn it was asked in (`:ids`).
       requests: %{}
     }}
  end

  # A program an earlier MC left running: this runtime goes on from its checkpoint.
  @impl true
  def handle_call({:adopt, %{dir: dir, snapshot: snapshot}}, _from, state) do
    Process.flag(:trap_exit, true)

    with {:ok, conn} <-
           Connection.start_link(
             adopt: %{dir: dir, offset: snapshot.offset, channel: snapshot.channel},
             handler: self(),
             dialect: :v2,
             log: snapshot.state.thread_id,
             program: "Muse Code",
             stderr_tail: true
           ),
         {:ok, restored} <- code_change(nil, snapshot.state, nil) do
      # A stop Muse answered keeps its bound across the move.
      if restored.turn != nil and restored.interrupted, do: settle_later(restored.turn)
      # A stop the save does not hold is sent once adopted: Muse's stop waits on its
      # answer, which must not hold the boot's reattach (`:resend_stop`).
      if restored.turn != nil and not restored.interrupted, do: send(self(), :resend_stop)
      Enum.each(restored.wakes, &redeliver(restored, &1))
      {:reply, :ok, Durable.restored(restored, :conn, conn, snapshot)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The run of a turn Muse started by itself: nothing is sent to Muse.
  @impl true
  def handle_call({:start_turn, %{wake: true} = turn}, _from, state) do
    {wake, wakes} = pop_wake(state.wakes, turn.ids.message)
    # Set aside, so what is replayed is this run's and no other wake's.
    state = begin_turn(%{state | wakes: []}, turn, (wake && wake.id) || Muse.command_id())

    case started(state) do
      # A message of the user's took the turn over: this run has nothing left to show.
      :ok when wake == nil ->
        finish(state, "completed", nil)
        {:reply, :ok, %{state | turn: nil, wakes: wakes}}

      :ok ->
        state = if state.model, do: AppliedModel.record(state, state.model), else: state
        state = replay(%{state | started: true}, wake)
        state = if state.turn && wake.cut, do: end_turn(state, "failed", wake.cut), else: state
        # The host that ran what the turn left going is gone.
        state = if wake[:gone], do: turn_over(state, [wake.id], "failed"), else: state
        {:reply, :ok, %{state | wakes: wakes ++ state.wakes}}

      # Stopped before it started, so Muse stops too.
      :ended ->
        {:reply, :ok, stop_wake(%{state | turn: nil, wakes: wakes}, wake)}
    end
  end

  def handle_call({:start_turn, turn}, _from, state) do
    state = begin_turn(state, turn, Muse.command_id())
    turn = state.turn

    with {:ok, state} <- ensure_session(state, turn),
         {:ok, state} <- select_model(state, turn.model) do
      state = AppliedModel.record(state, state.model)
      # A session Muse no longer had starts afresh with the whole thread, once the
      # turn surely goes to Muse: one the model switch failed for leaves that to the next.
      {state, turn} = HalC2.Orchestration.Handoff.fresh_start(state, turn)
      state = %{state | turn: turn}

      # A run that ended while the session opened never reaches Muse, nor does the
      # thread it was to hand a new session.
      case started(state) do
        :ok ->
          state = take_over(state)
          {:reply, :ok, send_turn(state, state.turn)}

        :ended ->
          {:reply, :ok, %{unsent_fresh(state, turn) | turn: nil}}
      end
    else
      {:error, reason, state} ->
        Logger.warning("muse turn failed to start: #{HalC2.Acp.Stderr.redact(inspect(reason))}")
        failure = start_failure("Muse Code", format(reason))
        state = HalC2.Orchestration.ContinuationRetry.refused(state, reason)
        finish(state, "failed", HalC2.Acp.Stderr.last_words(failure, reason))
        {:reply, :ok, %{state | turn: nil}}
    end
  end

  # IdleSessions' release: a runtime that took a turn since the thread looked idle keeps it,
  # and so does one with a turn of Muse's own whose run is still to come.
  # It leaves the registry before it answers: the registry drops a dead runtime's key
  # only when it gets to its exit, so a lookup right after the release would find a pid
  # that is gone. `terminate/2` runs after that, with the key free: a turn may start a
  # new runtime meanwhile, so for a moment two run for the thread, and nothing in
  # `terminate/2` may count on having the thread to itself.
  def handle_call(:release, _from, %{turn: nil, wakes: []} = state) do
    Registry.unregister(@registry, state.thread_id)
    {:stop, {:shutdown, :released}, :ok, state}
  end

  def handle_call(:release, _from, state), do: {:reply, :busy, state}

  # Pinned to a run, the interrupt stops only that run's turn: a different
  # turn that began since the caller read the run is not the caller's to stop.
  def handle_call({:interrupt, run_id}, _from, %{turn: %{ids: %{run: other}}} = state)
      when is_binary(run_id) and run_id != other,
      do: {:reply, {:error, "no running turn"}, state}

  # Between turns, stopping the thread stops the subagents and workflows it left running,
  # with the host that runs them; the next turn resumes the session. A stop naming an
  # earlier run than the last leaves them (`Orchestration.earlier_run?/3`).
  def handle_call({:interrupt, run_id}, _from, %{turn: nil} = state) do
    if Children.live?(state.children) and
         (run_id in [nil, state.last_ids.run] or
            not Orchestration.earlier_run?(state.thread_id, run_id, state.last_ids.run)),
       do: {:reply, :ok, close_host(state, "Muse Code was stopped.", "cancelled")},
       else: {:reply, {:error, "no running turn"}, state}
  end

  def handle_call({:interrupt, _run_id}, from, state), do: handle_call(:interrupt, from, state)

  # Muse cannot stop a compaction; closing its host does.
  def handle_call(:interrupt, _from, %{turn: turn, compact: true} = state) when turn != nil do
    state = %{state | interrupted: true} |> end_turn("interrupted", nil) |> close_host()
    {:reply, :ok, state}
  end

  def handle_call(:interrupt, _from, %{turn: turn} = state) when turn != nil do
    # Muse runs a turn it joined first, so stopping the run stops it too; all within
    # the one budget the caller waits for.
    deadline = deadline()

    for joined <- state.joined,
        do: command(state, "turn/interrupt", %{"turnId" => joined}, deadline)

    case command(state, "turn/interrupt", %{"turnId" => state.native}, deadline) do
      {:ok, _} ->
        settle_later(state.turn)
        {:reply, :ok, %{state | interrupted: true}}

      # A Muse that will not stop its turn is stopped with its host, as a compaction is:
      # the user's stop always stops.
      {:error, reason} ->
        require Logger

        Logger.warning(
          "Muse refused to stop its turn, closing its host: " <>
            ProviderEnding.summary(reason)
        )

        state = %{state | interrupted: true} |> end_turn("interrupted", nil) |> close_host()
        {:reply, :ok, state}
    end
  end

  def handle_call(:interrupt, _from, state), do: {:reply, {:error, "no running turn"}, state}

  def handle_call({:steer, run_id, message}, _from, %{turn: turn, compact: false} = state)
      when turn != nil and not state.interrupted and turn.ids.run == run_id do
    # Muse queues a steer until its turn takes it in, echoing the command id on the
    # `userMessage` it then records; a stop or a failure before that drops it
    # (`announce_unread/2`).
    id = Muse.command_id()

    params = %{
      "commandId" => id,
      "expectedTurnId" => state.native,
      "input" => input(message.text, message.attachments)
    }

    case command(state, "turn/steer", params) do
      {:ok, %{"turnId" => turn_id}} when turn_id == state.native ->
        unread = Map.get(turn, :unread_steers, []) ++ [{id, message.text}]
        {:reply, :ok, %{state | turn: Map.put(turn, :unread_steers, unread)}}

      {:ok, _} ->
        {:reply, {:error, "Muse steered a different turn."}, state}

      {:error, reason} ->
        {:reply, {:error, format(reason)}, state}
    end
  end

  def handle_call({:steer, _run_id, _message}, _from, state),
    do: {:reply, {:error, "Muse Code cannot be steered now"}, state}

  # An answer Muse accepts stays open until Muse settles it (approval/resolved,
  # userInput/settled): an approval can still gain a requirement (approval/updated).
  def handle_call({:respond, request_id, response}, _from, state) do
    case Map.fetch(state.requests, request_id) do
      :error ->
        {:reply, {:error, "no pending request #{request_id}"}, state}

      {:ok, {_kind, %{submitted: _}}} ->
        {:reply, :ok, state}

      {:ok, {:approval, approval}} ->
        decision = response["decision"] || "decline"

        with %{"choiceId" => choice} <- choices(approval)[decision] || {:error, :no_choice},
             {:ok, _} <-
               command(state, "approval/decide", decision_params(approval, choice)) do
          {:reply, :ok, submitted(state, request_id, decision)}
        else
          {:error, :no_choice} -> {:reply, {:error, "Muse did not offer this decision."}, state}
          {:error, reason} -> {:reply, {:error, format(reason)}, state}
        end

      {:ok, {:question, input}} ->
        with {:ok, answers} <- question_answers(input["questions"], response),
             {:ok, _} <-
               command(state, "userInput/answer", %{
                 "userInputId" => input["userInputId"],
                 "answers" => answers
               }) do
          {:reply, :ok, submitted(state, request_id, response)}
        else
          {:error, reason} -> {:reply, {:error, format(reason)}, state}
        end
    end
  end

  @impl true
  # Between turns the next turn's session takes the mode as it opens, but a turn Muse
  # starts by itself opens none, nor does a workflow that still runs.
  def handle_cast({:runtime_mode, mode}, %{session: session} = state) when is_binary(session) do
    case command(state, "session/setApprovalMode", %{"mode" => Muse.approval_mode(mode)}) do
      {:ok, _} ->
        state =
          if state.turn, do: %{state | turn: %{state.turn | runtime_mode: mode}}, else: state

        {:noreply, if(mode == "full-access", do: accept_open(state), else: state)}

      {:error, reason} ->
        Logger.warning("a Muse session kept its access mode: #{ProviderEnding.summary(reason)}")
        {:noreply, state}
    end
  end

  def handle_cast({:runtime_mode, _mode}, state), do: {:noreply, state}

  @impl true
  def handle_info({:json_rpc, _conn, {:checkpoint, checkpoint}}, state),
    do: {:noreply, Durable.checkpoint(checkpoint, __MODULE__, state, &flush(&1, :timer))}

  def handle_info(:durable_save, state),
    do: {:noreply, Durable.save_due(state, &flush(&1, :timer))}

  def handle_info({:json_rpc, _conn, {:response_after_restart, _method, _reply}}, state),
    do: {:noreply, state}

  @impl true
  # Muse's presentation receipts: the prompt itself arrives as a notification.
  def handle_info({:json_rpc, conn, {:request, id, method, _params}}, %{conn: conn} = state)
      when method in ["approval/request", "userInput/request"] do
    Connection.respond(conn, id, {:ok, %{}})
    {:noreply, state}
  end

  def handle_info({:json_rpc, conn, {:request, id, method, _params}}, %{conn: conn} = state) do
    Connection.respond(
      conn,
      id,
      {:error, %{"code" => -32601, "message" => "method not found: #{method}"}}
    )

    {:noreply, state}
  end

  # The account's quota, which is no session's.
  def handle_info(
        {:json_rpc, conn, {:notification, "usage/changed", %{} = params}},
        %{conn: conn} = state
      ) do
    HalC2.ProviderUsageLimits.muse_event(elem(state.host, 0), params)
    {:noreply, state}
  end

  def handle_info({:json_rpc, conn, {:notification, method, params}}, %{conn: conn} = state) do
    if is_map(params) and params["sessionId"] == state.session,
      do: {:noreply, heard(method, params, started(state, params))},
      else: {:noreply, state}
  end

  def handle_info({:EXIT, conn, reason}, %{conn: conn} = state) do
    at_work? = state.turn != nil or Enum.any?(state.wakes, & &1.open)
    ProviderEnding.log("muse", state.thread_id, at_work?, reason)
    # The session and model were the dead host's; the next host resumes the session.
    state = %{state | conn: nil, host: nil, session: nil, model: nil}

    # The MC ending Muse on the way down leaves the run for the next boot's recovery
    # (`HalC2.Orchestration.Recovery.stopping?/0`).
    if HalC2.Orchestration.Recovery.stopping?() do
      {:noreply, state}
    else
      failure = ProviderEnding.exited("Muse Code", reason) || "Muse Code exited unexpectedly"
      state = lose_children(state, "failed")
      state = if state.turn, do: end_turn(state, "failed", failure), else: state
      {:noreply, cut_wake(state, failure)}
    end
  end

  # A turn Muse has not ended in time after answering its stop is ended as
  # interrupted here, with its host, so the next turn resumes the session.
  def handle_info({:settle_interrupt, run_id}, %{turn: %{ids: %{run: run_id}}} = state)
      when state.interrupted,
      do: {:noreply, state |> end_turn("interrupted", nil) |> close_host()}

  # A Stop the thread recorded that the adopted save does not hold as sent: the MC went
  # between the two, before this runtime asked Muse to stop or before it saved that it
  # had. The stop goes out now, or the turn would run on (hal-c2#3375).
  def handle_info(:resend_stop, %{turn: turn, interrupted: false} = state) when turn != nil do
    if stop_requested?(state) do
      {:reply, _, state} = handle_call(:interrupt, nil, state)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(:resend_stop, state), do: {:noreply, state}

  # A turn stuck in a provider retry past its window stops as the user's Stop does, and
  # fails with the retry's failure (`HalC2.Orchestration.TurnWriter.retrying/2`).
  def handle_info({:retry_deadline, token}, state) do
    case retry_deadline(state, token) do
      {:stop, state} ->
        {:reply, _, state} = handle_call(:interrupt, nil, state)
        {:noreply, state}

      state ->
        {:noreply, state}
    end
  end

  # A wake no run will come for: the thread was put away, the engine never took it, or
  # its run was cancelled from the queue.
  def handle_info({:wake_refused, message_id}, state) do
    {wake, wakes} = pop_wake(state.wakes, message_id)
    {:noreply, stop_wake(%{state | wakes: wakes}, wake)}
  end

  # Muse went on with no turn of its own after its last child ended (`child_item/2`). A
  # child that ended later has its own message; the end of a run reports by itself.
  def handle_info({:child_ended, key}, state) do
    if state.turn == nil and state.wakes == [] and
         match?([%{key: ^key} | _], state.children.ended),
       do: Orchestration.Delegation.work_ended(state.thread_id)

    {:noreply, state}
  end

  def handle_info(:flush, state),
    do: {:noreply, Durable.flushed(state, flush(%{state | flush_timer: nil}, :timer))}

  def handle_info(_other, state), do: {:noreply, state}

  # A turn the store fails to record fails, and stops (`HalC2.Orchestration.Unrecorded`).
  defoverridable handle_info: 2, handle_call: 3

  @impl true
  def handle_info(message, state),
    do:
      HalC2.Orchestration.Unrecorded.handle_info(__MODULE__, message, state, fn m, s ->
        super(m, s)
      end)

  @impl true
  def handle_call(request, from, state),
    do:
      HalC2.Orchestration.Unrecorded.handle_call(request, from, state, fn r, f, s ->
        super(r, f, s)
      end)

  # Anything Muse says about this run's turn means it has started it.
  defp started(%{native: native} = state, params) when native != nil do
    if native in [params["turnId"], get_in(params, ["item", "turnId"])],
      do: %{state | started: true},
      else: state
  end

  defp started(state, _params), do: state

  @impl true
  def terminate(reason, state) do
    Durable.leaving(state, &flush(&1, :timer))
    session_stopped(state, reason)
    # An MC on its way down leaves them to the next boot (`Recovery.stopping?/0`).
    if not HalC2.Orchestration.Recovery.stopping?(), do: lose_children(state, "interrupted")
    :ok
  catch
    _, _ -> :ok
  after
    if state.conn, do: Connection.stop(state.conn)
  end

  @impl true
  def code_change(_old, state, _extra), do: {:ok, migrate(state)}

  # Every older state shape migrates forward here.
  defp migrate(%{v: @state_version} = state), do: state

  # v8 keeps the last run Muse started apart from the last run.
  defp migrate(%{v: 7} = state),
    do: state |> Map.merge(%{v: 8, usage_ids: state[:last_ids]}) |> migrate()

  # v7 keeps the subagents and workflows that outlive their turn. A workflow the running
  # turn shows as a tool call stays one (`item/2`).
  defp migrate(%{v: 6} = state) do
    # The prompt shown stays the child's: its latest item may no longer name it.
    shown =
      for {id, %{sub: sub} = entry} <- state[:subs] || %{} do
        item = state.muse[id]

        {if(entry[:prompt] in [nil, ""],
           do: item,
           else: Map.put(item, "objective", entry.prompt)
         ), sub}
      end

    children =
      Enum.reduce(shown, Children.new(), fn {item, sub}, children ->
        owner = %{run: sub.run, turn: item["turnId"] || state.native}
        children |> Children.hear(item, owner) |> elem(0)
      end)

    subs = for {_, %{native: key} = sub} <- shown, children.live[key], into: %{}, do: {key, sub}

    requests =
      Map.new(state[:requests] || %{}, fn {id, {kind, request}} ->
        {id, {kind, Map.put(request, :ids, state.turn.ids)}}
      end)

    state
    |> Map.merge(%{v: 7, children: children, subs: subs, requests: requests, answered: []})
    |> migrate()
  end

  # v6 keeps the turns Muse starts by itself between runs, and which turns are over. A
  # joined turn may be: v5 did not note its end.
  defp migrate(%{v: 5} = state) do
    ended = Enum.reject([state[:native] | Enum.to_list(state[:joined] || [])], &is_nil/1)
    state |> Map.merge(%{v: 6, wakes: [], ended: ended}) |> migrate()
  end

  # v5 starts a host for the project's workspace trust; one started before it was
  # started trusted.
  defp migrate(%{v: 4} = state) do
    host = with {instance, mode, cwd} <- Map.get(state, :host), do: {instance, mode, cwd, true}
    state |> Map.merge(%{v: 5, host: host}) |> migrate()
  end

  # v4 shows Muse's subagents as subagents. One the running turn already showed as a
  # tool call stays one, so it is not shown twice.
  defp migrate(%{v: 3} = state) do
    subs = for {id, %{"kind" => "subagent"}} <- state[:muse] || %{}, into: %{}, do: {id, :tool}
    state |> Map.merge(%{v: 4, subs: subs}) |> migrate()
  end

  # v3 knows whether Muse started the running turn; one running at the update has.
  defp migrate(%{v: 2} = state), do: state |> Map.merge(%{v: 3, started: true}) |> migrate()

  # v2 keeps the last turn's ids, not only its provider turn.
  defp migrate(%{v: 1} = state),
    do: state |> Map.delete(:last_turn) |> Map.merge(%{v: 2, last_ids: nil}) |> migrate()

  # --- turns -------------------------------------------------------------------

  # The run of `turn` drives Muse's turn `native`.
  defp begin_turn(state, turn, native) do
    ids = Map.put(turn.ids, :provider_turn, "provider-turn:#{turn.ids.driver}:#{turn.ids.run}")

    %{
      state
      | turn: %{turn | ids: ids, cwd: canonical(turn.cwd)},
        items: %{},
        muse: %{},
        native: native,
        joined: MapSet.new(),
        compact: false,
        interrupted: false,
        usage: %{},
        started: false
    }
  end

  # Muse is at turn `id` by itself: asks the thread for a run of it, queued behind any
  # other, which `handle_call({:start_turn, %{wake: true}})` hands what Muse said so far.
  defp wake(state, id, buffer) do
    wake = %{
      id: id,
      message: Entities.new_id("message"),
      by: state.last_ids,
      buffer: buffer,
      open: true,
      cut: nil
    }

    deliver(state, wake)
    %{state | wakes: state.wakes ++ [wake]}
  end

  # The run before it is the one whose work Muse goes on with.
  defp deliver(state, %{message: id, by: by}) do
    runtime = self()

    HalC2.Orchestration.Wake.deliver(
      state.thread_id,
      %{
        "text" => "Muse Code continued on its own.",
        "providerWake" => true,
        "notification" => %{
          "source" => %{"kind" => "background_task"},
          "outcome" => "updated",
          "summary" => "Muse Code continued on its own"
        }
      },
      instance: by && Entities.instance(by),
      message_id: id,
      origin_run_id: by && by.run,
      follow_up: true,
      on_dropped: fn -> send(runtime, {:wake_refused, id}) end
    )
  end

  # The MC that was to deliver the wake is gone: this one does, unless the message is on
  # the thread. A run that ended without this runtime will not come again.
  defp redeliver(state, %{message: id} = wake) do
    run =
      state.thread_id
      |> HalC2.Streams.state()
      |> HalC2.StreamState.list("run")
      |> Enum.find(&(&1["userMessageId"] == id))

    cond do
      run == nil -> deliver(state, wake)
      run["completedAt"] != nil -> send(self(), {:wake_refused, id})
      true -> :ok
    end
  end

  defp pop_wake(wakes, message_id) do
    case Enum.split_with(wakes, &(&1.message == message_id)) do
      {[wake], others} -> {wake, others}
      {[], others} -> {nil, others}
    end
  end

  defp replay(state, %{buffer: buffer}),
    do: List.foldr(buffer, state, fn {method, params}, s -> heard(method, params, s) end)

  # The turn Muse is at by itself joins the run that starts (see `joined`), which shows
  # what Muse said in it before; the run's own turn, sent next, has not started.
  defp take_over(state) do
    case List.last(state.wakes) do
      %{open: true} = wake ->
        state = %{state | wakes: List.delete(state.wakes, wake), started: true}
        %{replay(state, wake) | started: false}

      _ ->
        state
    end
  end

  # No run shows the wake. Like the user's stop, it closes a host that refuses.
  defp stop_wake(state, %{open: true, id: id}) do
    state = over(state, [id])

    case command(state, "turn/interrupt", %{"turnId" => id}) do
      {:ok, _} ->
        state

      {:error, reason} ->
        Logger.warning("Muse refused to stop its own turn, closing its host: #{format(reason)}")
        close_host(state)
    end
  end

  defp stop_wake(state, _wake), do: state

  # Muse's host is gone, and with it the turn it was at by itself, whose run to come
  # fails, and whatever the turns with a run to come left running (`gone`).
  defp cut_wake(state, failure) do
    state = %{state | wakes: Enum.map(state.wakes, &Map.put(&1, :gone, true))}

    case List.last(state.wakes) do
      %{open: true} = wake ->
        put_wake(over(state, [wake.id]), %{wake | open: false, cut: failure})

      _ ->
        state
    end
  end

  defp put_wake(state, wake),
    do: %{state | wakes: Enum.map(state.wakes, &if(&1.id == wake.id, do: wake, else: &1))}

  # Turns of Muse's that are over. The last few are enough: what comes late comes soon.
  defp over(state, ids), do: %{state | ended: Enum.take(ids ++ state.ended, 20)}

  # --- session -------------------------------------------------------------------

  # Muse refuses a workspace root that is not canonical (macOS's /tmp, a symlinked
  # checkout, another case than the disk's) and names canonical paths in its approvals.
  defp canonical(cwd) when is_binary(cwd) do
    case HalC2.Paths.real(cwd) do
      {:ok, real} -> HalC2.Paths.on_disk(real)
      {:error, _} -> HalC2.Paths.on_disk(cwd)
    end
  end

  defp canonical(cwd), do: cwd

  # The host's launch and its session's servers share one project environment
  # load (`HalC2.ProjectEnvironment.once/1`).
  defp ensure_session(state, turn),
    do: HalC2.ProjectEnvironment.once(fn -> launch_session(state, turn) end)

  defp launch_session(state, turn) do
    instance = Entities.instance(turn.ids)
    # A live host keeps the trust it started with while the project cannot be read (#1965).
    launched = if state.conn, do: elem(state.host, 3)

    trusted =
      if Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true,
        do: false,
        else: HalC2.Projects.trusted?(turn[:project_id], launched)

    host = {instance, turn.runtime_mode, turn.cwd, trusted}

    with {:ok, state} <- open_host(state, host, instance, turn),
         {:ok, state} <- open_session(state, turn) do
      # A session in place of a lost one is the thread's once it has been handed the
      # thread (`handed_fresh/2`): until then a new runtime finds the lost one again.
      if state.session != turn.native_thread_id and not Map.get(state, :fresh_start, false),
        do: record_session(state)

      {:ok, state}
    end
  end

  defp open_host(%{conn: conn, host: host} = state, host, _instance, _turn) when conn != nil,
    do: {:ok, state}

  defp open_host(state, {_, _, _, trusted} = host, instance, turn) do
    state = close_host(state)

    case Muse.connect(instance, turn.cwd,
           runtime_mode: turn.runtime_mode,
           trusted: trusted,
           log: state.thread_id,
           durable: state.thread_id,
           # The agent sandbox the project asks for (`HalC2.AgentSandbox`), or nil.
           contain: Map.get(turn, :contain),
           review: Map.get(turn, :review_sandbox) == true,
           project: turn
         ) do
      {:ok, conn, granted} ->
        {:ok, %{state | conn: conn, host: host, mcp?: "sessionMcp" in granted}}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # Muse gets ten seconds to end a turn after answering its stop (`:settle_interrupt`).
  defp settle_later(turn) do
    settle = Application.get_env(:hal_c2, :muse_interrupt_timeout_ms, 10_000)
    Process.send_after(self(), {:settle_interrupt, turn.ids.run}, settle)
  end

  # What the host runs ends as `status`: the turn that needs another host (another access
  # mode, say) interrupts the subagents and workflows earlier ones left.
  defp close_host(
         state,
         why \\ "Muse Code was stopped before its turn ended.",
         status \\ "interrupted"
       )

  defp close_host(%{conn: nil} = state, _why, _status), do: state

  # The connection may already be gone: `command/5` stops it when Muse does not answer.
  defp close_host(state, why, status) do
    close_conn(state.conn)
    flush_exit(state.conn)
    state = lose_children(state, status)
    cut_wake(%{state | conn: nil, host: nil, session: nil, model: nil}, why)
  end

  defp flush_exit(conn) do
    receive do
      {:EXIT, ^conn, _} -> :ok
    after
      0 -> :ok
    end
  end

  # The host already has the thread's session loaded.
  defp open_session(%{session: session} = state, %{native_thread_id: session} = turn)
       when is_binary(session),
       do: set_mode(state, turn)

  defp open_session(state, %{native_thread_id: id} = turn) when is_binary(id) do
    # A session keeps the approver it last had, Muse's own reviewer say.
    params =
      Map.merge(
        %{
          "sessionId" => id,
          "excludeItems" => true,
          "permissionProfile" => Muse.permission_profile(turn.runtime_mode)
        },
        config(state, turn)
      )

    case command(state, "session/resume", params) do
      # Muse has the session and cannot say what goes on in it: its turns would never end.
      {:ok, %{"session" => %{"sessionId" => ^id}, "history" => %{"noneReason" => @no_view}}} ->
        replace_session(state, turn)

      {:ok, %{"session" => %{"sessionId" => ^id} = session}} ->
        set_mode(%{state | session: id, model: session["modelId"]}, turn)

      # The host is out of step with the thread: it stops, and the next turn starts another.
      {:ok, _} ->
        {:error, "Muse resumed another session", close_host(state)}

      {:error, %{"data" => %{"kind" => kind}}} when kind in ["sessionNotFound", "notFound"] ->
        replace_session(state, turn)

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp open_session(state, turn), do: start_session(state, turn)

  # The thread's session is lost: a new one is handed the thread.
  defp replace_session(state, turn) do
    with {:ok, state} <- start_session(state, turn),
         do: {:ok, Map.put(state, :fresh_start, true)}
  end

  # A turn that started afresh (`Handoff.fresh_start/2`) but never reached Muse leaves
  # the new session as empty as it found it: the next turn hands it the thread.
  defp unsent_fresh(state, %{fresh_start: true}), do: Map.put(state, :fresh_start, true)
  defp unsent_fresh(state, _turn), do: state

  # The new session holds the thread once Muse takes this turn (`start/2`), so it
  # becomes the one the thread resumes.
  defp handed_fresh(state, %{fresh_start: true}) do
    record_session(state)
    state
  end

  defp handed_fresh(state, _turn), do: state

  defp start_session(state, turn) do
    id = Muse.command_id()

    params =
      Map.merge(
        %{
          "sessionId" => id,
          "workspaceRoot" => turn.cwd,
          "providerId" => "meta",
          "approvalMode" => Muse.approval_mode(turn.runtime_mode),
          "permissionProfile" => Muse.permission_profile(turn.runtime_mode)
        },
        config(state, turn)
      )
      |> then(&if(model?(turn.model), do: Map.put(&1, "modelId", turn.model), else: &1))

    case command(%{state | session: id}, "session/start", params) do
      {:ok, %{"session" => %{"sessionId" => ^id}, "history" => %{"noneReason" => @no_view}}} ->
        {:error, "Muse Code cannot show what goes on in the session it started",
         close_host(state)}

      {:ok, %{"session" => %{"sessionId" => ^id} = session}} ->
        {:ok, %{state | session: id, model: session["modelId"]}}

      {:ok, _} ->
        {:error, "Muse started a session under another id", close_host(state)}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # A resumed session keeps its last approval mode; the thread's may have changed.
  defp set_mode(state, turn) do
    case command(state, "session/setApprovalMode", %{
           "mode" => Muse.approval_mode(turn.runtime_mode)
         }) do
      {:ok, _} -> {:ok, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  # HAL-C2's tools, optional: Muse fails a whole run when a required server is unreachable.
  # The user's HTTP connectors (`HalC2.Mcp.Connectors.muse/1`) join them, optional too.
  defp config(%{mcp?: true} = state, _turn) do
    hal_c2 =
      case HalC2.Mcp.for_agent(state.thread_id, Entities.instance(state.turn.ids)) do
        %{url: url, authorization: authorization} ->
          %{
            "hal-c2" => %{
              "transport" => "streamableHttp",
              "mode" => "optional",
              "url" => url,
              "headers" => %{"Authorization" => authorization}
            }
          }

        _ ->
          %{}
      end

    servers =
      Map.merge(
        HalC2.Mcp.Connectors.muse(HalC2.Mcp.Connectors.for_thread(state.thread_id)),
        hal_c2
      )

    if servers == %{}, do: %{}, else: %{"config" => %{"mcpServers" => servers}}
  end

  defp config(_state, _turn), do: %{}

  defp model?(model), do: is_binary(model) and model not in ["", "default"]

  defp select_model(state, model) do
    if model?(model) and model != state.model do
      case command(state, "session/setModel", %{
             "model" => %{"modelId" => model, "providerId" => "meta"}
           }) do
        {:ok, _} -> {:ok, %{state | model: model}}
        {:error, reason} -> {:error, "could not select #{model}: #{format(reason)}", state}
      end
    else
      {:ok, state}
    end
  end

  defp record_session(state) do
    ids = state.turn.ids

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &Map.put(&1, "nativeThreadRef", Entities.provider_ref(state.session, ids.driver))
        )
      ]
    end)
  end

  # A command: the session and a fresh command id go with every one, and Muse's
  # "overloaded" and "backpressured" are retried under the same id.
  # A command, sent again while Muse is overloaded, all before `deadline`: the public
  # calls wait 35s, so a retry never lands after its caller gave up.
  defp command(state, method, params, deadline \\ deadline(), attempt \\ 1) do
    id = params["commandId"] || Muse.command_id()
    params = Map.merge(%{"sessionId" => state.session, "commandId" => id}, params)
    left = deadline - System.monotonic_time(:millisecond)

    case left > 0 && Connection.call(state.conn, method, params, left) do
      false ->
        {:error, "Muse Code did not answer #{method} in time"}

      {:error, %{"code" => code}} when code in @retryable and attempt < 3 ->
        Process.sleep(200 * attempt)
        command(state, method, params, deadline, attempt + 1)

      {:ok, result} when is_map(result) ->
        {:ok, result}

      {:ok, _} ->
        {:error, "Muse answered #{method} with something other than an object"}

      error ->
        error
    end
  catch
    # The request may still land, so the host is out of step with the MC: it stops,
    # and its exit ends the turn and drops the session like any host exit.
    :exit, _ ->
      close_conn(state.conn)
      {:error, "Muse Code did not answer #{method}"}
  end

  defp deadline,
    do:
      System.monotonic_time(:millisecond) +
        Application.get_env(:hal_c2, :muse_command_timeout_ms, 30_000)

  defp close_conn(conn) do
    Connection.stop(conn)
  catch
    :exit, _ -> :ok
  end

  defp send_turn(state, turn) do
    case Regex.run(~r/^\/compact(?:\s|$)/, String.trim(turn.text || "")) do
      # A turn that starts afresh carries the thread around its text (`Handoff.afresh/1`),
      # so it is no bare `/compact`; should one be, the next turn still hands the thread.
      [_] -> compact(unsent_fresh(state, turn))
      nil -> start(state, turn)
    end
  end

  defp compact(state) do
    state = %{state | compact: true, started: true}

    case command(state, "session/compact", %{"commandId" => state.native}) do
      {:ok, %{"status" => "accepted"}} ->
        state

      {:ok, %{"status" => "noop"} = r} ->
        end_turn(%{state | compact: false}, "failed", r["reason"] || "Nothing to compact.")

      {:ok, other} ->
        failure = other["reason"] || "Muse could not compact (#{inspect(other["status"])})."
        end_turn(%{state | compact: false}, "failed", failure)

      {:error, reason} ->
        end_turn(%{state | compact: false}, "failed", format(reason))
    end
  end

  defp start(state, turn) do
    attachments = Map.get(turn, :attachments, [])
    effort = effort(state, turn)

    params =
      %{
        "commandId" => state.native,
        "input" => input(turn.text, attachments),
        "displayText" => if(turn.text in [nil, ""], do: "Image attachment", else: turn.text),
        # A resumed session keeps the root it started with; edits land in this checkout.
        "workspaceRoots" => [turn.cwd],
        "ifBusy" => "queue"
      }
      |> then(&if(effort, do: Map.put(&1, "reasoningEffort", effort), else: &1))

    case command(state, "turn/start", params) do
      {:ok, %{"turnId" => id}} when id == state.native ->
        handed_fresh(state, turn)

      # A turn this run does not own may still be running there: the host stops.
      {:ok, _} ->
        unsent_fresh(state, turn)
        |> close_host()
        |> end_turn("failed", "Muse started the turn under another id")

      # A refusal on the subscription quota carries it in the error's data, as the
      # turn's own failure does: the thread is Limited, not just failed.
      {:error, reason} ->
        state = unsent_fresh(state, turn)
        state = if never_got?(reason), do: put_in(state.turn[:unsent], true), else: state
        end_turn(state, "failed", start_refusal(reason))
    end
  end

  # Whether a `turn/start` that failed with `reason` surely left Muse without the message,
  # which its run then records: Muse refused it, or was gone before it was written. An
  # internal error of Muse's, or no answer at all, says neither.
  defp never_got?(%{"unsent" => true}), do: true
  defp never_got?(%{"ended" => true}), do: false
  defp never_got?(%{"code" => code}) when is_integer(code), do: code != -32_603
  defp never_got?(_reason), do: false

  defp start_refusal(%{"data" => %{"quota" => %{}} = data} = reason),
    do: failure(%{"error" => Map.merge(data, %{"message" => format(reason)})})

  defp start_refusal(reason), do: format(reason)

  # The text (with where each attachment is saved) and the images the model takes inline.
  defp input(text, attachments) do
    [%{"type" => "text", "text" => HalC2.Attachments.prompt_text(text, attachments)}] ++
      for {mime, data} <- HalC2.Attachments.native_images(attachments),
          do: %{"type" => "image", "mediaType" => mime, "base64Data" => data}
  end

  # The composer's options arrive as option id -> value (`Orchestration` turn fields).
  # The chosen effort, if the session's model offers it: a choice kept from another
  # model may not be one this model takes. Without the catalog, any effort Muse knows.
  defp effort(state, turn) do
    effort = option(turn, "reasoningEffort")
    model = if model?(turn.model), do: turn.model, else: state.model

    case HalC2.Acp.entry(Entities.instance(turn.ids)) do
      %{"models" => models} when is_list(models) ->
        case Enum.find(models, &(&1["slug"] == model)) do
          %{"capabilities" => %{} = capabilities} -> Muse.effort(effort, capabilities)
          _ -> if Muse.effort?(effort), do: effort
        end

      _ ->
        if Muse.effort?(effort), do: effort
    end
  end

  defp option(turn, id) do
    case (Map.get(turn, :options) || %{})[id] do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  # --- notifications ---------------------------------------------------------------

  # What is said of a child of a turn that is over (its item, an approval it waits for)
  # is heard whatever turn runs now. That of a turn whose run is still to come is held
  # for it with the turn's own.
  defp heard(method, %{"item" => %{"itemId" => _, "kind" => kind} = item} = params, state)
       when kind in @child_kinds and method in ["item/started", "item/updated", "item/completed"] do
    wake = Enum.find(state.wakes, &(&1.id == item["turnId"]))

    cond do
      Children.live?(state.children, item) -> child_item(state, item)
      wake != nil -> hold(state, wake, method, params)
      true -> notification(method, params, state)
    end
  end

  defp heard(method, %{"approvalId" => id} = params, %{turn: nil} = state)
       when method in ["approval/requested", "approval/updated", "approval/resolved"] do
    known? =
      open?(state, id) or Children.asker(state.children, params["subagentOrigin"]) != :unknown

    cond do
      state.wakes != [] and not known? -> hold(state, List.last(state.wakes), method, params)
      method == "approval/resolved" -> settled(state, params)
      true -> approval(state, method, params)
    end
  end

  defp heard(method, params, state), do: notification(method, params, state)

  # Muse lost events this client needs: the session's view cannot be trusted.
  defp notification("view/gap", _params, state) do
    lost = "Muse Code lost session events."
    state = close_host(state, lost, "failed")
    if state.turn, do: end_turn(state, "failed", lost), else: state
  end

  # Muse may report the context after `turn/completed`; it goes to the last turn it started.
  defp notification("session/contextUsage", %{"usedTokens" => used} = params, state)
       when is_integer(used) do
    usage = %{"usedTokens" => used}

    usage =
      if is_integer(params["windowTokens"]),
        do: Map.put(usage, "maxTokens", params["windowTokens"]),
        else: usage

    between? = state.turn == nil or not state.started

    case List.last(state.wakes) do
      # The last turn is one whose run is still to come: the usage is that run's.
      %{id: id} = wake when between? and (wake.open or id == hd(state.ended)) ->
        hold(state, wake, "session/contextUsage", params)

      _ when state.turn != nil and between? ->
        last_turn_usage(state, usage)

      _ ->
        token_usage(state, usage)
    end
  end

  # A turn Muse starts by itself, for work it left running (hal-c2#1684).
  defp notification("turn/started", %{"turnId" => id} = params, %{turn: nil} = state) do
    if id in state.ended or Enum.any?(state.wakes, &(&1.id == id)),
      do: state,
      else: wake(state, id, [{"turn/started", params}])
  end

  defp notification(method, params, %{turn: nil} = state) do
    id = params["turnId"] || get_in(params, ["item", "turnId"])

    case List.last(state.wakes) do
      %{open: true, id: own} = wake when method == "turn/completed" and id == own ->
        state |> over([own]) |> hold(%{wake | open: false}, method, params)

      %{open: true, id: own} = wake when id in [nil, own] ->
        hold(state, wake, method, params)

      _ ->
        state
    end
  end

  # Muse took the prompt: `turn/start` answers a queued one too.
  defp notification("turn/started", %{"turnId" => id}, state) when id == state.native do
    commit(state, &confirmed(&1, state.turn.ids))
    state
  end

  # Muse starts a turn of its own when a workflow finishes; the running run shows it.
  defp notification("turn/started", %{"turnId" => id}, state) do
    if id in state.ended,
      do: state,
      else: %{state | joined: MapSet.put(state.joined, id)}
  end

  defp notification(method, %{"item" => %{"itemId" => _} = item}, state)
       when method in ["item/started", "item/updated", "item/completed"] do
    previous = state.muse[item["itemId"]]

    cond do
      item["kind"] == "userMessage" and is_binary(item["commandId"]) ->
        steer_read(state, item["commandId"])

      item["kind"] in @skipped_items ->
        state

      not owns?(state, item["turnId"]) and not (state.compact and item["kind"] == "compaction") ->
        state

      previous && (previous["revision"] || 0) >= (item["revision"] || 0) ->
        state

      true ->
        state |> Map.update!(:muse, &Map.put(&1, item["itemId"], item)) |> item(item)
    end
  end

  defp notification("item/delta", %{"itemId" => id, "delta" => delta} = params, state)
       when is_binary(delta) do
    case state.muse[id] do
      %{"status" => "inProgress"} = item -> delta(state, item, params["field"] || "text", delta)
      _ -> state
    end
  end

  defp notification("turn/completed", %{"turnId" => id} = params, %{compact: false} = state)
       when id == state.native do
    state = completed_usage(state, params["usage"])
    status = turn_status(state, params)
    failure = if status == "failed", do: failure(params)

    end_turn(state, status, failure)
  end

  defp notification("turn/completed", %{"turnId" => id} = params, state) do
    if MapSet.member?(state.joined, id),
      do:
        %{state | joined: MapSet.delete(state.joined, id)}
        |> turn_over([id], turn_status(state, params))
        |> over([id]),
      else: state
  end

  defp notification("session/tokenUsage", %{"turnId" => id, "usage" => usage}, state)
       when is_map(usage) do
    if owns?(state, id), do: completed_usage(state, usage), else: state
  end

  # Cancelled entries are no longer part of the plan.
  defp notification("session/todoListChanged", %{"items" => items}, state)
       when is_list(items) and state.turn != nil do
    items = Enum.reject(items, &(&1["status"] in ["cancelled", "canceled"]))

    steps =
      for {item, index} <- Enum.with_index(items, 1) do
        %{
          "id" => "step-#{index}",
          "text" => item["text"] || "Step #{index}",
          "status" =>
            case item["status"] do
              "completed" -> "completed"
              status when status in ["inProgress", "in_progress"] -> "running"
              _ -> "pending"
            end
        }
      end

    state |> flush() |> write_todo("todos:#{state.turn.ids.run}", steps)
  end

  # Muse retries a request to its model, or the turn.
  defp notification(method, params, state)
       when method in ["turn/modelRetryScheduled", "turn/retryScheduled"] do
    if owns?(state, params["turnId"]), do: retry(state, params), else: state
  end

  defp notification(method, params, state)
       when method in ["approval/requested", "approval/updated"] do
    approval(state, method, params)
  end

  defp notification("userInput/requested", %{"userInputId" => id} = input, state) do
    if owns?(state, input["turnId"]) and not open?(state, id),
      do: question(state, input),
      else: state
  end

  defp notification(method, params, state)
       when method in ["approval/resolved", "userInput/settled"],
       do: settled(state, params)

  defp notification(_method, _params, state), do: state

  defp turn_status(state, params) do
    case params["terminal"] do
      "completed" -> "completed"
      "cancelled" when state.interrupted -> "interrupted"
      "cancelled" -> "cancelled"
      _ -> "failed"
    end
  end

  defp hold(state, wake, method, params),
    do: put_wake(state, %{wake | buffer: [{method, params} | wake.buffer]})

  defp owns?(_state, nil), do: true
  defp owns?(state, id), do: id == state.native or MapSet.member?(state.joined, id)

  # --- items -----------------------------------------------------------------------

  defp native(state, item), do: "#{state.turn.ids.run}:#{item["itemId"]}"

  defp item(state, %{"kind" => "agentMessage"} = item), do: text_item(state, item, :assistant)
  defp item(state, %{"kind" => "reasoning"} = item), do: text_item(state, item, :reasoning)

  defp item(state, %{"kind" => "compaction"} = item) do
    native = native(state, item)

    state =
      state
      |> flush()
      |> ensure_item(native, :compaction, %{
        "driver" => "muse",
        "title" => "Compacting context..."
      })

    case status(item) do
      "running" ->
        state

      status ->
        title =
          case status do
            "completed" -> "Context compacted"
            "cancelled" -> "Context compaction stopped"
            _ -> "Context compaction failed"
          end

        state = finish_item(state, native, status, &Map.put(&1, "title", title))

        if state.compact,
          do:
            end_turn(
              state,
              if(status == "cancelled" and state.interrupted, do: "interrupted", else: status),
              if(status == "failed", do: item["failureReason"] || item["reason"] || title)
            ),
          else: state
    end
  end

  # One a runtime before v7 showed as a tool call goes on as one.
  defp item(state, %{"kind" => kind} = item) when kind in @child_kinds do
    if Map.has_key?(state.items, native(state, item)),
      do: tool_item(state, item),
      else: child_item(state, item)
  end

  defp item(state, item), do: tool_item(state, item)

  # Muse's own subagent or workflow is a provider-native subagent: its objective is the
  # child thread's prompt, what Muse says it is doing the progress, its result the answer.
  # A subagent's own transcript (`childSessionId`) is not streamed; a workflow's agents
  # are listed in its thread.
  defp child_item(state, item) do
    owner =
      if state.turn != nil and owns?(state, item["turnId"]),
        do: %{run: state.turn.ids.run, turn: item["turnId"] || state.native}

    {_, changes} = heard = Children.hear(state.children, item, owner)

    # Between turns that may be the last thing a delegated task of this thread waited on.
    # Muse often goes on with a turn of its own then, whose run answers, and gives no
    # sign of it before: the caller is told once that has had the time to start.
    for {:ended, key, _, _} <- changes, state.turn == nil and state.wakes == [] do
      wait = Application.get_env(:hal_c2, :muse_follow_up_ms, 3_000)
      Process.send_after(self(), {:child_ended, key}, wait)
    end

    changed(state, heard)
  end

  defp turn_over(state, turns, status),
    do: changed(state, Children.turn_over(state.children, turns, status))

  # The host is gone, or about to be: nothing of its is live or waits for an answer. What
  # waited on work that ran between turns, with no run to come, hears of its end.
  defp lose_children(state, status) do
    session_ended(state, if(status == "failed", do: :failed, else: :closed))
    idle? = state.turn == nil and state.wakes == [] and Children.live?(state.children)

    state =
      state
      |> changed(Children.settle(state.children, status))
      |> cancel_requests(fn _ -> true end)

    if idle?, do: Orchestration.Delegation.work_ended(state.thread_id)
    state
  end

  # A child that ended waits for no answer.
  defp changed(state, {children, changes}) do
    state = Enum.reduce(changes, %{state | children: children}, &child_change/2)

    if Enum.any?(changes, &match?({:ended, _, _, _}, &1)),
      do: cancel_requests(state, &(asker(state, &1) == :ended)),
      else: state
  end

  # Its turn item goes after the text before it. No item of the turn's own shows it, so
  # a retry the turn was in is told here that Muse went on.
  defp child_change({:started, key, task}, state) do
    state = state |> went_on() |> flush()
    %{state | subs: Map.put(state.subs, key, NativeSubagent.start(state.turn.ids, key, task))}
  end

  defp child_change({:ended, key, status, result}, state) do
    state = flush(state)
    {sub, subs} = Map.pop!(state.subs, key)
    NativeSubagent.finish(sub, status, result)
    %{state | subs: subs}
  end

  defp child_change({change, key, said}, state) do
    sub = state.subs[key]

    sub =
      case change do
        :prompt -> NativeSubagent.prompt(sub, said)
        :progress -> NativeSubagent.progress(sub, said)
        :agent -> workflow_agent(sub, key, said, instance(state))
      end

    %{state | subs: Map.put(state.subs, key, sub)}
  end

  defp instance(%{turn: %{ids: ids}}), do: Entities.instance(ids)
  defp instance(state), do: Entities.instance(state.last_ids)

  defp workflow_agent(sub, key, agent, instance) do
    native = "#{key}:#{agent.id}"

    NativeSubagent.item(sub, native, "subagent", agent.status, %{
      "title" => agent.title,
      "subagentId" => "node:subagent:#{sub.driver}:#{native}",
      "origin" => "provider_native",
      "driver" => sub.driver,
      "providerInstanceId" => instance,
      "childThreadId" => nil,
      "prompt" => agent.title,
      "result" => agent.result
    })
  end

  defp tool_item(state, item) do
    status = status(item)

    if item["kind"] == "toolCall" and item["tool"] in @hidden_tools and status != "failed" do
      state
    else
      {kind, fields} = tool(item, status)
      native = native(state, item)
      state = state |> flush() |> ensure_item(native, kind, fields)

      if status == "running",
        do: update_item(state, native, fields),
        else: finish_item(state, native, status, &Map.merge(&1, fields))
    end
  end

  # Text streams through deltas; the completed item's text is authoritative.
  defp text_item(state, item, kind) do
    native = native(state, item)
    state = ensure_item(state, native, kind)

    case status(item) do
      "running" ->
        state

      status ->
        text = text(item)

        state
        |> flush()
        |> finish_item(native, status, fn entity ->
          Map.merge(entity, %{"text" => text || entity["text"] || "", "streaming" => false})
        end)
    end
  end

  defp text(%{"text" => text}) when is_binary(text) and text != "", do: text
  defp text(%{"summary" => [_ | _] = summary}), do: Enum.join(summary, "\n")
  defp text(_item), do: nil

  defp delta(state, item, field, delta) do
    native = native(state, item)

    {item, write} =
      cond do
        field == "text" ->
          {Map.update(item, "text", delta, &((&1 || "") <> delta)), {"text", delta}}

        field in ["output", "visibleOutput"] ->
          {Map.update(item, "visibleOutput", delta, &((&1 || "") <> delta)), {"output", delta}}

        String.starts_with?(field, "summary.") ->
          # Reasoning summaries stream by paragraph into one text.
          summary = item["summary"] || []

          case Integer.parse(String.replace_prefix(field, "summary.", "")) do
            {n, ""} when n >= 0 and n < 100 ->
              summary = summary ++ List.duplicate("", max(0, n + 1 - length(summary)))
              joined = if n > 0 and Enum.at(summary, n) == "", do: "\n" <> delta, else: delta

              {Map.put(item, "summary", List.update_at(summary, n, &(&1 <> delta))),
               {"text", joined}}

            _ ->
              {item, nil}
          end

        true ->
          {item, nil}
      end

    state = %{state | muse: Map.put(state.muse, item["itemId"], item)}

    case {item["kind"], write} do
      {_, nil} ->
        state

      {kind, {field, text}} when kind in ["agentMessage", "reasoning"] and field == "text" ->
        kind = if kind == "agentMessage", do: :assistant, else: :reasoning
        state |> ensure_item(native, kind) |> buffer(native, "text", text)

      {_kind, {"output", text}} ->
        if Map.has_key?(state.items, native),
          do: buffer(state, native, "output", text),
          else: state

      _ ->
        state
    end
  end

  # A running item's fields as they change (arguments stream in).
  defp update_item(state, native, fields) do
    %{id: item_id} = state.items[native]
    at = Entities.now()
    # Streamed output is appended; a snapshot would race the buffer.
    fields = Map.delete(fields, "output")

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "turn-item",
          item_id,
          &Map.merge(&1, Map.put(fields, "updatedAt", at))
        )
      ]
    end)

    state
  end

  @doc false
  # Unrecognized terminal states never show as successful work.
  def status(%{"status" => "inProgress"}), do: "running"
  def status(%{"status" => "cancelled"}), do: "cancelled"
  # The spelling Muse's todos already come in both ways (`session/todoListChanged`).
  def status(%{"status" => "canceled"}), do: "cancelled"

  def status(%{"status" => "completed", "kind" => "compaction", "outcome" => outcome})
      when outcome not in [nil, "compacted"],
      do: "failed"

  def status(%{"status" => "completed"}), do: "completed"
  def status(%{"status" => "failed"}), do: "failed"
  def status(_item), do: "failed"

  @doc false
  # A Muse tool, subagent or workflow as a turn item: `{kind, fields}`. The fields
  # read out of the item are Muse's shape of the day, as on the subagent path
  # (`subagent_result/2`): a value of some other shape than the text it has been
  # so far degrades this item, not the turn.
  def tool(item, status) do
    args = decode_args(item["args"])
    name = non_empty(item["tool"], nil) || non_empty(item["kind"], nil)
    result = if is_map(item["result"]), do: item["result"], else: %{}
    first_binary = fn values -> Enum.find(values, &is_binary/1) end

    title =
      case item["kind"] do
        "subagent" ->
          non_empty(item["objective"], nil) || non_empty(item["role"], "Muse agent")

        "workflow" ->
          non_empty(item["entryId"], "Workflow")

        _ ->
          name
      end

    detail =
      if status == "failed",
        do:
          non_empty(item["failureReason"], nil) ||
            "Muse reported #{non_empty(item["status"], status)}."

    summary =
      if is_list(item["summary"]),
        do: item["summary"] |> Enum.filter(&is_binary/1) |> Enum.join("\n")

    text =
      first_binary.([item["visibleOutput"], result["summary"], item["text"]]) ||
        summary ||
        first_binary.([item["finalSummary"], item["fallbackText"], item["objective"]]) || ""

    output = [detail, text] |> Enum.filter(&(&1 not in [nil, ""])) |> Enum.join("\n")
    title = if detail, do: "#{title}: #{detail}", else: title
    string = fn keys -> Enum.find_value(keys, &(is_binary(args[&1]) && args[&1])) end

    cond do
      item["kind"] == "userShell" or
          (is_binary(item["tool"]) and item["tool"] =~ ~r/shell|bash|exec_command/i) ->
        {:command,
         %{
           "title" => title,
           "input" => item["commandText"] || string.(["command", "cmd"]) || item["args"] || "",
           "output" => output
         }
         |> put_present("exitCode", item["exitCode"])}

      item["kind"] == "toolCall" and name =~ ~r/write|edit|patch/i and
          is_binary(string.(["file_path", "path", "filePath"])) ->
        path = String.trim(string.(["file_path", "path", "filePath"]))
        old = string.(["old_string", "old_str", "oldStr", "oldText"])
        new = string.(["new_string", "new_str", "newStr", "newText", "content"])

        # Muse says what it was asked to change, which a call that completed did. Without
        # the text it replaced, that may be a new file or all of an old one.
        change =
          FileDiff.patch(string.(["diff", "patch", "diffStr"]), %{path: path}) ||
            (old && new && FileDiff.piece(path, old, new))

        diff = if status == "completed" and change, do: FileDiff.fields([change])

        {:file,
         %{"title" => title, "fileName" => path}
         |> put_present("oldStr", old)
         |> put_present("newStr", new)
         |> Map.merge(FileDiff.ended(status, output, diff))}

      item["kind"] == "toolCall" and name =~ ~r/web|browse|fetch/i ->
        query = string.(["query", "url", "pattern"])

        {:web,
         %{"title" => title}
         |> put_present("patterns", query && [String.trim(query)])
         |> put_present(
           "results",
           web_results(item["tool"], detail, text, string.(["url"]), output)
         )}

      true ->
        {:tool,
         %{
           "title" => title,
           "toolName" => title,
           "input" => if(args == %{}, do: item["args"] || "", else: args),
           "output" => output
         }}
    end
  end

  # A search lists its hits; a page fetch (or a failure) shows its text under its link.
  defp web_results("web_search", nil, text, _url, _output) do
    case JSON.decode(text) do
      {:ok, %{"results" => results}} when is_list(results) ->
        for result <- results, is_map(result) do
          for key <- ["url", "title", "snippet"],
              text = is_binary(result[key]) && String.trim(result[key]),
              text not in [false, ""],
              into: %{},
              do: {key, text}
        end
        |> Enum.reject(&(&1 == %{}))

      _ ->
        web_results(nil, nil, text, nil, text)
    end
  end

  defp web_results(_tool, _detail, _text, _url, ""), do: nil

  defp web_results(_tool, _detail, _text, url, output),
    do: [%{"snippet" => output} |> put_present("url", url && String.trim(url))]

  defp decode_args(args) when is_binary(args) do
    case JSON.decode(args) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode_args(_args), do: %{}

  # --- usage and retries -------------------------------------------------------------

  # A failed turn's structured provider failure. Only a quota error (Muse's
  # `error.quota`) is a `usage_limit`, as Codex's and Claude's: the thread reads its error
  # class and reset from it, and its queue waits (`TurnWriter.finish/3`). A plain rate
  # limit (429) is an ordinary failed turn.
  defp failure(params) do
    error = if is_map(params["error"]), do: params["error"], else: %{}
    message = error["message"] || params["reason"] || "Muse Code turn failed"
    quota = if is_map(error["quota"]), do: error["quota"]

    if quota != nil do
      %{
        "class" => "usage_limit",
        "message" => message,
        "code" => quota["limitKind"] || "usage_limit",
        "retryable" => nil,
        "resetAt" => reset_at(quota["resetsAtMs"])
      }
    else
      %{
        "class" => "provider_error",
        "message" => message,
        "code" => error["kind"] || "provider_error",
        "retryable" => nil
      }
    end
  end

  defp reset_at(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, at} -> DateTime.to_iso8601(at)
      _ -> nil
    end
  end

  defp reset_at(_ms), do: nil

  defp completed_usage(state, usage) when is_map(usage) do
    token_usage(state, %{
      "inputTokens" => usage["inputTokens"],
      "cachedInputTokens" => usage["cacheReadTokens"] || usage["cachedTokens"],
      "outputTokens" => usage["outputTokens"],
      "reasoningOutputTokens" => usage["reasoningTokens"]
    })
  end

  defp completed_usage(state, _usage), do: state

  # Muse reports a turn's context usage after it completes, and the next run may have
  # started meanwhile: the usage stays with the turn it followed.
  defp last_turn_usage(%{usage_ids: nil} = state, _usage), do: state

  defp last_turn_usage(state, usage) do
    if is_integer(usage["usedTokens"]) do
      HalC2.ReviewSandbox.spent(
        state.thread_id,
        state.usage_ids.provider_turn || "main",
        usage["usedTokens"]
      )
    end

    usage = Map.put(usage, "updatedAt", Entities.now())
    ids = state.usage_ids

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &Map.put(&1, "contextUsage", usage)
        ),
        Orchestration.upsert(
          stream,
          "provider-turn",
          ids.provider_turn,
          &Map.put(&1, "tokenUsage", Map.merge(&1["tokenUsage"] || %{}, usage))
        )
      ]
    end)

    state
  end

  # The meter needs Muse's context usage, which the provider thread keeps (the meter
  # reads it there) and the turn records; the turn's totals ride along with it.
  defp token_usage(state, usage) do
    usage = Map.merge(state.usage, Map.reject(usage, fn {_k, v} -> v == nil end))
    state = %{state | usage: usage}
    ids = if state.turn, do: state.turn.ids, else: state.usage_ids

    if is_integer(usage["usedTokens"]) and ids do
      HalC2.ReviewSandbox.spent(state.thread_id, ids.provider_turn || "main", usage["usedTokens"])
      usage = Map.put(usage, "updatedAt", Entities.now())

      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "provider-thread",
            ids.provider_thread,
            &Map.put(&1, "contextUsage", usage)
          ),
          Orchestration.upsert(
            stream,
            "provider-turn",
            ids.provider_turn,
            &Map.put(&1, "tokenUsage", Map.merge(&1["tokenUsage"] || %{}, usage))
          )
        ]
      end)
    end

    state
  end

  # A provider retry is one item per turn, running until the turn goes on or ends.
  defp retry(state, params) do
    native = "terminal-failure:#{state.turn.ids.provider_turn}"
    # Muse counts the first request as an attempt, the entry only the retries. An older
    # Muse named the attempt to come instead of the one that failed.
    attempt = max(1, params["attempt"] || (params["nextAttempt"] || 2) - 1)

    fields = %{
      "title" => "Provider retry",
      "failure" => %{
        "class" => "provider_error",
        "message" => params["reason"] || retried(params),
        "code" => params["errorKind"],
        "retryable" => true
      },
      "retry" => %{
        "attempt" => attempt,
        "maxAttempts" => max(attempt, (params["maxAttempts"] || 1) - 1),
        "retryDelayMs" => max(0, round(params["retryDelayMs"] || 0))
      }
    }

    state = state |> flush() |> ensure_item(native, :error, fields)
    state |> update_item(native, Map.put(fields, "status", "running")) |> retrying(native)
  end

  defp retried(%{"httpStatus" => status}) when is_integer(status),
    do: "Model request failed (HTTP #{status})."

  defp retried(%{"errorKind" => kind}) when is_binary(kind), do: "Model request failed (#{kind})."
  defp retried(_params), do: "Model request failed."

  # --- approvals and questions -------------------------------------------------------

  defp open?(state, native), do: open_id(state, native) != nil

  defp open_id(state, native) do
    Enum.find_value(state.requests, fn {id, {_, request}} ->
      if (request["approvalId"] || request["userInputId"]) == native, do: id
    end)
  end

  # A child asks between turns too: under the ids of the turn that ended last.
  defp approval(state, method, %{"approvalId" => id} = approval) do
    child? = approval["subagentOrigin"] != nil
    open = open_id(state, id)

    cond do
      id in state.answered or requirement(approval) in state.answered ->
        state

      open != nil and method == "approval/updated" ->
        renewed(state, open, approval)

      open != nil or (not child? and (state.turn == nil or not owns?(state, approval["turnId"]))) ->
        state

      # Nobody waits for the answer any more, or nobody can be shown who does.
      child? and lost?(state, approval) ->
        elem(decide(state, approval, "decline"), 1)

      # Muse does not give a workflow's children the session's allowAll mode. One Muse
      # will not take an accept for goes to the user instead.
      child? and mode(state) == "full-access" ->
        case decide(state, approval, "accept") do
          {:ok, state} -> state
          {:error, state} -> ask(state, approval)
        end

      true ->
        ask(state, approval)
    end
  end

  defp approval(state, _method, _params), do: state

  defp requirement(approval), do: {approval["approvalId"], approval["currentRequirementId"]}

  # A newer requirement on an open prompt: the answer goes to it, also the one full
  # access gives. The one it had answered, said again, stays answered.
  defp renewed(state, request_id, approval) do
    {:approval, open} = state.requests[request_id]
    kept = if requirement(open) == requirement(approval), do: [:ids, :submitted], else: [:ids]
    approval = Map.merge(approval, Map.take(open, kept))
    state = put_in(state.requests[request_id], {:approval, approval})
    if mode(state) == "full-access", do: accept_open(state), else: state
  end

  defp lost?(state, approval) do
    case asker(state, approval) do
      :ended -> true
      :live -> false
      :unknown -> state.turn == nil and not Children.live?(state.children)
    end
  end

  # The child behind a request (`Children.asker/2`), or :none for the turn's own.
  defp asker(_state, request) when not is_map_key(request, "subagentOrigin"), do: :none
  defp asker(_state, %{"subagentOrigin" => nil}), do: :none
  defp asker(state, %{"subagentOrigin" => origin}), do: Children.asker(state.children, origin)

  # The thread's access now: the running turn's as Muse took it, else the thread's own.
  defp mode(%{turn: %{runtime_mode: mode}}), do: mode

  defp mode(state) do
    thread = HalC2.StreamState.get(HalC2.Streams.state(state.thread_id), "thread")
    (thread[state.thread_id] || %{})["runtimeMode"]
  end

  defp ask(state, approval) do
    ids = if state.turn, do: state.turn.ids, else: state.last_ids
    native = "#{ids.run}:approval:#{approval["approvalId"]}"
    subject = approval["subject"] || %{}

    prompt =
      subject["command"] || subject["path"] || subject["host"] || subject["target"] ||
        approval["toolName"] || "Muse requests permission"

    {state, request_id} =
      under(flush(state), ids, &open_request(&1, native, request_kind(subject), prompt))

    request = {:approval, Map.put(approval, :ids, ids)}
    %{state | requests: Map.put(state.requests, request_id, request)}
  end

  # Runs `write`, which writes under the running turn's ids, under `ids`: a request can
  # outlive the turn it was asked in.
  defp under(%{turn: %{ids: ids}} = state, ids, write), do: write.(state)

  defp under(%{turn: turn} = state, ids, write) do
    case write.(%{state | turn: %{ids: ids}}) do
      {state, result} -> {%{state | turn: turn}, result}
      state -> %{state | turn: turn}
    end
  end

  # Prompts left open when the thread switches to full access: Muse's allowAll covers
  # what comes next, not what it already asked. Each settles with `approval/resolved`;
  # one Muse will not take the accept for stays the user's.
  defp accept_open(state) do
    for {id, {:approval, approval}} <- state.requests,
        not is_map_key(approval, :submitted),
        reduce: state do
      state ->
        with {:ok, state} <- decide(state, approval, "accept"),
             do: submitted(state, id, "accept"),
             else: ({:error, state} -> state)
    end
  end

  # Answers an approval for the user, who hears of it only when Muse refuses.
  defp decide(state, approval, decision) do
    with %{"choiceId" => choice} <- choices(approval)[decision],
         {:ok, _} <- command(state, "approval/decide", decision_params(approval, choice)) do
      {:ok, answered(state, requirement(approval))}
    else
      _ -> {:error, state}
    end
  end

  defp decision_params(approval, choice) do
    %{
      "approvalId" => approval["approvalId"],
      "requirementId" => approval["currentRequirementId"],
      "choiceId" => choice
    }
  end

  defp answered(state, approval),
    do: %{state | answered: Enum.take([approval | state.answered], @answered_kept)}

  # Settled after our answer (which it records), in Muse's own UI, or by the turn
  # ending (Muse's decision stands).
  defp settled(state, params) do
    state = if id = params["approvalId"], do: answered(state, id), else: state

    case open_id(state, params["approvalId"] || params["userInputId"]) do
      nil ->
        state

      request_id ->
        {{_kind, request}, requests} = Map.pop!(state.requests, request_id)

        decision =
          case {request[:submitted], params["decision"]} do
            {nil, d} when is_binary(d) -> decision(%{"decision" => d, "scope" => "once"})
            {submitted, _} -> submitted
          end

        status = if match?(%{"dismissed" => true}, decision), do: "cancelled", else: "resolved"

        under(
          %{state | requests: requests},
          request.ids,
          &resolve_request(&1, request_id, decision, status)
        )
    end
  end

  @doc false
  def request_kind(%{"kind" => "shell"}), do: "command"
  def request_kind(%{"kind" => "fileAccess", "access" => "read"}), do: "file-read"
  def request_kind(%{"kind" => "fileAccess"}), do: "file-change"
  def request_kind(_subject), do: "permission"

  @doc false
  # HAL-C2's decision for one of Muse's choices, or nil when it has none.
  def decision(%{"decision" => "approved"}), do: "accept"
  def decision(%{"decision" => "approvedForSession"}), do: "acceptForSession"

  def decision(%{"decision" => "approvedPolicyAmendment", "scope" => "session"}),
    do: "acceptForSession"

  def decision(%{"decision" => "approvedPolicyAmendment", "scope" => "localPersistent"}),
    do: "acceptAlways"

  def decision(%{"decision" => d}) when d in ["denied", "deniedPolicyAmendment"], do: "decline"
  def decision(%{"decision" => "abort"}), do: "cancel"
  def decision(_choice), do: nil

  @doc false
  # One native choice per decision, the narrowest scope first. Shell approvals offer
  # no `denied`, only `abort` ("Reject"), so declining falls back to it.
  def choices(approval) do
    rank = fn choice ->
      scope =
        case choice["scope"] do
          "once" -> 0
          "session" -> 2
          _ -> 4
        end

      scope + if(String.ends_with?(choice["decision"] || "", "PolicyAmendment"), do: 1, else: 0)
    end

    choices =
      (approval["availableChoices"] || [])
      |> Enum.filter(&decision/1)
      |> Enum.sort_by(rank)
      |> Enum.reduce(%{}, fn choice, acc -> Map.put_new(acc, decision(choice), choice) end)

    if choices["cancel"] && !choices["decline"],
      do: Map.put(choices, "decline", choices["cancel"]),
      else: choices
  end

  defp question(state, input) do
    native = "#{state.turn.ids.run}:question:#{input["userInputId"]}"

    questions =
      for question <- input["questions"] || [] do
        %{
          "id" => question["id"],
          "header" => non_empty(question["header"], "Question"),
          "question" => question["question"] || "",
          "options" =>
            for option <- question["options"] || [] do
              %{
                "label" => option["label"],
                "description" => non_empty(option["description"], option["label"])
              }
            end,
          "multiSelect" => get_in(question, ["selection", "mode"]) == "multiple"
        }
      end

    {state, request_id} = open_question(flush(state), native, questions)
    request = {:question, Map.put(input, :ids, state.turn.ids)}
    %{state | requests: Map.put(state.requests, request_id, request)}
  end

  # Muse cannot leave a question unanswered: a dismissed one tells it so, or why, and the
  # turn goes on.
  defp question_answers(questions, %{"dismissed" => true} = response) when is_list(questions),
    do:
      {:ok,
       for(
         %{"id" => id} <- questions,
         do: %{
           "questionId" => id,
           "freeText" => response["reason"] || "The user dismissed the question."
         }
       )}

  defp question_answers(questions, response), do: answers(questions, response["answers"])

  @doc false
  # The user's answers in Muse's shape: chosen labels, and anything else as free text.
  def answers(questions, answers) when is_list(questions) and is_map(answers) do
    Enum.reduce_while(questions, {:ok, []}, fn question, {:ok, acc} ->
      values =
        case answers[question["id"]] do
          value when is_binary(value) -> [value]
          values when is_list(values) -> values |> Enum.filter(&is_binary/1) |> Enum.uniq()
          _ -> []
        end

      labels = for %{"label" => label} <- question["options"] || [], do: label
      {selected, free} = Enum.split_with(values, &(&1 in labels))
      free = Enum.join(free, "\n")
      selection = question["selection"] || %{}
      single? = selection["mode"] != "multiple"

      cond do
        free == "" and selected == [] ->
          {:halt, {:error, "Muse needs an answer to every question."}}

        # Muse counts UTF-16 code units, as JavaScript does.
        HalC2.Acp.Auth.utf16_length(free) > @max_free_text ->
          {:halt, {:error, "Muse takes at most #{@max_free_text} characters of free text."}}

        (single? and length(selected) > 1) or
            (selected != [] and
               (length(selected) < (selection["minSelections"] || 0) or
                  length(selected) > (selection["maxSelections"] || length(selected)))) ->
          {:halt, {:error, "That is not a valid number of choices for this question."}}

        true ->
          answer =
            %{"questionId" => question["id"]}
            |> then(fn a ->
              cond do
                selected == [] -> a
                single? -> Map.put(a, "selectedLabel", hd(selected))
                true -> Map.put(a, "selectedLabels", selected)
              end
            end)
            |> then(fn a ->
              cond do
                free == "" -> a
                selected == [] -> Map.put(a, "freeText", free)
                true -> Map.put(a, "note", free)
              end
            end)

          {:cont, {:ok, acc ++ [answer]}}
      end
    end)
  end

  def answers(_questions, _answers), do: {:error, "Muse needs an answer to every question."}

  defp submitted(state, request_id, answer) do
    requests =
      Map.update!(state.requests, request_id, fn {kind, req} ->
        {kind, Map.put(req, :submitted, answer)}
      end)

    %{state | requests: requests}
  end

  # Cancels the open requests nobody waits on any more, those `gone?`.
  defp cancel_requests(state, gone?) do
    {gone, kept} = Map.split_with(state.requests, fn {_, {_, request}} -> gone?.(request) end)

    Enum.reduce(gone, %{state | requests: kept}, fn {request_id, {_, request}}, state ->
      state = if id = request["approvalId"], do: answered(state, id), else: state
      under(state, request.ids, &resolve_request(&1, request_id, nil, "cancelled"))
    end)
  end

  # --- end of turn -------------------------------------------------------------------

  defp end_turn(state, status, failure) do
    state = flush(state)

    state =
      if status in ["interrupted", "cancelled", "failed"],
        do: announce_unread(state, status),
        else: state

    left = left_joined(state)
    over = [state.native | Enum.reject(state.joined, &(&1 in left))]

    state =
      state
      |> turn_over(over, status)
      |> close_open_items(status)
      |> then(&cancel_requests(&1, fn request -> left_unasked?(&1, request, over, status) end))

    finish(state, status, failure)

    state = %{
      state
      | turn: nil,
        last_ids: state.turn.ids,
        usage_ids: if(state.started, do: state.turn.ids, else: state.usage_ids),
        items: %{},
        muse: %{},
        joined: MapSet.new(),
        compact: false
    }

    Enum.reduce(left, over(state, over), &wake(&2, &1, []))
  end

  # Whether nobody waits for a request once Muse's `turns` ended as `status`. What a
  # subagent or workflow that goes on asks still waits for its answer.
  defp left_unasked?(state, request, turns, status) do
    case asker(state, request) do
      :none -> true
      :unknown when status != "completed" -> request["turnId"] in turns
      _ -> lost?(%{state | turn: nil}, request)
    end
  end

  # The joined turns Muse is still at as the run ends, which go on in runs of their own:
  # none once the run was stopped, which stopped them too, or once the host is gone.
  defp left_joined(%{interrupted: true}), do: []
  defp left_joined(%{conn: nil}), do: []

  defp left_joined(state) do
    # The turn Muse compacts in says nothing but the compaction.
    said = for {_id, item} <- state.muse, item["kind"] != "compaction", do: item["turnId"]

    for id <- state.joined, id not in state.ended, not state.compact or id in said, do: id
  end

  defp steer_read(%{turn: %{unread_steers: [_ | _] = steers}} = state, id),
    do: %{state | turn: %{state.turn | unread_steers: List.keydelete(steers, id, 0)}}

  defp steer_read(state, _id), do: state

  # A turn stopped or failed before Muse took in the steers it queued drops them, and
  # the next turn never sees them (hal-c2#3340, hal-c2#3469): the thread quotes each and
  # asks for it again.
  defp announce_unread(%{turn: %{unread_steers: [_ | _] = steers} = turn} = state, status) do
    texts = for {_id, text} <- steers, do: text
    titles = {"Muse Code never read your steer", "Muse Code never read your steers"}
    ended = if status == "failed", do: "failed", else: "stopped"
    fields = UnreadSteers.notice(texts, titles, "The turn #{ended} before Muse Code read")
    native = "unread-steers:#{turn.ids.provider_turn}"

    state
    |> ensure_item(native, :notice, fields)
    |> finish_item(native, "completed", & &1)
    |> Map.update!(:turn, &Map.put(&1, :unread_steers, []))
  end

  defp announce_unread(state, _status), do: state

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp non_empty(value, fallback) when is_binary(value),
    do: if(String.trim(value) == "", do: fallback, else: value)

  defp non_empty(_value, fallback), do: fallback

  defp format(reason) when is_binary(reason), do: reason
  defp format(%{"ended" => true}), do: "Muse Code stopped"
  defp format(%{"message" => message}) when is_binary(message), do: message
  defp format(:closed), do: "Muse Code stopped"
  defp format(reason), do: ProviderEnding.words(reason)
end
