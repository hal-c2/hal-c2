defmodule HalC2.Pi.ThreadRuntime do
  @moduledoc """
  Runs one thread's turns on Pi's RPC mode (`pi --mode rpc`, `HalC2.Pi`) and writes
  them into the thread's log.

  One Pi process serves the thread while its access mode stays the same (HAL-C2's Pi
  extension reads the mode when Pi starts). The thread's native conversation is
  Pi's session file: a new process `switch_session`s to it, a rewind `fork`s it
  before the first dropped turn, and a forked thread starts from a copy made with
  `pi --fork`. A message is a `prompt` (HAL-C2's `$skill`s become Pi's `/skill:`
  commands, `/compact` is Pi's `compact`); Pi's events stream text, thinking,
  tools, retries and compactions into items, and `agent_settled` ends the turn
  with the session's entries (the turn's native ref, the conversation head) and
  its context usage. Extension dialogs are approvals (`confirm`) and questions
  (`select`, `input`, `editor`). Interrupt is `abort`.

  Work Pi starts by itself between turns (an extension waking it) is a "wake". A
  message sent while Pi is at that work takes it over: the work so far joins the
  message's turn, and the message goes in as a `followUp`, as does one Pi turns back
  for being busy.

  ## Wakes

  A wake (`state.wake`, `%{open, buffer, ids}`) is Pi's work by itself, from the
  `agent_start` no turn asked for to Pi's settle (`open` until then), kept as events
  (`buffer`, newest first) for a run to show. The runtime asks the thread for that run
  with a *delivery* (`deliver_wake/1`): a wake message whose id is its run's
  `turn.ids.message`. `ids` lists the deliveries still pending, sent or still trying,
  neither run nor refused; each could still bring a run for this wake.

  - A wake settled before its run came may never get one (the user can cancel it from
    the queue, which the runtime does not hear). Pi starting by itself again adds that
    work, less the old settle, to the same wake with a delivery of its own.
  - Pi exiting cuts an open wake short: an exit mark closes its part so far, and
    a new Pi's work after it is the next part.
  - A run of a pending delivery takes the wake's oldest part, up to the first mark (and
    ends failed there) or all of it (and follows Pi to its settle), and its id leaves
    `ids`. A run of any other delivery shows nothing.
  - A user turn takes over an open wake's part after the last mark (`take_wake/1`);
    what is before it waits for its runs.
  - A refusal (`{:wake_refused, id}`, at any time, a turn running or not) drops `id`.
  - A run stopped before it started drops its part unseen, and stops Pi if that part
    is Pi's work in progress.

  The invariant: a wake with work in `buffer` has a nonempty `ids` naming only its
  pending deliveries. Once its last delivery is refused, or stopped work is given up,
  its work shows in no turn: a settled wake goes, and one Pi is still at keeps
  `buffer: nil, ids: []` to swallow Pi's events until its settle. A run that leaves a
  part and no delivery asks for another (`left_wake/2`).
  """

  use GenServer, restart: :temporary

  require Logger

  import HalC2.Orchestration.TurnWriter

  alias HalC2.AgentSessions
  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderEnding
  alias HalC2.Subprocess.Durable
  alias HalC2.Orchestration
  alias HalC2.Orchestration.{AppliedModel, Entities, FileDiff, ToolImages, UnreadSteers}
  alias HalC2.Pi.{AsyncSubagents, ExtensionStatus}

  @state_version 14
  # Extension failures queued between turns: only the newest are kept, so an
  # extension failing on a timer while idle cannot grow state without bound.
  @queued_extension_errors 20
  @registry HalC2.Pi.Registry

  # How long a call to Pi waits on its answer; the session's stats, read as a turn
  # settles, wait less, so a slow Pi does not hold the turn's end.
  @call_ms 60_000
  @stats_ms 2_000
  # An extension may redraw its status many times a second (a spinner): what it sets within
  # this long of a write is written once, as it then stands.
  @status_ms 500
  # Pi does not bound its answer to a steer, so the runtime gives it this long and
  # then answers it held (`steer_timeout/2`): a little over the 30s Codex gives a
  # steer, so one Pi is merely slow to answer is not cut off sooner than another
  # provider's would be.
  @steer_answer_ms 33_000
  # How long a Stop waits for the steers Pi has not answered yet before it aborts
  # anyway (`stop_pi/1`): Pi answers a steer once its input handlers saw it, so a
  # working Pi is well inside it.
  @stop_wait_ms 1_000
  # How long a Stop waits on Pi's answer to `clear_queue` before it names the steers it
  # held back on their own (`:stop_unread_due`): Pi answers at once unless it is stuck.
  @stop_unread_ms 2_000
  # How long a turn may show no Pi activity at all before the runtime asks Pi
  # whether it is working (`turn_watchdog/2`): a prompt an extension command
  # handled without the agent never settles, and a Pi gone silent never does
  # either. Three failed checks in a row stop the session.
  @turn_watchdog_ms 4_000
  @turn_watchdog_failures 3
  # Idle checks in a row that settle a turn. A command of an extension's,
  # which Pi may handle without its agent, settles after two; anything else
  # only after about a minute, since Pi also reads idle while its extensions'
  # `input` and `before_agent_start` hooks (or a provider's auth refresh) run
  # before its agent starts, and a prompt template or `/skill:` expands into
  # an agent prompt that runs those hooks too.
  @turn_idle_command 2
  @turn_idle_message 15
  # The grace a stopped compaction gets to end on the abort before Pi is
  # restarted: `abort` does not stop a compaction, so a turn stopped while
  # Pi compacts would otherwise never end (`compact_restart/1`).
  @compact_restart_ms 2_000
  # The time Pi gets to end a turn the store could not record after its abort, before
  # it is stopped: Pi may go on with a turn it has shown output for, and TurnWatch
  # waits on that turn's end (`:abort_deadline`).
  @abort_deadline_ms 10_000

  @spec start_turn(String.t(), map) :: :ok | :provider_updating
  def start_turn(thread_id, turn),
    do: thread_id |> ensure() |> GenServer.call({:start_turn, turn}, 120_000)

  @spec interrupt(String.t(), String.t() | nil) :: :ok | :held | {:error, String.t()}
  def interrupt(thread_id, run_id) do
    case lookup(thread_id) do
      nil -> {:error, "no active Pi turn in this thread"}
      pid -> HalC2.RuntimeStop.call(pid, {:interrupt, run_id}, 15_000)
    end
  end

  @doc """
  A `prompt` with `streamingBehavior: "steer"`, built from `%{text, attachments}`
  like a turn's: Pi delivers it before the running turn's next model call, or
  starts a run if the turn settled meanwhile. Either way the turn ends at the
  `agent_settled` after Pi's answer to the steer, so new work it started is the turn's.
  Returns once Pi answered: its refusal is the error. A refusal that ends the turn
  returns once the turn is recorded (`settle/1`), so the wait covers Pi's answer and that.
  A steer Pi has not answered in its answer budget is answered `:held`: Pi still holds it,
  and may act on it, so the message is the turn's, but nobody heard it taken.

  The wait has no budget of its own. A refusal can be held behind steers sent
  after this one (`steered/3`), each with its own answer budget, and then
  behind the turn's settling, so no fixed caller timeout can outlast every
  staggered pair — one that expired would report a refused steer as taken.
  Every steer is eventually replied (answered, held on its answer timer,
  released with the held refusals, or answered as the turn ends), and a
  runtime that stops surfaces as this call's exit, which the caller must treat
  as a refusal. That is why Pi alone does not steer through `HalC2.RuntimeSteer`:
  its answer timer, not a call timeout, says when Pi is taken to hold a steer.

  The message (`:id`) of a steer Pi took and has yet to read is marked `steerWaiting`
  until it does.
  """
  @spec steer(String.t(), String.t(), map) :: :ok | :held | {:error, String.t()}
  def steer(thread_id, run_id, message) do
    case lookup(thread_id) do
      nil -> {:error, "no active Pi turn in this thread"}
      pid -> GenServer.call(pid, {:steer, run_id, message}, :infinity)
    end
  end

  defp steer_answer_ms, do: Application.get_env(:hal_c2, :pi_steer_answer_ms, @steer_answer_ms)
  defp stop_wait_ms, do: Application.get_env(:hal_c2, :pi_stop_wait_ms, @stop_wait_ms)

  defp turn_watchdog_ms,
    do: Application.get_env(:hal_c2, :pi_turn_watchdog_ms, @turn_watchdog_ms)

  defp compact_restart_ms,
    do: Application.get_env(:hal_c2, :pi_compact_restart_ms, @compact_restart_ms)

  defp abort_deadline_ms,
    do: Application.get_env(:hal_c2, :pi_abort_deadline_ms, @abort_deadline_ms)

  @spec respond(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def respond(thread_id, request_id, response) do
    case lookup(thread_id) do
      nil -> {:error, "No pending Pi extension request #{request_id}"}
      pid -> HalC2.RuntimeRespond.call(pid, request_id, response)
    end
  end

  @doc """
  Rewinds Pi's session: Pi forks it before the first dropped turn's user message,
  and the thread continues in the new session file.
  """
  @spec rollback(String.t(), map) :: {:ok, map} | {:error, String.t()}
  def rollback(thread_id, plan),
    do: thread_id |> ensure() |> GenServer.call({:rollback, plan}, 120_000)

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
    case DynamicSupervisor.start_child(HalC2.Plugins.sessions("pi"), {__MODULE__, thread_id}) do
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
       instance: nil,
       mode: nil,
       # Whether Pi was launched for a trusted project (`HalC2.Pi.launch/2`).
       trusted: nil,
       # Pi's session file, the thread's native conversation.
       session: nil,
       model: nil,
       thinking: nil,
       # The model and thinking Pi itself starts the session with: what choosing
       # "Pi default" again restores.
       baseline_model: nil,
       baseline_thinking: nil,
       restore_thinking: false,
       # A thinking level the user chose for the thread, kept across a model
       # change Pi would otherwise answer with the new model's own level.
       user_thinking: nil,
       # The thread title last sent to Pi as its session name.
       session_name: nil,
       context_window: nil,
       # The session's last entry when the turn started: `get_entries` since it.
       leaf: nil,
       skills: [],
       # The names of the session's extension commands (from `get_commands`;
       # `nil` while unknown): only these settle quickly (`idle_checks/2`).
       extension_commands: nil,
       turn: nil,
       # A `/compact` runs as a call rather than a prompt. One steered into a
       # running turn also holds its caller until the compaction answers.
       compact: nil,
       compact_steer: nil,
       # The task refs of compactions Pi is still finishing after their turn
       # ended (`abort` does not stop one): while any is out, its late
       # `compaction_start`/`compaction_end` events are dropped. Only the
       # task's own reply or `:DOWN` forgets a ref — a dropped
       # `compaction_end` cannot say which compaction ended, and a compaction
       # can end without one (it fails, or sends no events), where the reply
       # is the only end it gets. Pi sends `compaction_end` before answering,
       # so by the reply nothing is left to drop.
       abandoned_compacts: MapSet.new(),
       items: %{},
       buffer: %{},
       flush_timer: nil,
       interrupted: false,
       # A Stop waiting on the steers Pi has not answered yet (`stop_pi/1`).
       stop_waits: false,
       # The texts a Stop held back from Pi (steers held for a compaction), named in one
       # notice with what its `clear_queue` takes (`announce_stop_unread/2`).
       stop_unread: [],
       # Whether Pi has shown any work for this turn yet; until it does, the
       # turn watchdog asks whether it is working at all (`turn_watchdog/2`).
       turn_active: false,
       # Whether Pi is compacting right now, between its compaction events:
       # a stop then restarts Pi once the grace runs out (`compact_restart/2`).
       compacting: false,
       # Pi takes no prompt while it compacts (it rejects one, steers included):
       # the turn's prompt and steers sent meanwhile wait here, the steers as
       # `{caller, steer}`, until the compaction ends (`release_held/1`). The
       # prompt is `:unsent`, or `:rejected` when Pi turned it back (its turn's
       # watchdog already runs).
       prompt_held: false,
       held_steers: [],
       failure: nil,
       message: 0,
       compactions: 0,
       # Extension failures Pi reported while no turn was running, shown on the next
       # turn (`event/3`), and how many this turn has shown so far.
       extension_errors: [],
       ext_errors: 0,
       retry: nil,
       live_tokens: nil,
       # Open dialogs: request id -> {:confirm, ui id, key} | {:question, ui id, native}.
       requests: %{},
       # When Pi stops waiting for those it gave a time limit: request id -> Unix ms.
       expiries: %{},
       # Confirmations the user allowed for the session (`grant_key/2`).
       allowed: MapSet.new(),
       # Steers Pi has not answered yet (`Connection.request/5`), labelled
       # `{caller, timer}` (`steer_timeout/2`), and whether Pi settled while one was out
       # and nothing it took has started since.
       steers: :gen_server.reqids_new(),
       settled: false,
       # A stopped turn's steers Pi had not answered as the turn ended, and steers
       # whose answer timed out (`steer_timeout/2`), labelled `{run, text, sent}`,
       # until Pi answers each or the session closes; the labels of those an earlier
       # MC sent (`restart_late/1`); the texts of those Pi took since, until the
       # clear sent for them answers; the one Pi took idle, whose run it starts next
       # (`{run, text}`); and what each such stopped run's notice needs
       # (`late_steered/3`).
       late_steers: :gen_server.reqids_new(),
       restart_late: [],
       late_taken: [],
       late_run: nil,
       stopped: %{},
       # Callers of steers Pi refused while that settle waits on other steers, or left
       # unanswered as it exited, with their answers: they hear once the turn ends, or
       # runs on (`steered/3`).
       refused: [],
       # Pi at work by itself between turns: `%{open, buffer, ids}` (see Wakes above).
       wake: nil,
       # The last run this runtime took on, so background wakes keep its origin.
       last_run_id: nil,
       # The statuses Pi's extensions set since the last write of them, oldest first, and
       # whether a write is due (`@status_ms`): `ExtensionStatus`.
       statuses: [],
       status_due: false,
       # The background runs Pi's subagents have (`AsyncSubagents`): those a turn launched
       # and that have not ended, by id, as `%{ids, native, members}` (the turn's ids, its
       # tool call, and each member shown, by id); and the runs of the latest snapshot.
       async_runs: %{},
       async_latest: %{}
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
             dialect: :pi,
             log: snapshot.state.thread_id,
             program: "pi",
             stderr_tail: true
           ),
         {:ok, restored} <- code_change(nil, snapshot.state, nil) do
      # A stop of a turn the store failed keeps its deadline across the move.
      if restored.interrupted and unrecorded?(restored), do: abort_later(restored.turn)

      # The steers a waiting Stop waited on went with the old MC: it goes out now.
      restored = stop_pi(%{restart_late(restored) | conn: conn})

      state = Durable.restored(restored, :conn, conn, snapshot)
      for {request_id, at} <- state.expiries, do: expire_at(request_id, at)
      # The timer a due status waited on went with the old MC.
      if state.status_due, do: send(self(), :extension_statuses)
      {:reply, :ok, resend_stop(state)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  # The run of a wake: nothing is sent to Pi. The part of the wake it takes (Wakes,
  # above) is replayed into it, and it follows Pi to its settle.
  def handle_call({:start_turn, %{wake: true} = turn}, _from, state) do
    prev_last_run = Map.get(state, :last_run_id)
    {part, left} = wake_part(state.wake, turn.ids.message)
    state = %{begin_turn(state, turn) | wake: nil, turn_active: true}

    case started(state) do
      :ok ->
        {:reply, :ok, state |> replay_wake(part) |> left_wake(left)}

      # The run ended before it started: its part shows in no turn, and Pi stops it
      # if it is still at it.
      :ended when part != nil and part.open ->
        if state.conn, do: Connection.notify(state.conn, "abort", %{})

        {:reply, :ok,
         %{
           state
           | turn: nil,
             last_run_id: prev_last_run,
             wake: %{open: true, buffer: nil, ids: []}
         }}

      :ended ->
        {:reply, :ok, left_wake(%{state | turn: nil, last_run_id: prev_last_run}, left)}
    end
  end

  # A turn that needs a new Pi while an update replaces it is not taken; the caller waits
  # and sends it again (`HalC2.ProviderUpdates.running?/1`).
  def handle_call({:start_turn, turn}, from, state) do
    if HalC2.ProviderUpdates.running?("pi") and
         not keeps_pi?(state, turn, Entities.instance(turn.ids)),
       do: {:reply, :provider_updating, state},
       else: handle_call({:take_turn, turn}, from, state)
  end

  def handle_call({:take_turn, turn}, _from, state) do
    conn = state.conn
    prev_last_run = Map.get(state, :last_run_id)
    state = begin_turn(state, turn)
    turn = state.turn

    with {:ok, state} <- ensure_session(state, turn),
         {state, turn} = HalC2.Orchestration.Handoff.fresh_start(state, turn),
         {:ok, state} <- select_model(state, turn.model),
         {:ok, state} <- select_thinking(state, option(turn, "thinking")) do
      state = AppliedModel.record(state, state.model)
      # A run that ended while the session opened never reaches Pi.
      case started(state) do
        :ok ->
          {state, took} = take_wake(state)

          # A new process ended the wake the turn took over: the message is Pi's next.
          turn =
            if took and state.conn == conn, do: Map.put(turn, :follow_up, :sent), else: turn

          state = %{state | turn: turn}

          {:reply, :ok,
           state |> sync_session_name() |> send_prompt(turn) |> show_extension_errors()}

        :ended ->
          {:reply, :ok, %{state | turn: nil, last_run_id: prev_last_run}}
      end
    else
      {:error, reason, state} ->
        # What Pi printed is the user's to read, in the failure, and never the log's.
        logged = reason |> ProviderEnding.unprinted() |> inspect() |> HalC2.Acp.Stderr.redact()
        Logger.warning("pi turn failed to start: #{logged}")

        why =
          if HalC2.Subprocess.Priority.not_started?(reason),
            do: HalC2.Subprocess.Priority.binary_hint("Pi"),
            else: format(reason)

        finish(state, "failed", "Pi could not start: #{why}")
        # A Pi that could not finish setting up its session is not left running.
        {:reply, :ok, stop_session(%{state | turn: nil, last_run_id: prev_last_run})}
    end
  end

  # IdleSessions' release: a runtime that took a turn since the thread looked idle keeps it.
  # It leaves the registry before it answers: the registry drops a dead runtime's key
  # only when it gets to its exit, so a lookup right after the release would find a pid
  # that is gone. `terminate/2` runs after that, with the key free: a turn may start a
  # new runtime meanwhile, so for a moment two run for the thread, and nothing in
  # `terminate/2` may count on having the thread to itself. Pi at work by itself (an
  # open wake, or streaming or compacting between turns) keeps it too; a settled wake
  # whose run never came does not, and a run that comes after all shows nothing. Pi is
  # asked: it may compact unannounced (its start reaches the runtime only with the
  # next prompt), and a compaction the release stopped would take the next turn's
  # held prompt with it, and the history that prompt hands over would lose the wait
  # that keeps it unconfirmed. A check Pi does not answer falls back on what the
  # runtime knows: a compaction it saw start keeps Pi, and otherwise Pi goes, so a
  # hung or dead Pi is still let go. An unannounced compaction whose check fails is
  # released all the same.
  def handle_call(:release, _from, %{turn: nil, wake: wake} = state)
      when wake == nil or not wake.open do
    if release_kept?(state) do
      {:reply, :busy, state}
    else
      # While the thread is still this runtime's: a new one's statuses are not its to drop.
      state = for_good(state, &drop_statuses/1)
      Registry.unregister(@registry, state.thread_id)
      {:stop, {:shutdown, :released}, :ok, state}
    end
  end

  def handle_call(:release, _from, state), do: {:reply, :busy, state}

  # Pinned to a run, the interrupt stops only that run's turn: a different
  # turn that began since the caller read the run is not the caller's to stop.
  def handle_call({:interrupt, run_id}, _from, %{turn: %{ids: %{run: other}}} = state)
      when is_binary(run_id) and run_id != other,
      do: {:reply, {:error, "no running turn"}, state}

  def handle_call({:interrupt, _run_id}, from, state), do: handle_call(:interrupt, from, state)

  # A turn whose prompt still waits on a compaction has not reached Pi: it
  # ends here, and its prompt is never sent.
  def handle_call(:interrupt, _from, %{turn: turn, prompt_held: held} = state)
      when turn != nil and held != false do
    state = announce_unread(%{state | interrupted: true}, held_texts(state))
    {:reply, :ok, end_turn(state, "interrupted", nil)}
  end

  def handle_call(:interrupt, _from, %{turn: turn} = state) when turn != nil do
    # Steers still waiting on a compaction stay in the stopped turn, unsent, and are
    # named with what the clear takes.
    held = held_texts(state)
    state = answer_held_steers(state, :ok)
    state = stop_pi(%{state | stop_waits: true, stop_unread: state.stop_unread ++ held})

    if state.stop_waits,
      do: Process.send_after(self(), {:stop_deadline, turn.ids.run}, stop_wait_ms())

    # `abort` does not stop a compaction: a turn that IS the compaction, one
    # Pi is compacting through, or one waiting behind an abandoned compaction
    # only ends once it ends. Give it the grace to stop, then restart Pi
    # (`handle_info` for `:compact_restart`).
    if compaction_out?(state) do
      Process.send_after(self(), {:compact_restart, turn.ids.run}, compact_restart_ms())
    end

    if unrecorded?(state), do: abort_later(turn)
    {:reply, :ok, %{cancel_requests(state) | interrupted: true}}
  end

  def handle_call(:interrupt, _from, state), do: {:reply, {:error, "no running turn"}, state}

  # A `/compact` turn is not a prompt Pi can steer.
  # Its caller hears once Pi answered (`steered/3`).
  def handle_call({:steer, run_id, steer}, from, %{turn: turn, compact: nil} = state)
      when turn != nil and not state.interrupted and turn.ids.run == run_id do
    case compact_command(steer.text) do
      {:ok, params} ->
        # Steering with `/compact` compacts instead of prompting: it is not sent
        # to the model as a message. It runs as a task like a turn-level
        # `/compact`, so a long compaction neither blocks this runtime (Pi's
        # events, respond and interrupt keep moving) nor hits the call budget;
        # the caller hears when the task answers (`handle_info` for `compact`).
        conn = state.conn
        task = Task.async(fn -> Connection.call(conn, "compact", params, :infinity) end)
        {:noreply, %{state | compact: task.ref, compact_steer: from}}

      :error when state.compacting ->
        {:noreply, %{state | held_steers: state.held_steers ++ [{from, steer}]}}

      :error ->
        {:noreply, send_steer(state, from, steer)}
    end
  end

  def handle_call({:steer, _run_id, _message}, _from, state),
    do: {:reply, {:error, "Pi cannot be steered now"}, state}

  def handle_call({:rollback, _plan}, _from, %{turn: turn} = state) when turn != nil,
    do: {:reply, {:error, "Interrupt the current turn before rewinding."}, state}

  def handle_call({:rollback, _plan}, _from, %{wake: %{open: true}} = state),
    do:
      {:reply,
       {:error,
        "Pi is still working on its own. Wait for it to finish, or stop it, before rewinding."},
       state}

  def handle_call({:rollback, plan}, _from, state) do
    entry = plan.first_dropped

    session = %{
      instance: plan.instance,
      runtime_mode: state.mode || "approval-required",
      cwd: plan.cwd,
      project_id: plan[:project_id],
      native_thread_id: plan.native_thread_id,
      thread_id: plan.thread_id
    }

    with true <- is_binary(entry) || {:error, "Pi has no native turn to rewind to.", state},
         {:ok, state} <- open(state, session, false),
         {:ok, forked} <- call(state, "fork", %{"entryId" => entry}),
         :ok <-
           if(is_map(forked) and forked["cancelled"] == true,
             do: {:error, "A Pi extension cancelled the session fork"},
             else: :ok
           ),
         {:ok, pi} <- call(state, "get_state", %{}),
         {:ok, entries} <- call(state, "get_entries", %{}) do
      file = pi["sessionFile"]
      head = entries["leafId"]
      # A settled wake's work is the discarded conversation's: its run shows none of it.
      state = %{state | session: file, leaf: head, wake: nil}

      {:reply,
       {:ok,
        %{
          "nativeThreadRef" => Entities.provider_ref(file, plan.driver),
          "nativeConversationHeadRef" => head && Entities.provider_ref(head, plan.driver)
        }}, state}
    else
      {:error, reason, state} -> {:reply, {:error, format(reason)}, state}
      {:error, reason} -> {:reply, {:error, format(reason)}, state}
    end
  end

  def handle_call({:respond, request_id, response}, _from, state) do
    case Map.pop(state.requests, request_id) do
      {nil, _} ->
        {:reply, {:error, "No pending Pi extension request #{request_id}"}, state}

      {{:confirm, ui_id, key}, requests} ->
        decision = response["decision"] || "decline"

        reply =
          case decision do
            d when d in ["accept", "acceptForSession", "acceptAlways"] -> %{"confirmed" => true}
            "decline" -> %{"confirmed" => false}
            _ -> %{"cancelled" => true}
          end

        with :ok <- deliver_ui(state, ui_id, reply) do
          allowed =
            if key != nil and decision in ["acceptForSession", "acceptAlways"],
              do: MapSet.put(state.allowed, key),
              else: state.allowed

          state = forget_expiry(%{state | requests: requests, allowed: allowed}, request_id)
          {:reply, :ok, resolve_request(state, request_id, decision)}
        else
          error -> {:reply, error, state}
        end

      {{:question, ui_id, native}, requests} ->
        value = if is_map(response["answers"]), do: answer(response["answers"][native])

        {reply, status} =
          if response["dismissed"] || value == nil,
            do: {%{"cancelled" => true}, "cancelled"},
            else: {%{"value" => value}, "resolved"}

        with :ok <- deliver_ui(state, ui_id, reply) do
          state = forget_expiry(%{state | requests: requests}, request_id)
          {:reply, :ok, resolve_request(state, request_id, response, status)}
        else
          error -> {:reply, error, state}
        end
    end
  end

  @impl true
  def handle_info({:json_rpc, _conn, {:checkpoint, checkpoint}}, state),
    do: {:noreply, Durable.checkpoint(checkpoint, __MODULE__, state, &flush(&1, :timer))}

  def handle_info(:durable_save, state),
    do: {:noreply, Durable.save_due(state, &flush(&1, :timer))}

  # A `/compact` an earlier MC sent came back: its task went with that MC.
  def handle_info({:json_rpc, _conn, {:response_after_restart, "compact", reply}}, state) do
    if state.compact, do: send(self(), {state.compact, reply})
    {:noreply, state}
  end

  # A steer an earlier MC sent: Pi's answer is a late one's (`restart_late/1`).
  def handle_info(
        {:json_rpc, _conn, {:response_after_restart, {"prompt", {:steer, label}}, reply}},
        state
      ) do
    if label in state.restart_late do
      state = %{state | restart_late: List.delete(state.restart_late, label)}
      {:noreply, late_steered(state, {:reply, reply}, label)}
    else
      {:noreply, state}
    end
  end

  # A clear an earlier MC sent answers as one sent now would.
  def handle_info(
        {:json_rpc, conn, {:response_after_restart, {"clear_queue", tag}, reply}},
        state
      ),
      do: handle_info({:json_rpc, conn, {:reply, tag, reply}}, state)

  def handle_info({:json_rpc, _conn, {:response_after_restart, _method, _reply}}, state),
    do: {:noreply, state}

  @impl true
  # What a Stop's `clear_queue` took out of Pi's queue, which Pi now never reads.
  # An older Pi answers an error and keeps its queue.
  def handle_info({:json_rpc, conn, {:reply, {:clear_queue, run}, reply}}, %{conn: conn} = state) do
    case {state.turn, reply} do
      {%{ids: %{run: ^run}}, {:ok, %{} = queue}} ->
        {:noreply, announce_stop_unread(state, cleared(queue))}

      {%{ids: %{run: ^run}}, _} ->
        {:noreply, announce_stop_unread(state, [])}

      _ ->
        {:noreply, state}
    end
  end

  # What a clear sent for a stopped turn's late steers took (`late_steered/3`).
  def handle_info({:json_rpc, conn, {:reply, :clear_late, reply}}, %{conn: conn} = state) do
    queue =
      case reply do
        {:ok, %{} = queue} -> queue
        _ -> %{}
      end

    {:noreply, cleared_late(state, queue)}
  end

  # Pi went on without an answer to a dialog with a time limit, and says nothing of it.
  def handle_info({:dialog_expired, request_id, at}, state) do
    case state.expiries do
      %{^request_id => ^at} when is_map_key(state.requests, request_id) ->
        state = %{state | requests: Map.delete(state.requests, request_id)}

        {:noreply,
         state |> forget_expiry(request_id) |> resolve_request(request_id, nil, "expired")}

      _ ->
        {:noreply, state}
    end
  end

  # A `clear_queue` Pi has not answered in time: what the Stop held back is named
  # without it.
  def handle_info({:stop_unread_due, run}, %{turn: %{ids: %{run: run}}} = state),
    do: {:noreply, announce_stop_unread(state, [])}

  def handle_info({:stop_unread_due, _run}, state), do: {:noreply, state}

  # A Stop's wait for the steers out ran out (`stop_pi/1`): it goes out now.
  def handle_info({:stop_deadline, run}, %{turn: %{ids: %{run: run}}, stop_waits: true} = state)
      when state.conn != nil,
      do: {:noreply, send_stop(state, run)}

  def handle_info({:stop_deadline, _run}, state), do: {:noreply, state}

  # The live session's, whether or not a turn runs: a status starts no work.
  def handle_info(
        {:json_rpc, conn,
         {:notification, "extension_ui_request", %{"method" => "setStatus"} = event}},
        %{conn: conn} = state
      ) do
    case ExtensionStatus.read(event) do
      :ignore -> {:noreply, state}
      change -> {:noreply, set_status(state, change)}
    end
  end

  def handle_info(:extension_statuses, state) do
    due = state.statuses
    {:noreply, write_statuses(%{state | statuses: [], status_due: false}, due)}
  end

  # Neither does a widget: it only says how the background runs of Pi's subagents go. Any
  # other dresses Pi's own terminal.
  def handle_info(
        {:json_rpc, conn,
         {:notification, "extension_ui_request", %{"method" => "setWidget"} = event}},
        %{conn: conn} = state
      ) do
    case AsyncSubagents.snapshot(event) do
      nil -> {:noreply, state}
      runs -> {:noreply, async_snapshot(state, runs)}
    end
  end

  def handle_info({:json_rpc, conn, {:notification, type, event}}, %{conn: conn} = state) do
    event = if type == "extension_ui_request", do: put_expiry(event), else: event

    cond do
      # A compaction abandoned when its turn ended: Pi finishes it anyway,
      # and its events land in whatever turn runs then (or between turns).
      # They are that stopped turn's, so they are dropped while its task is
      # still out; only its reply or `:DOWN` forgets it (`forget_abandoned/2`).
      MapSet.size(state.abandoned_compacts) > 0 and
          type in ["compaction_start", "compaction_end"] ->
        {:noreply, state}

      state.turn ->
        # Anything but the prompt's own acknowledgement is Pi at work on the
        # turn; the watchdog only watches a turn that has shown none.
        state = if type == "response", do: state, else: %{state | turn_active: true}
        state = event(type, event, state)
        {:noreply, if(type == "compaction_end", do: release_held(state), else: state)}

      # A compaction between turns (an extension's, or Pi's own after a turn
      # settled) shows in no turn, but the next prompt waits for it.
      type in ["compaction_start", "compaction_end"] ->
        {:noreply, %{state | compacting: type == "compaction_start"}}

      # An extension that fails between turns is shown on the next turn.
      type == "extension_error" ->
        queued = Enum.take(state.extension_errors ++ [event], -@queued_extension_errors)
        {:noreply, %{state | extension_errors: queued}}

      # The run of a late steer Pi took idle (`late_steered/3`).
      type == "agent_start" and state.late_run != nil ->
        {:noreply, stop_late_run(state)}

      state.wake != nil ->
        {:noreply, buffer_wake(state, type, event)}

      type == "agent_start" ->
        {:noreply, wake(state, type, event)}

      true ->
        {:noreply, state}
    end
  end

  # The thread would not run delivery `id` (Wakes, above), whether a turn runs or not.
  # Once none is left that could show the wake, its work shows in no turn. A refusal of
  # a delivery no wake waits on is nobody's.
  def handle_info({:wake_refused, id}, %{wake: %{ids: ids} = wake} = state) do
    cond do
      id not in ids ->
        {:noreply, state}

      ids == [id] ->
        {:noreply, %{state | wake: if(wake.open, do: %{wake | buffer: nil, ids: []})}}

      true ->
        {:noreply, %{state | wake: %{wake | ids: List.delete(ids, id)}}}
    end
  end

  def handle_info({:wake_refused, _id}, state), do: {:noreply, state}

  # A `/compact` came back. One steered into a running turn only answers its
  # caller; the turn runs on and settles as it would have (a settle Pi sent
  # meanwhile is owed, in `settled`). A turn-level one is the turn, so it settles.
  def handle_info({ref, result}, %{compact: ref} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | compact: nil}

    case state.compact_steer do
      nil ->
        state =
          case result do
            {:error, reason} when not state.interrupted ->
              %{state | failure: compact_failure(reason)}

            _ ->
              state
          end

        {:noreply, settle(state)}

      from ->
        case result do
          {:ok, _} -> GenServer.reply(from, :ok)
          {:error, reason} -> GenServer.reply(from, {:error, compact_failure(reason)})
          _ -> GenServer.reply(from, {:error, "Pi compact failed."})
        end

        {:noreply, settle_held(%{state | compact_steer: nil})}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{compact: ref} = state) do
    # The compaction task went away without its result (its result is flushed
    # in the clause above): treat as a failed compact so no caller waits.
    send(self(), {ref, {:error, "Pi compact failed."}})
    {:noreply, state}
  end

  def handle_info({:EXIT, conn, reason}, %{conn: conn} = state) do
    # With a turn open, `end_turn/3` already answered every outstanding steer;
    # without one there should be none, but answer any left rather than drop them.
    # The MC ending Pi on the way down leaves the run for the next boot's recovery
    # (`HalC2.Orchestration.Recovery.stopping?/0`).
    stopped? = state.turn != nil and state.interrupted

    if not stopped?,
      do:
        ProviderEnding.log(
          "pi",
          state.thread_id,
          state.turn != nil,
          ProviderEnding.unprinted(reason)
        )

    failure = ProviderEnding.exited("Pi", reason) || "Pi process exited unexpectedly."
    session_ended(state, :failed)

    state =
      if state.turn && not HalC2.Orchestration.Recovery.stopping?(),
        do: end_turn(state, "failed", if(stopped?, do: "Pi process was stopped.", else: failure)),
        else: %{state | steers: unanswered(state.steers, "failed")}

    if state.compact_steer, do: GenServer.reply(state.compact_steer, {:error, "Pi exited"})
    state = left_session(state)

    {:noreply,
     %{
       forget_late(state)
       | conn: nil,
         wake: exited_wake(state.wake, failure),
         compact: nil,
         compact_steer: nil,
         abandoned_compacts: MapSet.new(),
         compacting: false
     }}
  end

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

  def handle_info(:flush, state),
    do: {:noreply, Durable.flushed(state, flush(%{state | flush_timer: nil}, :timer))}

  def handle_info({:steer_timeout, from}, state),
    do: {:noreply, state |> steer_timeout(from) |> stop_pi()}

  # A turn that has shown no work since its prompt: ask Pi whether it is
  # working. Idle checks in a row (`idle_checks/1`; at least two, so work Pi
  # sent while a check was out is read in between and counts as activity)
  # mean an extension handled the prompt without the agent, so the turn
  # settles; busy means work is on its way, so ask again later; three checks
  # Pi does not answer stop the session and fail it.
  def handle_info({:turn_watchdog, run, failures, idle}, state) when is_boolean(idle),
    do: handle_info({:turn_watchdog, run, failures, if(idle, do: 1, else: 0)}, state)

  def handle_info({:turn_watchdog, run, failures, idle}, state) do
    if state.turn && state.turn.ids.run == run && !state.turn_active && state.conn do
      {:noreply, turn_watchdog(state, run, failures, idle)}
    else
      {:noreply, state}
    end
  end

  # The grace after a stop while Pi compacted: if the stopped turn is still
  # open behind a compaction (Pi's abort does not stop one), end it and
  # restart Pi, so the thread takes its next message on a fresh process. A
  # turn that ended in the grace leaves Pi alone, and an abandoned
  # compaction with it, to finish in the background.
  def handle_info({:compact_restart, run}, state) do
    if state.turn && state.turn.ids.run == run && state.conn && compaction_out?(state),
      do: {:noreply, state |> end_turn("interrupted", nil) |> stop_session()},
      else: {:noreply, state}
  end

  # A turn the store could not record that Pi has not ended in time after its abort
  # ends here, with Pi, so the next turn starts on a fresh process.
  def handle_info({:abort_deadline, run}, %{turn: %{ids: %{run: run}}} = state)
      when state.interrupted,
      do: {:noreply, state |> end_turn("interrupted", nil) |> stop_session()}

  def handle_info(message, state) do
    state = forget_abandoned(state, message)

    case :gen_server.check_response(message, state.steers, true) do
      {reply, {from, timer, steer}, steers} ->
        Process.cancel_timer(timer)
        late? = stop_out?(state)

        {:noreply,
         %{state | steers: steers}
         |> steered_images(reply, steer)
         |> steer_waits(reply, steer)
         |> steered(from, reply, steer)
         |> clear_late(late?, reply)
         |> stop_pi()}

      _ ->
        {:noreply, late_steer(state, message)}
    end
  end

  # An abandoned compaction's task answered, or died without answering: Pi
  # sends `compaction_end` before it answers the call and the Connection
  # delivers that notification before the task can forward the reply, so by
  # now its events have been dropped and nothing of it is still out. This is
  # also the only end a compaction that fails (or sends no events) ever gets.
  # A prompt Pi rejected while it finished one waits on that answer too.
  defp forget_abandoned(state, {ref, _result}) when is_reference(ref) do
    if MapSet.member?(state.abandoned_compacts, ref) do
      Process.demonitor(ref, [:flush])
      release_held(%{state | abandoned_compacts: MapSet.delete(state.abandoned_compacts, ref)})
    else
      state
    end
  end

  defp forget_abandoned(state, {:DOWN, ref, :process, _pid, _reason}) do
    if MapSet.member?(state.abandoned_compacts, ref),
      do:
        release_held(%{state | abandoned_compacts: MapSet.delete(state.abandoned_compacts, ref)}),
      else: state
  end

  defp forget_abandoned(state, _message), do: state

  defp turn_watchdog(state, run, failures, idle) do
    case pi_working(state) do
      {:ok, true} ->
        Process.send_after(self(), {:turn_watchdog, run, 0, 0}, turn_watchdog_ms())
        state

      {:ok, false} ->
        if idle + 1 >= idle_checks(state.turn, state.extension_commands) do
          settle(state)
        else
          Process.send_after(self(), {:turn_watchdog, run, 0, idle + 1}, turn_watchdog_ms())
          state
        end

      :error when failures + 1 >= @turn_watchdog_failures ->
        state |> end_turn("failed", "Pi stopped answering.") |> stop_session()

      :error ->
        Process.send_after(self(), {:turn_watchdog, run, failures + 1, 0}, turn_watchdog_ms())
        state
    end
  end

  defp idle_checks(%{text: "/" <> command}, extension_commands)
       when is_list(extension_commands) do
    [name | _] = String.split(command, [" ", "\n"], parts: 2)
    if name in extension_commands, do: @turn_idle_command, else: @turn_idle_message
  end

  defp idle_checks(_turn, _extension_commands), do: @turn_idle_message

  # Whether Pi is busy right now: streaming or compacting by its own
  # account, or finishing a compaction this runtime knows is still out. Pi
  # reports `isStreaming: false` while a prompt waits behind a compaction,
  # so that is work the turn queues behind, not idleness. A check Pi does
  # not answer (an error, a timeout, a dead connection) is a failed check.
  defp pi_working(state) do
    case Connection.call(state.conn, "get_state", %{}, @stats_ms) do
      {:ok, pi} when is_map(pi) ->
        {:ok, pi["isStreaming"] == true or pi["isCompacting"] == true or compaction_out?(state)}

      {:ok, _} ->
        {:ok, compaction_out?(state)}

      _ ->
        :error
    end
  catch
    :exit, _ -> :error
  end

  defp release_kept?(%{conn: nil}), do: false

  defp release_kept?(state) do
    case pi_working(state) do
      {:ok, working} -> working
      :error -> compaction_out?(state)
    end
  end

  # Whether a compaction is still running in Pi as far as this runtime
  # knows: a `/compact` task out (the turn's or a steer's), one Pi started
  # in this turn and has not ended, or one a stopped turn abandoned.
  defp compaction_out?(state),
    do: state.compact != nil or state.compacting or MapSet.size(state.abandoned_compacts) > 0

  defp unrecorded?(%{turn: %{ids: %{run: run}}} = state),
    do: match?(%{unrecorded: %{run: ^run}}, state)

  defp unrecorded?(_state), do: false

  defp abort_later(turn),
    do: Process.send_after(self(), {:abort_deadline, turn.ids.run}, abort_deadline_ms())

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

  @impl true
  def terminate(reason, state) do
    Durable.leaving(state, &flush(&1, :timer))
    if state.conn, do: Connection.stop(state.conn)
    # A released runtime dropped its statuses before it let the thread go (`:release`).
    left = if reason == {:shutdown, :released}, do: &end_async/1, else: &left_session/1
    if state.conn, do: for_good(state, left)
    :ok
  end

  # The thread's stream can be gone already; a new Pi drops the statuses as it starts.
  defp for_good(state, left) do
    left.(state)
  catch
    :exit, _ -> state
  end

  @impl true
  def code_change(_old, state, _extra), do: {:ok, migrate(state)}

  # Every older state shape migrates forward here.
  # A field an older release can ignore is added at the same version, so going back to
  # that release still works.
  defp migrate(%{v: @state_version} = state) do
    state =
      state
      |> Map.put_new(:stop_waits, false)
      |> Map.put_new(:stop_unread, [])
      |> Map.put_new(:late_steers, :gen_server.reqids_new())
      |> Map.put_new(:late_taken, [])
      |> Map.put_new(:stopped, %{})
      |> Map.put_new(:restart_late, [])
      |> Map.put_new(:late_run, nil)
      |> Map.put_new(:expiries, %{})
      |> Map.put_new(:statuses, [])
      |> Map.put_new(:status_due, false)
      |> Map.put_new(:async_runs, %{})
      |> Map.put_new(:async_latest, %{})

    if Map.has_key?(state, :last_run_id) do
      state
    else
      run_id =
        case Map.get(state, :turn) do
          %{ids: %{run: id}} -> id
          _ -> nil
        end

      Map.put(state, :last_run_id, run_id)
    end
  end

  defp migrate(%{v: 11} = state), do: state |> Map.merge(%{v: 12, wake: nil}) |> migrate()
  # A wake's deliveries were refs, which name nothing once the runtime is gone.
  defp migrate(%{v: 12} = state), do: state |> Map.merge(%{v: 13, wake: nil}) |> migrate()
  # A Pi launched before workspace trust was launched trusted.
  defp migrate(%{v: 13} = state), do: state |> Map.merge(%{v: 14, trusted: true}) |> migrate()

  # Steers out at the upgrade are labelled with no steer: one Pi rejects is not resent.
  defp migrate(%{v: 10} = state) do
    steers =
      for {request, {from, timer}} <- :gen_server.reqids_to_list(state.steers),
          reduce: :gen_server.reqids_new(),
          do: (steers -> :gen_server.reqids_add(request, {from, timer, nil}, steers))

    state
    |> Map.merge(%{v: 11, steers: steers, prompt_held: false, held_steers: []})
    |> migrate()
  end

  defp migrate(%{v: 1} = state),
    do: state |> Map.merge(%{v: 2, steers: :gen_server.reqids_new(), settled: false}) |> migrate()

  defp migrate(%{v: 9} = state),
    do: state |> Map.merge(%{v: 10, extension_commands: nil}) |> migrate()

  defp migrate(%{v: 8} = state),
    do: state |> Map.merge(%{v: 9, compacting: false}) |> migrate()

  defp migrate(%{v: 7} = state),
    do: state |> Map.merge(%{v: 8, turn_active: false}) |> migrate()

  # A count of abandoned compactions becomes the set of their task refs; a
  # restored state's tasks went with the runtime that held them, so it starts empty.
  defp migrate(%{v: 6} = state),
    do: state |> Map.merge(%{v: 7, abandoned_compacts: MapSet.new()}) |> migrate()

  defp migrate(%{v: 5} = state),
    do: state |> Map.merge(%{v: 6, abandoned_compacts: 0}) |> migrate()

  defp migrate(%{v: 4} = state),
    do: state |> Map.merge(%{v: 5, compact_steer: nil}) |> migrate()

  defp migrate(%{v: 3} = state) do
    state
    |> Map.merge(%{
      v: 4,
      baseline_model: nil,
      baseline_thinking: nil,
      restore_thinking: false,
      user_thinking: nil,
      session_name: nil,
      extension_errors: [],
      ext_errors: 0
    })
    |> migrate()
  end

  # Steers out at the upgrade get their answer budget from now.
  defp migrate(%{v: 2} = state) do
    steers =
      for {request, from} <- :gen_server.reqids_to_list(state.steers),
          reduce: :gen_server.reqids_new() do
        steers ->
          timer = Process.send_after(self(), {:steer_timeout, from}, steer_answer_ms())
          :gen_server.reqids_add(request, {from, timer}, steers)
      end

    state |> Map.merge(%{v: 3, steers: steers, refused: []}) |> migrate()
  end

  defp migrate(state) when is_map(state), do: Map.put_new(state, :last_run_id, nil)

  # Stops the session's Pi process, leaving the runtime to open a fresh one.
  defp stop_session(state) do
    if state.conn, do: Connection.stop(state.conn)
    state = left_session(state)

    %{
      forget_late(state)
      | conn: nil,
        session: nil,
        model: nil,
        thinking: nil,
        baseline_model: nil,
        baseline_thinking: nil,
        session_name: nil,
        compact: nil,
        compact_steer: nil,
        abandoned_compacts: MapSet.new(),
        compacting: false
    }
  end

  # The first status is written at once, those within `@status_ms` of a write with the next.
  defp set_status(%{status_due: true} = state, change),
    do: %{state | statuses: Enum.reject(state.statuses, &same_key?(&1, change)) ++ [change]}

  defp set_status(state, change), do: write_statuses(state, [change])

  defp same_key?({key, _}, {other, _}), do: key == other

  defp write_statuses(state, []), do: state

  defp write_statuses(state, changes) do
    :ok = ExtensionStatus.record(state.thread_id, state.instance, changes)
    Process.send_after(self(), :extension_statuses, @status_ms)
    %{state | status_due: true}
  end

  # The session that showed them ended. An MC on its way down leaves them to the next
  # one, whose Pi may still be the one that set them (`Recovery.settle/2` otherwise).
  defp drop_statuses(state) do
    if not HalC2.Orchestration.Recovery.stopping?(),
      do: :ok = ExtensionStatus.clear(state.thread_id)

    %{state | statuses: []}
  end

  # The session Pi had open ended, and what its extensions showed and ran with it.
  defp left_session(state), do: state |> drop_statuses() |> end_async()

  # An MC on its way down leaves the runs' members to the next one, as `drop_statuses/1`.
  defp end_async(state) do
    open =
      for {_id, run} <- state.async_runs, {_id, %{open: true} = member} <- run.members, do: member

    if open != [] and not HalC2.Orchestration.Recovery.stopping?() do
      for member <- open,
          do:
            end_item(
              state,
              member.item,
              member.node,
              "interrupted",
              &Orchestration.Recovery.cut_off/1
            )

      # A turn's own end tells what waits on the thread.
      if state.turn == nil, do: Orchestration.Delegation.work_ended(state.thread_id)
    end

    %{state | async_runs: %{}, async_latest: %{}}
  end

  # The thread's title becomes the Pi session's name, so Pi's own session list
  # shows it under that name. Best effort: naming never blocks a turn.
  defp sync_session_name(state) do
    title =
      HalC2.Streams.read(
        state.thread_id,
        &get_in(HalC2.StreamState.get(&1, "thread"), [state.thread_id, "title"])
      )

    if is_binary(title) and String.trim(title) != "" and title != state.session_name do
      case call(state, "set_session_name", %{"name" => title}) do
        {:ok, _} -> %{state | session_name: title}
        {:error, _} -> state
      end
    else
      state
    end
  end

  # --- session -------------------------------------------------------------------

  defp ensure_session(state, turn) do
    turn = Map.merge(turn, %{instance: Entities.instance(turn.ids), thread_id: state.thread_id})
    {state, turn} = without_source(state, turn)

    # Read once: it opens the session's file.
    moved = moved?(turn)

    with {:ok, forked} <- fork_first(state, turn, moved),
         {:ok, state} <- open(state, forked, moved) do
      if state.session != turn.native_thread_id, do: record_session(state, state.session)
      {:ok, state}
    end
  end

  # A fork whose source's session file is gone starts a new session, handed the thread
  # (`HalC2.Orchestration.Handoff.fresh_start/2`). A sandboxed review's files are in its
  # sandbox, so nothing here is looked for.
  defp without_source(state, %{fork: %{thread: source}} = turn) when is_binary(source) do
    if sandboxed?(turn) or File.exists?(source),
      do: {state, turn},
      else: {Map.put(state, :fresh_start, true), %{turn | fork: nil, native_thread_id: nil}}
  end

  defp without_source(state, turn), do: {state, turn}

  # A forked thread's first turn starts from a copy of the source's session, cut
  # before the turn after the fork point, made by a short-lived Pi of its own.
  defp fork_first(state, %{fork: %{thread: source} = fork} = turn, _moved) when is_binary(source),
    do: copy_session(state, turn, source, fork)

  # Pi works in the folder its session was started in, wherever Pi is launched. A thread
  # that has moved since (into a worktree) goes on in a copy of the session that belongs
  # to its folder now, which is what Pi's `--fork` makes; the original stays as it is.
  defp fork_first(state, turn, true), do: copy_session(state, turn, turn.native_thread_id, %{})
  defp fork_first(_state, turn, false), do: {:ok, turn}

  # Reads only the first line of the session file this thread's own record names.
  # sobelow_skip ["Traversal.FileModule"]
  defp moved?(%{native_thread_id: file, cwd: cwd}) when is_binary(file) and is_binary(cwd) do
    with {:ok, header} <- File.open(file, [:read], &IO.binread(&1, :line)),
         true <- is_binary(header),
         {:ok, %{"type" => "session", "cwd" => started}} when is_binary(started) <-
           JSON.decode(header) do
      AgentSessions.real_path(started) != AgentSessions.real_path(cwd)
    else
      _ -> false
    end
  end

  defp moved?(_turn), do: false

  # A copy of the session `source`, made in the turn's folder and cut where `fork` says.
  # A Pi that ends as it makes one is started once more.
  defp copy_session(state, turn, source, fork) do
    with {:error, reason, state} <- copied_session(state, turn, source, fork) do
      if ended?({:error, reason}) and not HalC2.Subprocess.Priority.not_started?(reason),
        do: copied_session(state, turn, source, fork),
        else: {:error, reason, state}
    end
  end

  defp copied_session(state, turn, source, fork) do
    with {:ok, argv, env} <-
           HalC2.Pi.launch(turn.instance,
             bare: true,
             trusted: trusted?(turn),
             review: Map.get(turn, :review_sandbox) == true,
             extra: ["--fork", source]
           )
           |> launch_error(state),
         {:ok, conn} <- connect(argv, env, turn, state) do
      try do
        with {:ok, before} <- before(conn, fork),
             {:ok, _} <- cut(conn, before),
             {:ok, %{"sessionFile" => file}} when is_binary(file) and file != source <-
               Connection.call(conn, "get_state", %{}) do
          {:ok, %{turn | native_thread_id: file}}
        else
          {:error, reason} -> {:error, reason, state}
          _ -> {:error, "Pi could not fork the session", state}
        end
      after
        Connection.stop(conn)
      end
    end
  end

  # The turn after the fork point, where the copy is cut. A turn still running in the
  # source has no recorded entry yet, so it is found in the copy: the first message the
  # user sent after the session's last entry when the fork point settled. Messages
  # inside the fork point's own turn, steers among them, stay. A fork point recorded
  # before heads were looks after its own message instead. A copy that cannot be read
  # so is kept whole.
  defp before(_conn, %{before: before}) when is_binary(before), do: {:ok, before}
  defp before(conn, %{head: head}) when is_binary(head), do: first_user_since(conn, head)
  defp before(conn, %{turn: point}) when is_binary(point), do: first_user_since(conn, point)
  defp before(_conn, _fork), do: {:ok, nil}

  defp first_user_since(conn, entry) do
    case Connection.call(conn, "get_entries", %{"since" => entry}, @call_ms) do
      {:ok, %{"entries" => entries}} when is_list(entries) ->
        {:ok,
         Enum.find_value(entries, fn entry ->
           if get_in(entry, ["message", "role"]) == "user", do: entry["id"]
         end)}

      _ ->
        {:ok, nil}
    end
  end

  defp cut(_conn, nil), do: {:ok, nil}
  defp cut(conn, entry), do: Connection.call(conn, "fork", %{"entryId" => entry}, @call_ms)

  # HAL-C2's extension reads the access mode when Pi starts, so a new mode is a new Pi.
  # So is a change of the project's trust, which sets what Pi discovers and loads.
  # A live Pi keeps its trust when the project's cannot be read; a new one fails
  # closed (`HalC2.Projects.trusted?/2`).
  # A Pi still up in the folder a thread has moved from (`moved`) is replaced as well.
  defp open(state, turn, moved) do
    if not moved and keeps_pi?(state, turn, turn.instance),
      do: switch(state, turn.native_thread_id),
      else: launch(state, turn, trusted?(turn))
  end

  # What every Pi started for a turn is launched by, the one that copies a session too.
  defp trusted?(turn), do: not sandboxed?(turn) and HalC2.Projects.trusted?(turn.project_id)

  defp keeps_pi?(%{conn: nil}, _turn, _instance), do: false

  defp keeps_pi?(state, turn, instance) do
    state.instance == instance and state.mode == turn.runtime_mode and
      state.trusted ==
        if(sandboxed?(turn),
          do: false,
          else: HalC2.Projects.trusted?(turn.project_id, state.trusted)
        )
  end

  defp sandboxed?(turn),
    do: Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true

  # A Pi started for a session it kept opens that session's file as it starts: switching
  # to it afterwards has Pi load its extensions twice (upstream #21512). One that ends
  # before it answers anything is replaced by one that starts without the file and
  # switches. A Pi replacing a live one switches too, so an extension can refuse.
  defp launch(%{conn: nil} = state, %{native_thread_id: file} = turn, trusted)
       when is_binary(file) do
    if File.regular?(file) do
      with {:unopened, state} <- launch(state, turn, trusted, file),
           do: launch(state, turn, trusted, nil)
    else
      launch(state, turn, trusted, nil)
    end
  end

  defp launch(state, turn, trusted), do: launch(state, turn, trusted, nil)

  defp launch(state, turn, trusted, attached) do
    if state.conn, do: Connection.stop(state.conn)
    # Those of a Pi an MC that crashed left are here too.
    state = left_session(state)

    state = %{
      state
      | conn: nil,
        session: nil,
        model: nil,
        thinking: nil,
        baseline_model: nil,
        baseline_thinking: nil,
        session_name: nil
    }

    mcp = HalC2.Mcp.for_agent(turn.thread_id, turn.instance)

    with {:ok, argv, env} <-
           HalC2.Pi.launch(turn.instance,
             runtime_mode: turn.runtime_mode,
             mcp: mcp,
             trusted: trusted,
             review: Map.get(turn, :review_sandbox) == true,
             extra: if(attached, do: ["--session", attached], else: [])
           )
           |> launch_error(state),
         env = HalC2.ProjectEnvironment.for_turn(turn, env, argv),
         # What the commands Pi runs know their thread by, as Codex's do.
         env = env ++ [{"HAL_C2_THREAD_ID", state.thread_id}],
         # In an agent sandbox no other copy takes over.
         started =
           if(Map.get(turn, :contain) == nil,
             do: HalC2.ProviderCli.starting(turn.instance, argv)
           ),
         {:ok, conn} <- connect(argv, env, turn, state, started) do
      # The session's skills are given a few seconds: a Pi that cannot list them
      # in time does not hold up the thread, and the lookup is retried the first
      # time a message mentions a skill (`prompt_skills/2`). Unknown is `nil`.
      commands = pi_call_within(conn, "get_commands", %{}, skills_ms())

      cond do
        attached != nil and ended?(commands) ->
          {:unopened, state}

        # Another installed Pi takes the place of one that died as it started.
        failover(started, commands) == :next ->
          launch(state, turn, trusted)

        true ->
          {skills, extension_commands} =
            case commands do
              {:ok, data} -> {skill_names(data), HalC2.Pi.extension_commands(data)}
              _ -> {nil, nil}
            end

          switch(
            %{
              state
              | conn: conn,
                instance: turn.instance,
                mode: turn.runtime_mode,
                trusted: trusted,
                skills: skills,
                extension_commands: extension_commands
            },
            turn.native_thread_id,
            attached
          )
      end
    end
  end

  defp ended?({:error, %{"ended" => true}}), do: true
  defp ended?({:error, :closed}), do: true
  defp ended?(_reply), do: false

  defp failover(started, {:ok, _commands}) do
    HalC2.ProviderCli.worked(started)
    :none
  end

  defp failover(started, {:error, reason}), do: HalC2.ProviderCli.failover(started, reason)

  defp launch_error({:error, message}, state), do: {:error, message, state}
  defp launch_error(ok, _state), do: ok

  defp connect(argv, env, turn, state, started \\ nil) do
    case Connection.start_link(
           cmd: argv,
           handler: self(),
           cd: turn.cwd,
           env: env,
           cli: started,
           dialect: :pi,
           durable: state.thread_id,
           # The agent sandbox the project asks for (`HalC2.AgentSandbox`), or nil.
           contain: Map.get(turn, :contain),
           # A request open when Pi exits fails with Pi's exit code, and one that died as
           # it started with what it said (`HalC2.ProviderCli`).
           program: "pi",
           stderr_tail: true,
           stderr_label: "pi #{state.thread_id}",
           stop_ms: HalC2.Pi.stop_ms(),
           # A Pi that closed its output and runs on has not exited, and is not said to.
           eof_grace: 1_000
         ) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, reason, state}
    end
  end

  # Continues the thread's session file, or the new session Pi started with.
  defp switch(state, file, attached \\ nil)
  defp switch(%{session: file} = state, file, _attached) when is_binary(file), do: {:ok, state}

  defp switch(state, file, attached) do
    new? = file == nil and state.session == nil
    before = state.session

    with {:ok, pi} <- opened(state, file, attached),
         # What the session switched to sets is still on its way here.
         state = if(before, do: left_session(state), else: state),
         :ok <- persisted(pi),
         {:ok, entries} <- open_call(state, "get_entries", %{}),
         :ok <- if(new?, do: distinct(entries), else: :ok) do
      state =
        remember_model(
          %{
            state
            | session: pi["sessionFile"],
              leaf: entries["leafId"],
              thinking: pi["thinkingLevel"]
          },
          pi["model"]
        )

      # The first model and thinking Pi reports for this process are its own:
      # what "Pi default" means for the session.
      {:ok,
       if(state.baseline_model,
         do: state,
         else: %{state | baseline_model: state.model, baseline_thinking: state.thinking}
       )}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  # Pi's state with the session of `file` open, or with the one it started with. A Pi
  # started with the file (`attached`) that has another open is switched to it.
  defp opened(state, nil, _attached), do: open_call(state, "get_state", %{})

  defp opened(state, file, file) do
    case open_call(state, "get_state", %{}) do
      {:ok, %{"sessionFile" => ^file}} = open -> open
      {:ok, _other} -> opened(state, file, nil)
      error -> error
    end
  end

  defp opened(state, file, _attached) do
    with {:ok, switched} <- open_call(state, "switch_session", %{"sessionPath" => file}),
         :ok <- session_switch(switched),
         do: open_call(state, "get_state", %{})
  end

  # A new thread's session holds nothing anybody said: one that does is another
  # conversation, which this thread would go on with.
  defp distinct(%{"entries" => entries}) when is_list(entries) do
    if Enum.any?(entries, &(is_map(&1) and get_in(&1, ["message", "role"]) == "user")),
      do: {:error, "Pi did not create a distinct session file"},
      else: :ok
  end

  defp distinct(_entries), do: :ok

  defp session_switch(%{"cancelled" => true}),
    do: {:error, "A Pi extension cancelled the session switch"}

  defp session_switch(_switched), do: :ok

  # A session Pi does not keep in a file cannot be resumed, forked or rewound.
  defp persisted(%{"sessionFile" => file}) when is_binary(file) and file != "", do: :ok
  defp persisted(_pi), do: {:error, "get_state returned no persisted sessionFile"}

  defp remember_model(state, %{"provider" => provider, "id" => id} = model),
    do: %{state | model: "#{provider}/#{id}", context_window: positive(model["contextWindow"])}

  defp remember_model(state, _model), do: state

  defp call(state, type, params), do: Connection.call(state.conn, type, params, @call_ms)

  # A call that opens a session, bounded by the minute a reopening gets: Pi
  # not answering it in time means the session could not be opened (and the
  # failed start then stops that Pi, in `handle_call` for `:start_turn`).
  defp open_call(state, type, params) do
    case Connection.call(state.conn, type, params, open_ms()) do
      {:error, reason} ->
        {:error, "Pi RPC #{type} failed: #{reason |> opening() |> String.trim_trailing(".")}."}

      reply ->
        reply
    end
  catch
    # A Pi that died as it started: its exit (125 when it could not be run) is
    # what the failed start reports.
    :exit, exit ->
      try do
        case Connection.gone(state.conn, exit) do
          {:error, %{"exitCode" => _} = ended} -> {:error, ended}
          _ -> {:error, "Pi session could not be opened"}
        end
      catch
        :exit, _ -> {:error, "Pi session could not be opened"}
      end
  end

  defp opening(%{"message" => "pi input stream ended."}), do: "pi process closed stdout"
  defp opening(reason), do: format(reason)

  defp open_ms, do: Application.get_env(:hal_c2, :pi_open_ms, @call_ms)

  # "Pi default" leaves the model to the user's own Pi settings: the model and
  # thinking this Pi process started the session with (the baseline).
  defp select_model(state, "default") do
    # Going back to Pi's own model drops a level chosen for another model.
    state = %{state | user_thinking: nil}

    cond do
      state.baseline_model == nil or state.model == state.baseline_model ->
        {:ok, %{state | restore_thinking: true}}

      true ->
        case set_model(state, state.baseline_model) do
          {:ok, state} -> {:ok, %{state | restore_thinking: true}}
          error -> error
        end
    end
  end

  defp select_model(state, model)
       when is_binary(model) and model != "" and model != state.model do
    set_model(state, model)
  end

  defp select_model(state, _model), do: {:ok, state}

  defp set_model(state, model) do
    with {provider, id} <-
           HalC2.Pi.model_ref(model, fn -> call(state, "get_available_models", %{}) end),
         {:ok, _} <- call(state, "set_model", %{"provider" => provider, "modelId" => id}),
         {:ok, pi} <- call(state, "get_state", %{}) do
      # Pi applies the new model's own thinking level when the model changes;
      # remember what it now reports so a level the user chose is re-applied.
      {:ok, remember_model(%{state | model: model, thinking: pi["thinkingLevel"]}, pi["model"])}
    else
      {:error, reason} -> {:error, "could not select #{model}: #{format(reason)}", state}
      _ -> {:error, "Pi model '#{model}' must use provider/model format", state}
    end
  end

  defp select_thinking(state, level) when is_binary(level) and level != state.thinking do
    case call(state, "set_thinking_level", %{"level" => level}) do
      {:ok, _} -> {:ok, %{state | thinking: level, user_thinking: level, restore_thinking: false}}
      {:error, reason} -> {:error, "could not set thinking to #{level}: #{format(reason)}", state}
    end
  end

  # A level the user chose is remembered even when Pi already reports it.
  defp select_thinking(state, level) when is_binary(level) do
    {:ok, %{state | user_thinking: level, restore_thinking: false}}
  end

  # After a model change Pi reports the new model's own level; a level the user
  # chose for the thread is applied again over it.
  defp select_thinking(%{user_thinking: chosen} = state, level)
       when not is_binary(level) and is_binary(chosen) and chosen != state.thinking and
              not state.restore_thinking do
    case call(state, "set_thinking_level", %{"level" => chosen}) do
      {:ok, _} ->
        {:ok, %{state | thinking: chosen}}

      {:error, reason} ->
        {:error, "could not set thinking to #{chosen}: #{format(reason)}", state}
    end
  end

  # Choosing "Pi default" again with no level of the user's own restores Pi's
  # configured level instead of keeping the one a previous pick applied.
  defp select_thinking(%{restore_thinking: true, baseline_thinking: baseline} = state, level)
       when not is_binary(level) and is_binary(baseline) and baseline != state.thinking do
    case call(state, "set_thinking_level", %{"level" => baseline}) do
      {:ok, _} ->
        {:ok, %{state | thinking: baseline, restore_thinking: false}}

      {:error, reason} ->
        {:error, "could not set thinking to #{baseline}: #{format(reason)}", state}
    end
  end

  defp select_thinking(state, _level), do: {:ok, %{state | restore_thinking: false}}

  # The composer's options arrive as option id -> value (`Orchestration` turn fields).
  defp option(turn, id) do
    case (Map.get(turn, :options) || %{})[id] do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp send_prompt(state, turn, watchdog? \\ true) do
    case compact_command(turn.text) do
      {:ok, params} ->
        conn = state.conn
        task = Task.async(fn -> Connection.call(conn, "compact", params, :infinity) end)
        %{state | compact: task.ref}

      :error when state.compacting ->
        %{state | prompt_held: :unsent}

      :error ->
        {state, payload} =
          prompt_payload(
            state,
            turn.text,
            Map.get(turn, :attachments, []),
            Map.get(turn, :history)
          )

        payload =
          if Map.get(turn, :follow_up),
            do: Map.put(payload, "streamingBehavior", "followUp"),
            else: payload

        Connection.notify(state.conn, "prompt", payload)

        # A follow-up is Pi's once it delivers this message (`taken/2`).
        state =
          if Map.get(turn, :follow_up) && state.turn,
            do: put_in(state.turn[:follow_up_message], payload["message"]),
            else: state

        if watchdog?,
          do: Process.send_after(self(), {:turn_watchdog, turn.ids.run, 0, 0}, turn_watchdog_ms())

        state
    end
  end

  defp send_steer(state, from, steer) do
    {state, payload} = prompt_payload(state, steer.text, steer.attachments)
    params = Map.put(payload, "streamingBehavior", "steer")
    timer = Process.send_after(self(), {:steer_timeout, from}, steer_answer_ms())
    steer = Map.put(steer, :sent, params["message"])
    # Tagged with its late label, which its answer names after a restart.
    method = {"prompt", {:steer, {state.turn.ids.run, steer.text, steer.sent}}}
    steers = Connection.request(state.conn, method, params, {from, timer, steer}, state.steers)
    %{state | steers: steers}
  end

  # Pi 1.4 rejects any prompt while it compacts. One that raced a compaction
  # Pi had already started waits for it like one sent knowing it ran.
  @compacting_rejection "Cannot submit a prompt while compaction is in progress"

  defp compaction_rejection?(reason) when is_binary(reason),
    do: String.starts_with?(reason, @compacting_rejection)

  defp compaction_rejection?(%{"message" => message}), do: compaction_rejection?(message)
  defp compaction_rejection?(_reason), do: false

  # Holds what the rejection turned back until the compaction ends. Pi sent
  # `compaction_start` before rejecting, so it is known here — unless it was
  # an abandoned compaction's (dropped), whose task's answer then releases it.
  defp hold_rejected(state) do
    if MapSet.size(state.abandoned_compacts) > 0,
      do: state,
      else: %{state | compacting: true}
  end

  # Once Pi is done compacting, the held prompt and steers go out, in the
  # order they were sent. A stopped turn's held steers were already answered.
  defp release_held(state) do
    if state.turn == nil or state.conn == nil or state.compacting or
         MapSet.size(state.abandoned_compacts) > 0 do
      state
    else
      state =
        if state.prompt_held,
          do:
            send_prompt(%{state | prompt_held: false}, state.turn, state.prompt_held == :unsent),
          else: state

      Enum.reduce(state.held_steers, %{state | held_steers: []}, fn {from, steer}, state ->
        send_steer(state, from, steer)
      end)
    end
  end

  defp answer_held_steers(state, answer) do
    for {from, _steer} <- state.held_steers, do: GenServer.reply(from, answer)
    %{state | held_steers: []}
  end

  defp held_texts(state), do: for({_from, steer} <- state.held_steers, do: steer.text)

  # A Stop the thread recorded that the save does not hold as sent: the MC went between
  # the two, before this runtime aborted Pi or before it saved that it had. The abort
  # goes out now, or the turn would run on (hal-c2#3375).
  defp resend_stop(%{turn: turn, interrupted: false} = state) when turn != nil do
    if stop_requested?(state) do
      {:reply, _, state} = handle_call(:interrupt, nil, state)
      state
    else
      state
    end
  end

  defp resend_stop(state), do: state

  # Pi goes on to what waits in its own queue once a run is aborted (upstream
  # #27514), so a Stop clears the queue (`clear_queue`, Pi 0.84.4) and aborts in
  # one go, and the stopped turn quotes what the clear took (`handle_info` for
  # `:clear_queue`). Neither waits on Pi: a stuck Pi holds up nothing here.
  #
  # Pi reads its commands concurrently, and a steer joins its queue only once
  # Pi's input handlers have seen it, so one Pi has not answered yet may join
  # after a clear sent now, and run after the Stop. The Stop waits for every
  # steer out to be answered instead, for at most `stop_wait_ms/0`
  # (`:stop_deadline`): each one Pi took is then in the queue the clear empties,
  # or already ran. A Pi too stuck to answer a steer reads no abort either, so
  # the wait costs a working Pi one steer's answer. The bound is for a Pi that
  # answers a steer only once its model reads it (as Pi did before 0.84.4,
  # which has no `clear_queue` either) or whose input handler hangs: the Stop
  # goes out without that steer.
  defp stop_pi(%{stop_waits: true, turn: %{ids: %{run: run}}, conn: conn} = state)
       when conn != nil do
    if :gen_server.reqids_size(state.steers) == 0, do: send_stop(state, run), else: state
  end

  defp stop_pi(state), do: state

  defp send_stop(state, run) do
    Connection.ask(state.conn, {"clear_queue", {:clear_queue, run}}, %{}, {:clear_queue, run})
    Connection.notify(state.conn, "abort", %{})
    Process.send_after(self(), {:stop_unread_due, run}, @stop_unread_ms)
    %{state | stop_waits: false}
  end

  # Whether the running turn's Stop has gone out to Pi (`send_stop/2`).
  defp stop_out?(%{turn: turn, interrupted: true, stop_waits: false, conn: conn})
       when turn != nil and conn != nil,
       do: true

  defp stop_out?(_state), do: false

  # A steer Pi took after its turn's Stop went out, past the Stop's wait (an input
  # handler slower than `stop_wait_ms/0`), joined Pi's queue after the clear and would
  # run once the aborted run ends: the queue is cleared again, and the stopped turn's
  # notice quotes what that clear took too (hal-c2#3431).
  defp clear_late(%{turn: %{ids: %{run: run}}} = state, true, {:reply, {:ok, _}}) do
    Connection.ask(state.conn, {"clear_queue", {:clear_queue, run}}, %{}, {:clear_queue, run})
    state
  end

  defp clear_late(state, _late?, _reply), do: state

  # A stopped turn's steers Pi has not answered as it ends stay tracked, so an answer
  # Pi sends after the turn ended is not lost (`late_steered/3`). Their callers still
  # hear `:ok` now (`unanswered/2`). A turn that ends otherwise leaves its late steers
  # to it: Pi took any it ran.
  defp keep_late(%{turn: %{ids: %{run: run}} = turn} = state, "interrupted") do
    state = %{state | late_steers: add_late(state, :gen_server.reqids_to_list(state.steers))}

    if run in late_runs(state) do
      notice = "#{run}:unread"
      record = %{turn: Map.take(turn, [:ids, :unread]), items: Map.take(state.items, [notice])}
      %{state | stopped: Map.put(state.stopped, run, record)}
    else
      state
    end
  end

  defp keep_late(%{turn: %{ids: %{run: run}}} = state, _status) do
    late =
      for {request, {late_run, _, _} = label} <- :gen_server.reqids_to_list(state.late_steers),
          late_run != run,
          reduce: :gen_server.reqids_new(),
          do: (late -> :gen_server.reqids_add(request, label, late))

    %{
      state
      | late_steers: late,
        restart_late: Enum.reject(state.restart_late, &match?({^run, _, _}, &1))
    }
  end

  defp keep_late(state, _status), do: state

  # On adopt: the steers out went with the earlier MC's connection, so they are late
  # ones Pi answers by their tag (`send_steer/3`), and the running turn's are its own.
  defp restart_late(state) do
    out = add_late(state, steers(state))
    labels = for {_request, label} <- :gen_server.reqids_to_list(out), do: label

    %{
      state
      | steers: :gen_server.reqids_new(),
        late_steers: :gen_server.reqids_new(),
        restart_late: state.restart_late ++ labels
    }
  end

  defp steers(state), do: :gen_server.reqids_to_list(state.steers)

  defp late_steer(state, message) do
    case :gen_server.check_response(message, state.late_steers, true) do
      {reply, label, late} -> late_steered(%{state | late_steers: late}, reply, label)
      _ -> state
    end
  end

  # A steer whose answer timed out, answered while its own turn still runs: one Pi took
  # is that turn's, unless its Stop already went out (`clear_late/3`); one Pi refused
  # in a stopped turn is named in it.
  defp late_steered(%{turn: %{ids: %{run: run}}} = state, reply, {run, text, _sent}) do
    state = clear_late(state, stop_out?(state), reply)

    case reply do
      {:reply, {:error, reason}}
      when (is_map(reason) or is_binary(reason)) and state.interrupted ->
        announce_unread(state, [text])

      _ ->
        state
    end
  end

  # A stopped turn's steer Pi took only after that turn ended waits in Pi's queue,
  # and would run in whatever runs next (hal-c2#3480): the queue is cleared, and the
  # stopped turn's notice names it once the clear took it (`cleared_late/2`). Pi took
  # one it read idle as a prompt of its own, whose run is stopped as it starts
  # (`stop_late_run/1`). One Pi refused it names now; one that went with its session
  # needs nothing.
  defp late_steered(%{conn: conn} = state, {:reply, {:ok, _}}, {run, text, sent})
       when conn != nil do
    if idle?(state) and Map.has_key?(state.stopped, run) do
      %{state | late_run: {run, text}}
    else
      Connection.ask(conn, {"clear_queue", :clear_late}, %{}, :clear_late)
      forget_stopped(%{state | late_taken: state.late_taken ++ [{run, text, sent}]})
    end
  end

  defp late_steered(state, {:reply, {:error, reason}}, {run, text, _sent})
       when is_map(reason) or is_binary(reason),
       do: state |> announce_late(run, [text]) |> forget_stopped()

  defp late_steered(state, _reply, _label), do: forget_stopped(state)

  # Pi answers in order, so a clear's answer comes after each late steer it answered
  # before it: what the clear took of those is theirs, and anything else it took
  # belonged to the work now running. That goes back in Pi's queue, with the images it
  # was sent with (`queued_images/3`: Pi's clear hands back text only), unless that
  # work's own turn was stopped too, whose notice then names it. A late steer the clear
  # did not find had already run.
  defp cleared_late(state, queue) do
    steering = Enum.filter(List.wrap(queue["steering"]), &is_binary/1)
    follow_ups = Enum.filter(List.wrap(queue["followUp"]), &is_binary/1)

    {taken, left} =
      Enum.reduce(state.late_taken, {[], steering}, fn {run, text, sent}, {taken, left} ->
        if sent in left,
          do: {[{run, text} | taken], List.delete(left, sent)},
          else: {taken, left}
      end)

    state =
      taken
      |> Enum.reverse()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(%{state | late_taken: []}, fn {run, texts}, state ->
        announce_late(state, run, texts)
      end)

    state = requeue(state, left, follow_ups)
    forget_stopped(state)
  end

  defp requeue(state, [], []), do: state

  defp requeue(%{turn: turn, interrupted: true} = state, steering, follow_ups)
       when turn != nil,
       do: announce_unread(state, steering ++ follow_ups)

  defp requeue(state, steering, follow_ups) do
    for {texts, how} <- [{steering, "steer"}, {follow_ups, "followUp"}], text <- texts do
      params = %{"message" => text, "streamingBehavior" => how}

      params =
        case queued_images(state, how, text) do
          [] -> params
          images -> Map.put(params, "images", images)
        end

      Connection.ask(state.conn, "prompt", params, :requeued)
    end

    state
  end

  # The images the running turn sent Pi with the message Pi queued as `text`: one of
  # its steers Pi took (`steered_images/3`), or its own prompt as a followUp.
  defp queued_images(%{turn: turn}, how, text) when turn != nil do
    {_text, attachments} =
      cond do
        how == "steer" -> List.keyfind(Map.get(turn, :steered_images, []), text, 0, {text, []})
        text == turn[:follow_up_message] -> {text, Map.get(turn, :attachments)}
        true -> {text, []}
      end

    for {mime, data} <- HalC2.Attachments.native_images(attachments || []),
        do: %{"type" => "image", "data" => data, "mimeType" => mime}
  end

  defp queued_images(_state, _how, _text), do: []

  # Notes the attachments of a steer with images Pi took into the running turn, by the
  # text Pi has of it, in case a clear hands it back (`requeue/3`).
  defp steered_images(%{turn: turn} = state, {:reply, {:ok, _}}, %{attachments: [_ | _]} = steer)
       when turn != nil do
    put_in(state.turn[:steered_images], [
      {steer.sent, steer.attachments} | Map.get(turn, :steered_images, [])
    ])
  end

  defp steered_images(state, _reply, _steer), do: state

  # Pi puts a steer in its queue and reads it at the turn's next safe point: until then
  # the message is marked as waiting (upstream #33982). One an extension's command
  # handled waits for nothing.
  defp steer_waits(state, {:reply, {:ok, %{"disposition" => "handled"}}}, _steer), do: state

  defp steer_waits(%{turn: %{} = turn} = state, {:reply, {:ok, _}}, %{id: id} = steer)
       when is_binary(id) do
    mark_steers(state, [id], true)
    waiting = Map.get(turn, :waiting_steers, []) ++ [{steer.sent, id}]
    %{state | turn: Map.put(turn, :waiting_steers, waiting)}
  end

  defp steer_waits(state, _reply, _steer), do: state

  # Pi read the message `text`: the oldest steer it had by it. Pi writes out a skill or
  # a prompt template it was sent as a command, so other words are such a steer's.
  defp steer_read(%{turn: turn} = state, text) do
    waiting = Map.get(turn, :waiting_steers, [])

    read =
      List.keyfind(waiting, text, 0) ||
        Enum.find(waiting, fn {sent, _id} -> String.starts_with?(sent, "/") end)

    if read do
      mark_steers(state, [elem(read, 1)], false)
      %{state | turn: Map.put(turn, :waiting_steers, List.delete(waiting, read))}
    else
      state
    end
  end

  # A field of its own: a client from before it fails to read a thread with a `steer` it
  # does not know, and passes over a field it does not know.
  defp mark_steers(_state, [], _waits?), do: :ok

  defp mark_steers(state, ids, waits?) do
    :ok =
      HalC2.Streams.transact(state.thread_id, :thread, fn stream ->
        marked = fn
          nil -> nil
          message when waits? -> message |> Map.delete("steer") |> Map.put("steerWaiting", true)
          message -> Map.drop(message, ["steer", "steerWaiting"])
        end

        changes = for id <- ids, do: Orchestration.upsert(stream, "message", id, marked)
        {Enum.reject(changes, &is_nil/1), :ok}
      end)
  end

  # Names `texts` in the notice of stopped run `run`, which has ended.
  defp announce_late(state, run, texts) do
    case state.stopped do
      %{^run => %{turn: turn, items: items}} ->
        written = announce_unread(%{state | turn: turn, items: items, buffer: %{}}, texts)
        stopped = %{turn: written.turn, items: written.items}
        %{state | stopped: Map.put(state.stopped, run, stopped)}

      _ ->
        state
    end
  end

  # Whether Pi is at nothing, as far as this runtime knows: a prompt it reads now
  # starts a run of its own.
  defp idle?(state),
    do: state.turn == nil and state.late_run == nil and (state.wake == nil or not state.wake.open)

  # Pi started the run of a late steer it took idle: Pi stops it, and the stopped turn
  # names the steer. What the run shows goes nowhere, as a refused wake's does.
  defp stop_late_run(%{late_run: {run, text}} = state) do
    Connection.notify(state.conn, "abort", %{})

    %{state | late_run: nil, wake: %{open: true, buffer: nil, ids: []}}
    |> announce_late(run, [text])
    |> forget_stopped()
  end

  # The runs late steers still belong to.
  defp late_runs(state) do
    for({_request, {run, _, _}} <- :gen_server.reqids_to_list(state.late_steers), do: run) ++
      for({run, _, _} <- state.restart_late ++ state.late_taken, do: run) ++
      for {run, _} <- List.wrap(state.late_run), do: run
  end

  # Drops the record of each stopped run with no late steer left.
  defp forget_stopped(state), do: %{state | stopped: Map.take(state.stopped, late_runs(state))}

  # The session closed: no late steer will be answered.
  defp forget_late(state),
    do: %{
      state
      | late_steers: :gen_server.reqids_new(),
        restart_late: [],
        late_taken: [],
        late_run: nil,
        stopped: %{}
    }

  # One notice for a Stop: what `clear_queue` took (`cleared`), then what the Stop held
  # back. A turn that ends first names what was held back as it ends (`end_turn/3`).
  defp announce_stop_unread(state, cleared),
    do: %{announce_unread(state, cleared ++ state.stop_unread) | stop_unread: []}

  # The texts of what a `clear_queue` took out of Pi's queue.
  defp cleared(%{} = queue) do
    for key <- ["steering", "followUp"],
        text <- List.wrap(queue[key]),
        is_binary(text),
        do: text
  end

  # The stopped turn quotes each message Pi never read (one Pi held queued, or one the
  # runtime held for a compaction), and asks for it again, in one notice: what a later
  # clear takes (`clear_late/3`) joins the turn's notice.
  defp announce_unread(state, []), do: state

  defp announce_unread(state, texts) do
    texts = Map.get(state.turn, :unread, []) ++ texts
    titles = {"Pi never read your message", "Pi never read your messages"}
    fields = UnreadSteers.notice(texts, titles, "The turn stopped before Pi read")
    native = "#{state.turn.ids.run}:unread"

    %{state | turn: Map.put(state.turn, :unread, texts)}
    |> flush()
    |> ensure_item(native, :notice, fields)
    |> finish_item(native, "completed", &Map.merge(&1, fields))
  end

  # A `/compact` message (a message that only starts with it is an ordinary one),
  # as the params of Pi's `compact` command.
  defp compact_command(text) do
    case Regex.run(~r/^\/compact(?:\s+(.*))?$/s, String.trim(text || "")) do
      [_ | instructions] ->
        case instructions do
          [text] when text != "" -> {:ok, %{"customInstructions" => text}}
          _ -> {:ok, %{}}
        end

      nil ->
        :error
    end
  end

  defp compact_failure(reason) do
    case format(reason) do
      "" -> "Pi compact failed."
      "Pi request failed" -> "Pi compact failed."
      message -> message
    end
  end

  # The Pi `prompt` params for a message: HAL-C2's `$skill`s as Pi's own commands,
  # images Pi takes natively inline (still named by their saved path, so Pi can
  # read, copy or edit the file), every other file as the path it is saved at,
  # a file whose saved copy cannot be found named as unavailable, then what each Snap
  # Shot read from its window, within the input limit (`HalC2.Attachments.with_window_notes/2`).
  # An attachment's `path` is the MC's own saved copy (`HalC2.Attachments`), never a client's path.
  # A turn's handoff (`history`) goes after its `/skill:` commands (`HalC2.Pi.message/3`).
  # Only the user's words are read for commands and `$skill` mentions, not the handoff.
  defp prompt_payload(state, text, attachments, history \\ nil) do
    said = HalC2.Pi.said(text, history)
    {state, skills} = state |> prompt_commands(said) |> prompt_skills(said)
    expanded = HalC2.Pi.message(text || "", history, skills)
    attachments = attachments || []

    images =
      for {mime, data} <- HalC2.Attachments.native_images(attachments),
          do: %{"type" => "image", "data" => data, "mimeType" => mime}

    lines =
      Enum.flat_map(attachments, fn attachment ->
        cond do
          is_binary(Map.get(attachment, :path)) ->
            ["[Attachment saved at #{attachment.path}]"]

          is_binary(Map.get(attachment, :name)) ->
            [~s([Attachment "#{attachment.name}" is unavailable])]

          true ->
            []
        end
      end)

    message =
      if(lines == [], do: expanded, else: expanded <> "\n\n" <> Enum.join(lines, "\n"))
      |> HalC2.Attachments.with_window_notes(attachments)

    payload =
      if images == [],
        do: %{"message" => message},
        else: %{"message" => message, "images" => images}

    {state, payload}
  end

  # The session's skills, looked up again the first time a message mentions one
  # when the lookup at session start could not finish (`open/2`).
  defp prompt_skills(%{skills: nil} = state, text) do
    if is_binary(text) and String.contains?(text, "$") do
      case pi_call_within(state.conn, "get_commands", %{}, skills_ms()) do
        {:ok, data} ->
          skills = skill_names(data)
          commands = HalC2.Pi.extension_commands(data)
          {%{state | skills: skills, extension_commands: commands}, skills}

        _ ->
          {%{state | skills: []}, []}
      end
    else
      {state, []}
    end
  end

  defp prompt_skills(state, _text), do: {state, state.skills || []}

  # A session whose command lookup timed out at start knows no extension commands, so a
  # `/command` would wait out an ordinary message's idle checks: it looks them up again.
  defp prompt_commands(%{extension_commands: nil} = state, "/" <> _command) do
    case pi_call_within(state.conn, "get_commands", %{}, skills_ms()) do
      {:ok, data} ->
        %{
          state
          | skills: skill_names(data),
            extension_commands: HalC2.Pi.extension_commands(data)
        }

      _ ->
        %{state | extension_commands: []}
    end
  end

  defp prompt_commands(state, _text), do: state

  defp skill_names(data),
    do: data |> HalC2.Pi.parse_commands() |> elem(1) |> Enum.map(& &1["name"])

  defp skills_ms, do: Application.get_env(:hal_c2, :pi_skills_ms, 4_000)

  # A call to Pi given `ms` to answer, from a task so abandoning it does not take
  # the runtime with it. An answer that comes later is dropped by the connection.
  defp pi_call_within(conn, type, params, ms) do
    task = Task.async(fn -> Connection.call(conn, type, params, :infinity) end)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, {reason, _} = exit} when reason in [:noproc, :normal] -> Connection.gone(conn, exit)
      {:exit, {{:shutdown, {_kind, error}}, _}} -> {:error, error}
      _ -> {:error, :timeout}
    end
  end

  defp record_session(state, file) do
    ids = state.turn.ids

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &Map.put(&1, "nativeThreadRef", Entities.provider_ref(file, ids.driver))
        )
      ]
    end)
  end

  # --- wakes ---------------------------------------------------------------------

  # A late steer Pi took idle whose run has not shown yet (`late_steered/3`) shows in
  # this turn instead, as Pi turns its prompt back for it.
  defp begin_turn(state, turn) do
    ids = Map.put(turn.ids, :provider_turn, "provider-turn:#{turn.ids.driver}:#{turn.ids.run}")

    forget_stopped(%{
      state
      | turn: %{turn | ids: ids},
        late_run: nil,
        last_run_id: ids.run,
        items: %{},
        interrupted: false,
        stop_waits: false,
        stop_unread: [],
        turn_active: false,
        failure: nil,
        message: 0,
        compactions: 0,
        ext_errors: 0,
        retry: nil,
        live_tokens: nil
    })
  end

  # Pi started work by itself: a wake of its own, whose run its delivery asks for.
  defp wake(state, type, event) do
    origin_run_id = Map.get(state, :last_run_id)
    {state, id} = deliver_wake(state, origin_run_id)

    %{
      state
      | wake: %{
          open: true,
          buffer: [{type, event}],
          ids: [id],
          origin_run_id: origin_run_id
        }
    }
  end

  # Asks the thread for a run of the wake: a message from the agent, whose run
  # (`handle_call({:start_turn, %{wake: true}})`) queues behind any other and carries
  # the message's id. Off this process, since starting the run calls back into it.
  defp deliver_wake(state, origin_run_id) do
    runtime = self()
    id = HalC2.Orchestration.Entities.new_id("message")

    HalC2.Orchestration.Wake.deliver(
      state.thread_id,
      %{
        "text" => "Pi continued on its own.",
        # Its run replays what Pi already sent rather than sending this.
        "providerWake" => true,
        "notification" => %{
          "source" => %{"kind" => "background_task"},
          "outcome" => "updated",
          "summary" => "Pi continued on its own"
        }
      },
      instance: state.instance,
      message_id: id,
      origin_run_id: origin_run_id || Map.get(state, :last_run_id),
      on_dropped: fn -> send(runtime, {:wake_refused, id}) end
    )

    {state, id}
  end

  # Pi at work by itself again after a wake that ended before its run came: the work
  # joins that wake, less its settle, with a delivery of its own.
  defp buffer_wake(%{wake: %{open: false} = earlier} = state, "agent_start", event) do
    kept = Enum.reject(earlier.buffer, &match?({"agent_settled", _}, &1))
    origin_run_id = earlier[:origin_run_id] || Map.get(state, :last_run_id)
    {state, id} = deliver_wake(state, origin_run_id)

    %{
      state
      | wake: %{
          open: true,
          buffer: [{"agent_start", event} | kept],
          ids: [id | earlier.ids],
          origin_run_id: origin_run_id
        }
    }
  end

  # Pi's settle ends the work; a wake the thread refused keeps nothing of it.
  defp buffer_wake(%{wake: %{buffer: nil}} = state, type, _event),
    do: if(type == "agent_settled", do: %{state | wake: nil}, else: state)

  defp buffer_wake(%{wake: wake} = state, type, event),
    do: %{
      state
      | wake: %{
          wake
          | open: wake.open and type != "agent_settled",
            buffer: [{type, event} | wake.buffer]
        }
    }

  # Pi exited: a wake it was at is cut short there, by a mark with the `failure` its run
  # ends with; one with nothing for a run to show is gone.
  defp exited_wake(%{open: true, buffer: [_ | _] = buffer} = wake, failure),
    do: %{wake | open: false, buffer: [{:exited, failure} | buffer]}

  defp exited_wake(%{buffer: [_ | _]} = wake, _failure), do: wake
  defp exited_wake(_wake, _failure), do: nil

  defp cut_by({:exited, failure}), do: failure
  # The mark an MC from before hal-c2#3706 left in the checkpoint this one took over.
  defp cut_by(:exited), do: "Pi process exited unexpectedly."
  defp cut_by(_event), do: nil

  # The part of the wake delivery `id`'s run takes: `%{events, open, cut}`, the oldest
  # events up to the first exit mark (whose failure is `cut`) or all of them, or nil for
  # a run no wake waits on. Returns it with the wake left for the other deliveries, if any.
  defp wake_part(%{ids: ids, buffer: [_ | _] = buffer} = wake, id) do
    if id in ids do
      {events, rest} = buffer |> Enum.reverse() |> Enum.split_while(&(cut_by(&1) == nil))
      cut = if rest != [], do: cut_by(hd(rest))
      part = %{events: events, open: wake.open and rest == [], cut: cut}

      case rest do
        [_mark | [_ | _] = later] ->
          {part, %{wake | buffer: Enum.reverse(later), ids: List.delete(ids, id)}}

        _ ->
          {part, nil}
      end
    else
      {nil, wake}
    end
  end

  defp wake_part(wake, _id), do: {nil, wake}

  # Puts back the wake a run left: one with work but no delivery left asks for another.
  defp left_wake(state, %{ids: [], buffer: [_ | _]} = wake) do
    {state, id} = deliver_wake(state, wake[:origin_run_id])
    %{state | wake: %{wake | ids: [id]}}
  end

  defp left_wake(state, wake), do: %{state | wake: wake}

  # Shows the run's part of the wake (nothing, for a run no wake waits on): to its
  # settle, or to where Pi exited, which fails the run, or Pi is still at it.
  defp replay_wake(state, part) do
    part = part || %{events: [], open: false, cut: nil}

    state =
      Enum.reduce(part.events, state, fn {type, event}, state ->
        if state.turn, do: event(type, event, state), else: state
      end)

    cond do
      state.turn == nil -> state
      part.cut -> end_turn(state, "failed", part.cut)
      part.open and state.conn != nil -> state
      true -> end_turn(state, "completed", nil)
    end
  end

  # A turn that starts while Pi is at work by itself takes the work over: what Pi did
  # so far joins the turn, and its message follows the work (`send_prompt/3`). Work Pi
  # did before an exit mark stays, with its deliveries, for its own run; with none, the
  # wake is gone, its runs show nothing, and work Pi starts by itself after the turn is
  # a wake of its own. A settled wake is left alone.
  defp take_wake(%{wake: %{open: true} = wake} = state) do
    {taken, cut} = Enum.split_while(wake.buffer || [], &(cut_by(&1) == nil))

    # What Pi did by itself is not Pi taking the prompt: it confirms no handoff.
    replaying = Map.merge(state, %{turn_active: true, replaying: true})

    state =
      taken
      |> Enum.reverse()
      |> Enum.reduce(replaying, fn {type, event}, state -> event(type, event, state) end)
      |> Map.delete(:replaying)

    {%{state | wake: if(cut != [], do: %{wake | open: false, buffer: cut})}, true}
  end

  defp take_wake(state), do: {state, false}

  # The turn as one whose prompt Pi never took, which its run then records.
  defp unsent(state), do: put_in(state.turn[:unsent], true)

  defp busy_rejection?(reason) when is_binary(reason),
    do: String.contains?(String.downcase(reason), "already processing")

  defp busy_rejection?(%{"message" => message}), do: busy_rejection?(message)
  defp busy_rejection?(_reason), do: false

  # --- events --------------------------------------------------------------------

  # The prompt's acknowledgement: a refused prompt ends the turn.
  # The turn's prompt, turned back by a compaction: sent again once it ends, or
  # never, if the user stopped the turn meanwhile.
  defp event("response", %{"command" => "prompt", "success" => false} = event, state) do
    cond do
      # Pi is at work it started by itself, which HAL-C2 has not heard of yet: the
      # message waits for it to finish.
      busy_rejection?(event["error"]) and !Map.get(state.turn, :follow_up) and
          not state.interrupted ->
        turn = Map.put(state.turn, :follow_up, :sent)
        send_prompt(%{state | turn: turn}, turn, false)

      not compaction_rejection?(event["error"]) ->
        failure = detail(nonblank(event["error"]) || "Pi rejected the prompt.")
        # Work Pi did meanwhile may have been on the prompt, unless Pi was at its own.
        untouched? = not state.turn_active or state.turn[:follow_up] == :sent
        end_turn(if(untouched?, do: unsent(state), else: state), "failed", failure)

      state.interrupted ->
        end_turn(unsent(state), "interrupted", nil)

      true ->
        hold_rejected(%{state | prompt_held: :rejected})
    end
  end

  # Pi queued a message that follows the work it was at. It delivers the message only
  # once that work stops, and until it does what Pi does is still that work.
  defp event(
         "response",
         %{"command" => "prompt", "success" => true},
         %{turn: %{follow_up: :sent}} = state
       ),
       do: put_in(state.turn.follow_up, :queued)

  # Pi delivered the follow-up: its user message is the prompt's, so the work after it is
  # the turn's own (`HalC2.Orchestration.TurnWriter.ensure_item/5`). A message Pi
  # expanded (a `/skill:` command, a template) is not recognised, and the run is
  # confirmed as it completes instead.
  defp event(
         "message_start",
         %{"message" => %{"role" => "user"} = message},
         %{turn: turn} = state
       )
       when turn != nil do
    text = user_text(message["content"])

    if turn[:follow_up] in [:sent, :queued] and text == turn[:follow_up_message],
      do: put_in(state.turn.follow_up, :taken),
      else: steer_read(state, text)
  end

  defp event("message_start", %{"message" => %{"role" => "assistant"}}, state),
    do: %{state | message: state.message + 1}

  defp event("message_update", event, state) do
    state = live_usage(state, event["usage"] || get_in(event, ["message", "usage"]))

    case event["assistantMessageEvent"] do
      %{"type" => "text_delta", "delta" => delta} when is_binary(delta) ->
        native = "#{state.turn.ids.run}:message:#{state.message}"
        state |> ensure_item(native, :assistant) |> buffer(native, "text", delta)

      %{"type" => "thinking_delta", "delta" => delta} when is_binary(delta) ->
        native = "#{state.turn.ids.run}:thinking:#{state.message}"
        state |> ensure_item(native, :reasoning) |> buffer(native, "text", delta)

      _ ->
        state
    end
  end

  defp event("message_end", %{"message" => %{"stopReason" => "error"} = message}, state) do
    if state.failure,
      do: state,
      else: %{state | failure: model_failure(message["errorMessage"])}
  end

  # Pi aborted the turn itself (for an extension, a compaction or a session
  # replacement), not at the user's stop: the turn still reads as interrupted.
  defp event("message_end", %{"message" => %{"stopReason" => "aborted"}}, state),
    do: %{state | interrupted: true}

  defp event("tool_execution_start", %{"toolCallId" => id} = event, state) do
    {kind, fields} = tool_shape(event["toolName"], event["args"] || %{})

    # A tool run through another, as a script's calls are, sits inside the caller's entry.
    fields =
      case event["parentToolCallId"] do
        caller when is_binary(caller) ->
          caller = item_id(state.turn.ids, tool_native(state, caller))
          Map.put(fields, "parentItemId", caller)

        _ ->
          fields
      end

    state |> flush() |> ensure_item(tool_native(state, id), kind, fields)
  end

  # Pi's example subagent extension reports its tasks as the tool runs.
  defp event(
         "tool_execution_update",
         %{"toolCallId" => id, "toolName" => "subagent"} = event,
         state
       ) do
    state =
      if Map.has_key?(state.items, tool_native(state, id)),
        do: state,
        else: event("tool_execution_start", event, state)

    subagents(state, id, event["partialResult"], false)
  end

  defp event("tool_execution_end", %{"toolCallId" => id, "toolName" => "subagent"} = event, state) do
    state
    |> tool_end(id, event)
    |> subagents(id, event["result"], true)
    |> async_launched(id, AsyncSubagents.launched(event))
  end

  defp event("tool_execution_end", %{"toolCallId" => id} = event, state),
    do: tool_end(state, id, event)

  defp event("compaction_start", _event, state) do
    n = state.compactions + 1
    native = "compaction:#{state.turn.ids.provider_turn}:#{n}"

    state
    |> flush()
    |> Map.put(:compactions, n)
    |> Map.put(:compacting, true)
    # A compaction is Pi's own work, and may have begun before the prompt went
    # out (its start can arrive after the turn's): Pi may yet turn the prompt
    # back, so it is no proof Pi took it.
    |> ensure_item(native, :compaction, %{"driver" => "pi", "title" => "Compacting context..."},
      confirms: false
    )
  end

  defp event("compaction_end", event, state) do
    # An overflow can surface as a model error before Pi compacts and tries
    # again: that failure clears only when Pi says the compaction will retry.
    state = if event["willRetry"] == true, do: %{state | failure: nil}, else: state

    state =
      if Map.has_key?(
           state.items,
           "compaction:#{state.turn.ids.provider_turn}:#{state.compactions}"
         ),
         do: state,
         else: event("compaction_start", event, state)

    # Pi is done compacting, also when it started before this turn did.
    state = %{state | compacting: false}
    native = "compaction:#{state.turn.ids.provider_turn}:#{state.compactions}"
    result = if is_map(event["result"]), do: event["result"], else: %{}

    {status, title, summary} =
      cond do
        event["aborted"] == true ->
          {"cancelled", "Context compaction stopped", result["summary"]}

        # No result is a failed compaction; its reason, cut to 1,000 characters,
        # or a plain one when Pi gave none.
        is_binary(event["errorMessage"]) or not is_map(event["result"]) ->
          reason = nonblank(event["errorMessage"]) || "Pi context compaction failed."
          {"failed", "Context compaction failed", String.slice(reason, 0, 1_000)}

        true ->
          {"completed", "Context compacted", result["summary"]}
      end

    finish_item(state, native, status, fn entity ->
      entity
      |> Map.put("title", title)
      |> put_present("summary", summary)
      |> put_present("beforeTokenCount", result["tokensBefore"])
      |> put_present("afterTokenCount", result["estimatedTokensAfter"])
    end)
  end

  defp event("auto_retry_start", event, state) do
    attempt = max(1, event["attempt"] || 1)

    retry = %{
      "attempt" => attempt,
      "maxAttempts" => max(attempt, event["maxAttempts"] || attempt),
      "retryDelayMs" => max(0, event["delayMs"] || 0)
    }

    failure = provider_failure(event["errorMessage"] || "Pi provider request failed.", true)
    retry_item(state, "running", "Provider retry", failure, retry)
  end

  defp event("auto_retry_end", %{"success" => true} = event, state) do
    state = %{state | failure: nil}

    case state.retry do
      nil ->
        state

      %{failure: failure, retry: retry} ->
        retry = Map.put(retry, "attempt", event["attempt"] || retry["attempt"])
        retry_item(state, "completed", "Provider recovered", failure, retry)
    end
  end

  defp event("auto_retry_end", event, state) do
    message = event["finalError"] || "Pi auto-retry failed."
    attempt = max(1, event["attempt"] || 1)
    previous = (state.retry && state.retry.retry) || %{}

    retry = %{
      "attempt" => attempt,
      "maxAttempts" => previous["maxAttempts"] || attempt,
      "retryDelayMs" => previous["retryDelayMs"]
    }

    state = retry_item(state, "failed", "Provider error", provider_failure(message, false), retry)
    %{state | failure: message}
  end

  defp event("extension_error", event, state), do: extension_error(state, event)

  defp event("extension_ui_request", %{"id" => ui_id, "method" => method} = request, state) do
    at = request["expiresAt"]
    # Shown only as a wake is replayed, one may be past its limit already.
    if at && at <= System.system_time(:millisecond),
      do: state,
      else: dialog(method, ui_id, request, state)
  end

  # The work a turn took over settled before Pi took the message: Pi runs the message
  # next, as a run of its own, and the turn follows that.
  defp event("agent_settled", _event, %{turn: %{follow_up: :sent}} = state)
       when not state.interrupted,
       do: state

  # A settle while a steered compaction runs is owed until it answers.
  defp event("agent_settled", _event, %{compact_steer: from} = state) when from != nil,
    do: if(state.interrupted, do: settle(state), else: %{state | settled: true})

  # A steer Pi has not answered may have reached it after this settle, and start new
  # work: the turn waits for the answer (`steered/3`). An interrupted turn ends here.
  defp event("agent_settled", _event, %{compact: nil} = state) do
    if state.interrupted or
         (:gen_server.reqids_size(state.steers) == 0 and state.held_steers == []),
       do: settle(state),
       else: %{state | settled: true}
  end

  defp event(_type, _event, state), do: state

  # The text of a Pi message's content: a string, or its text blocks.
  defp user_text(content) when is_binary(content), do: content

  defp user_text(content) when is_list(content),
    do: for(%{"type" => "text", "text" => text} <- content, into: "", do: text)

  defp user_text(_content), do: nil

  defp tool_end(state, id, event) do
    native = tool_native(state, id)

    state =
      if Map.has_key?(state.items, native),
        do: state,
        else: event("tool_execution_start", event, state)

    %{kind: kind} = state.items[native]
    output = result_text(event["result"])

    images =
      if kind == :tool,
        do: ToolImages.store(%{}, result_content(event["result"]), state.thread_id),
        else: %{}

    # A Stop aborts in-flight tools, and Pi reports those as error ends: they
    # read as interrupted, matching the run, rather than failed.
    status =
      cond do
        event["isError"] == true and state.interrupted -> "interrupted"
        event["isError"] == true -> "failed"
        true -> "completed"
      end

    finish_item(state, native, status, fn entity ->
      case kind do
        :command ->
          exit_code =
            get_in(event, ["result", "details", "exitCode"]) ||
              get_in(event, ["result", "exitCode"]) ||
              get_in(event, ["result", "structuredContent", "exitCode"])

          entity
          |> Map.put("output", output)
          |> then(&if(is_integer(exit_code), do: Map.put(&1, "exitCode", exit_code), else: &1))

        :file ->
          # Pi's edit gives the change as a patch beside what it says; its write gives none.
          patch = get_in(event, ["result", "details", "patch"])
          diff = FileDiff.fields([FileDiff.patch(patch, %{path: entity["fileName"]})])

          Map.merge(
            entity,
            FileDiff.ended(
              status,
              output,
              if(status == "completed", do: diff),
              entity["fileName"]
            )
          )

        _ ->
          entity
          |> Map.put("output", output)
          |> Map.merge(images)
          |> then(&put_details(&1, get_in(event, ["result", "details"])))
      end
    end)
  end

  # Extension failures queued between turns, shown at the head of this turn.
  defp show_extension_errors(state) do
    Enum.reduce(
      state.extension_errors,
      %{state | extension_errors: []},
      &extension_error(&2, &1, confirms: false)
    )
  end

  # A failing extension is named in the work log: a failed entry titled after
  # the extension, saying during which step it failed and why. One kept from between
  # turns is the MC's to show, not Pi taking the prompt.
  defp extension_error(state, event, opts \\ []) do
    n = state.ext_errors + 1
    native = "extension-error:#{state.turn.ids.run}:#{n}"
    name = extension_name(event["extensionPath"])
    step = nonblank(event["event"])
    detail = nonblank(event["error"])

    message =
      [
        "#{name} failed#{if step, do: " during #{step}"}.",
        detail && String.slice(detail, 0, 2_000)
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join("\n\n")

    fields = %{"title" => name, "failure" => provider_failure(message, false)}

    state
    |> flush()
    |> Map.put(:ext_errors, n)
    |> ensure_item(native, :error, fields, opts)
    |> finish_item(native, "failed", &Map.merge(&1, fields))
  end

  # An extension is named by its file, or by its folder when the file is the
  # folder's entry point (`index`).
  defp extension_name(path) when is_binary(path) do
    parts =
      path
      |> String.replace("\\", "/")
      |> String.trim_trailing("/")
      |> String.split("/", trim: true)

    file = parts |> List.last() |> to_string() |> String.replace(~r/\.[^.]+$/, "")

    cond do
      file in ["", "index"] and length(parts) > 1 -> Enum.at(parts, -2)
      file == "" -> "Pi extension"
      true -> file
    end
  end

  defp extension_name(_path), do: "Pi extension"

  defp tool_native(state, id), do: "#{state.turn.ids.run}:tool:#{id}"

  defp tool_shape(name, args) when name in ["bash", "powershell"],
    do: {:command, %{"input" => args["command"] || "", "output" => ""}}

  defp tool_shape(name, args) when name in ["edit", "write"] do
    case args["path"] || args["file_path"] do
      path when is_binary(path) -> {:file, %{"fileName" => path}}
      _ -> {:tool, %{"toolName" => name, "input" => args}}
    end
  end

  defp tool_shape(name, args), do: {:tool, %{"toolName" => name || "tool", "input" => args}}

  # Pi's example subagent extension reports the tasks it handed out in its result's
  # details. Each shows as its own subagent entry, and none gets a child thread: Pi
  # runs them without a session. A result of another shape stays the tool's output.
  defp subagents(state, call, result, ended?) do
    case result do
      %{"details" => %{"results" => tasks}} when is_list(tasks) ->
        tasks
        |> Enum.with_index()
        |> Enum.reduce(state, fn {task, n}, state -> subagent(state, call, task, n, ended?) end)

      _ ->
        state
    end
  end

  defp subagent(state, call, %{"agent" => agent, "task" => prompt} = task, n, ended?)
       when is_binary(agent) and is_binary(prompt) do
    native = "#{tool_native(state, call)}:subagent:#{task["step"] || n}"

    state =
      ensure_item(state, native, :subagent, %{
        "origin" => "provider_native",
        "driver" => "pi",
        "providerInstanceId" => Entities.instance(state.turn.ids),
        "childThreadId" => nil,
        "title" => agent,
        "prompt" => prompt,
        "model" => if(is_binary(task["model"]), do: task["model"]),
        "result" => nil
      })

    %{node: node} = item = state.items[native]
    finished? = ended? or task["finished"] == true
    output = subagent_output(task)

    fields =
      if finished?,
        do: %{
          "subagentId" => node,
          "result" => if(output != "", do: String.slice(output, 0, 10_000))
        },
        else: %{"subagentId" => node, "progress" => String.slice(output, 0, 200)}

    fields = Map.reject(fields, &(&1 == {"progress", ""}))

    cond do
      item[:done] ->
        state

      finished? ->
        state
        |> finish_item(native, subagent_status(task), &Map.merge(&1, fields))
        |> put_in([Access.key!(:items), native, :done], true)

      # Pi reports every task with each update: one whose progress has not
      # changed is not written again.
      item[:shown] == fields ->
        state

      true ->
        commit(state, fn stream ->
          [Orchestration.upsert(stream, "turn-item", item.id, &Map.merge(&1, fields))]
        end)

        put_in(state.items[native][:shown], fields)
    end
  end

  defp subagent(state, _call, _task, _n, _ended?), do: state

  # The members of a run a turn's tool launched in the background, as the extension
  # reports them, also once that turn has ended. Its first report comes before the tool
  # ends (`AsyncSubagents`).
  defp async_launched(state, _call, nil), do: state

  defp async_launched(state, call, id) do
    run = %{ids: state.turn.ids, native: tool_native(state, call), members: %{}}

    state
    |> Map.update!(:async_runs, &Map.put_new(&1, id, run))
    |> async_run(id, state.async_latest[id])
  end

  defp async_snapshot(state, runs) do
    state = %{state | async_latest: runs}
    Enum.reduce(runs, state, fn {id, run}, state -> async_run(state, id, run) end)
  end

  defp async_run(state, id, reported)
       when reported == nil or not is_map_key(state.async_runs, id),
       do: state

  defp async_run(state, id, reported) do
    run = state.async_runs[id]

    members =
      Enum.reduce(reported.members, run.members, fn member, members ->
        Map.put(members, member.id, async_member(state, run, members[member.id], member))
      end)

    if reported.ended do
      # One it never got to, or gave no ending of its own, ends with it.
      for {_id, %{open: true} = member} <- members,
          do: end_item(state, member.item, member.node, "interrupted")

      %{state | async_runs: Map.delete(state.async_runs, id)}
    else
      put_in(state.async_runs[id].members, members)
    end
  end

  # Written only as it changes: a run reports all its members each time.
  defp async_member(_state, _run, %{shown: member} = shown, member), do: shown

  defp async_member(state, run, nil, member) do
    native = "#{run.native}:subagent:#{member.id}"
    # The launching turn's entry, whichever turn runs now, and none that turn's end closes.
    launching = %{state | turn: %{ids: run.ids}, items: %{}}

    fields = %{
      "origin" => "provider_native",
      "driver" => "pi",
      "providerInstanceId" => Entities.instance(run.ids),
      "childThreadId" => nil,
      "title" => member.agent,
      "prompt" => "",
      "model" => member.model,
      "result" => nil
    }

    %{items: %{^native => %{id: item, node: node}}} =
      ensure_item(launching, native, :subagent, fields, confirms: false)

    async_member(state, run, %{item: item, node: node, open: true, shown: nil}, member)
  end

  defp async_member(state, _run, %{item: item, node: node} = shown, member) do
    fields = %{"subagentId" => node, "title" => member.agent, "model" => member.model}
    open? = AsyncSubagents.open?(member.status)

    if open? do
      commit(state, fn stream ->
        at = Entities.now()
        # One started again has not completed.
        open = %{"status" => member.status, "completedAt" => nil}
        fields = fields |> Map.merge(open) |> Map.put("updatedAt", at)

        [
          Orchestration.upsert(stream, "turn-item", item, &Map.merge(&1, fields)),
          Orchestration.upsert(stream, "node", node, &Map.merge(&1, open))
        ]
      end)
    else
      end_item(state, item, node, member.status, &Map.merge(&1, fields))
    end

    %{shown | open: open?, shown: member}
  end

  defp subagent_status(%{"stopReason" => "aborted"}), do: "interrupted"
  defp subagent_status(%{"stopReason" => "error"}), do: "failed"
  defp subagent_status(%{"exitCode" => code}) when is_integer(code) and code != 0, do: "failed"
  defp subagent_status(_task), do: "completed"

  # What a subagent said last, or why it failed.
  defp subagent_output(task) do
    failed? =
      task["stopReason"] in ["error", "aborted"] or
        (is_integer(task["exitCode"]) and task["exitCode"] != 0)

    failure =
      if failed?,
        do: Enum.find([task["errorMessage"], task["stderr"]], &(is_binary(&1) and &1 != ""))

    failure ||
      (task["messages"] || [])
      |> List.wrap()
      |> Enum.reverse()
      |> Enum.find_value("", fn
        %{"role" => "assistant", "content" => content} ->
          case if(is_binary(content), do: content, else: result_text(%{"content" => content})) do
            "" -> nil
            text -> text
          end

        _ ->
          nil
      end)
  end

  defp result_text(%{"content" => content}) when is_list(content) do
    for(%{"type" => "text", "text" => text} <- content, do: text) |> Enum.join("\n")
  end

  defp result_text(_result), do: ""

  defp result_content(%{"content" => content}), do: content
  defp result_content(_result), do: nil

  # A tool's structured results, kept unless they are empty or too large to send
  # with the thread.
  @max_details_chars 64_000
  defp put_details(entity, details) when details in [nil, %{}, []], do: entity

  defp put_details(entity, details) do
    if byte_size(JSON.encode!(details)) <= @max_details_chars,
      do: Map.put(entity, "details", details),
      else: entity
  end

  defp provider_failure(message, retryable),
    do: %{
      "class" => "provider_error",
      "message" => message,
      "code" => nil,
      "retryable" => retryable
    }

  # A provider retry is one item per turn (`terminal-failure:<provider turn>`).
  defp retry_item(state, status, title, failure, retry) do
    native = "terminal-failure:#{state.turn.ids.provider_turn}"
    fields = %{"title" => title, "failure" => failure, "retry" => retry}
    state = state |> flush() |> ensure_item(native, :error, fields)
    state = %{state | retry: %{failure: failure, retry: retry}}

    if status == "running" do
      %{id: item_id} = state.items[native]
      at = Entities.now()

      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "turn-item",
            item_id,
            &Map.merge(&1, Map.merge(fields, %{"status" => "running", "updatedAt" => at}))
          )
        ]
      end)

      retrying(state, native)
    else
      finish_item(state, native, status, &Map.merge(&1, fields))
    end
  end

  # Pi attaches the message's usage to streaming updates; the meter moves when it changes.
  defp live_usage(%{context_window: window} = state, %{"totalTokens" => used} = usage)
       when is_integer(window) and window > 0 and is_integer(used) and used > 0 do
    if used == state.live_tokens do
      state
    else
      token_usage(
        state,
        %{
          "usedTokens" => used,
          "maxTokens" => window,
          "inputTokens" => usage["input"],
          "cachedInputTokens" => usage["cacheRead"],
          "outputTokens" => usage["output"]
        },
        :live
      )
      |> Map.put(:live_tokens, used)
    end
  end

  defp live_usage(state, _usage), do: state

  # `scope` is what Pi counted: `:live` one message's context while it streams,
  # `:session` the whole session's totals, every earlier turn's included.
  defp token_usage(state, usage, scope) do
    usage =
      usage
      |> Enum.reject(fn {_k, v} -> v == nil end)
      |> Map.new()
      |> Map.put("updatedAt", Entities.now())

    spent =
      max(
        usage["usedTokens"] || 0,
        Enum.sum([
          usage["inputTokens"] || 0,
          usage["cachedInputTokens"] || 0,
          usage["outputTokens"] || 0
        ])
      )

    if spent > 0 and is_map(state.turn), do: review_spent(state.thread_id, scope, spent)

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-turn",
          state.turn.ids.provider_turn,
          &Map.put(&1, "tokenUsage", usage)
        )
      ]
    end)

    state
  end

  # A review sandbox's budget (`HalC2.ReviewSandbox.spent/3` keeps each key's last
  # count): a session total replaces the last one and the live count it now includes,
  # so no turn is counted twice; the next turn's messages count on top of it.
  defp review_spent(thread_id, :live, spent),
    do: HalC2.ReviewSandbox.spent(thread_id, "live", spent)

  defp review_spent(thread_id, :session, spent) do
    HalC2.ReviewSandbox.spent(thread_id, "live", 0)
    HalC2.ReviewSandbox.spent(thread_id, "session", spent)
  end

  # --- extension dialogs ---------------------------------------------------------

  # A notice from an extension shows as a notice in the thread, not folded
  # into the tool calls: its `origin` tells clients it stands on its own,
  # apart from the progress notices they count in an activity group.
  defp dialog("notify", ui_id, request, state) do
    native = "#{state.turn.ids.run}:ui:#{ui_id}"
    message = request["message"] || request["title"] || ""

    # Pi's own default is a notification that only informs. A client from before `tone`
    # fails to read a thread with a `level` it does not know, and it knows only "error".
    severity =
      case request["notifyType"] do
        "error" -> %{"level" => "error"}
        "warning" -> %{"tone" => "warning"}
        _ -> %{"tone" => "info"}
      end

    fields =
      Map.merge(severity, %{"title" => message, "message" => message, "origin" => "extension"})

    state
    |> flush()
    |> ensure_item(native, :notice, fields)
    |> finish_item(native, "completed", &Map.merge(&1, fields))
  end

  # HAL-C2's extension asks before a tool the access mode does not allow.
  defp dialog("confirm", ui_id, request, state) do
    title = request["title"] || ""
    message = request["message"]
    key = grant_key(title, message)

    if key != nil and MapSet.member?(state.allowed, key) do
      ui_reply(state, ui_id, %{"confirmed" => true})
      state
    else
      kind = if title =~ ~r/^Allow (edit|write)\?$/, do: "file-change", else: "command"
      prompt = String.slice(if(message in [nil, ""], do: title, else: message), 0, 4_000)
      native = "#{state.turn.ids.run}:ui:#{ui_id}"

      {state, request_id} =
        open_request(flush(state), native, kind, prompt, nil, %{"title" => title})

      await_answer(state, request_id, {:confirm, ui_id, key}, request)
    end
  end

  defp dialog(method, ui_id, request, state) when method in ["select", "input", "editor"] do
    native = "#{state.turn.ids.run}:ui:#{ui_id}"
    title = nonblank(request["title"]) || "Question"

    options =
      case method do
        "select" ->
          for option <- request["options"] || [] do
            label = if option in [nil, ""], do: "Empty value", else: option
            %{"label" => label, "description" => nonblank(option) || label, "value" => option}
          end

        _ ->
          [
            %{
              "label" => "Submit empty value",
              "description" => "Send an empty string to the extension.",
              "value" => ""
            }
          ]
      end

    # What the question reads, and its header: a message or a placeholder is
    # the question under the title; with only a title to say, the title is the
    # question, once, under a plain "Question" header.
    message = nonblank(request["message"])
    placeholder = nonblank(request["placeholder"])

    {header, text} =
      cond do
        message -> {title, message}
        placeholder -> {title, placeholder}
        true -> {"Question", title}
      end

    # An editor dialog's current text is the answer's starting point, whole and
    # exactly as Pi sent it (`initialAnswer`). It is also quoted with the question,
    # cut to 2,000 characters, for a client that does not prefill its composer.
    prefill = if method == "editor", do: request["prefill"]
    shown = nonblank(prefill)

    text =
      if shown,
        do: text <> "\n\nCurrent value:\n" <> String.slice(shown, 0, 2_000),
        else: text

    question = %{"id" => native, "header" => header, "question" => text, "options" => options}

    question =
      if method == "editor",
        do: Map.put(question, "initialAnswer", if(is_binary(prefill), do: prefill, else: "")),
        else: question

    {state, request_id} = open_question(flush(state), native, [question])
    await_answer(state, request_id, {:question, ui_id, native}, request)
  end

  defp dialog(_method, _ui_id, _request, state), do: state

  # What a remembered "always allow" covers: a dialog with this title and message, to
  # the last character, however much of it the card shows. HAL-C2's extension puts the
  # tool in the title and names its whole input in the message. One from an earlier
  # HAL-C2, in a Pi that outlived its MC, cut the message to 4,000 UTF-16 units instead:
  # a message of that length may stand for many calls, so it is never remembered (nil).
  defp grant_key(title, message) do
    if is_binary(message) and utf16_length(message) == 4_000,
      do: nil,
      else: :crypto.hash(:sha256, :erlang.term_to_binary({title, message}))
  end

  defp utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

  defp await_answer(state, request_id, waiting, request) do
    state = %{state | requests: Map.put(state.requests, request_id, waiting)}

    case request["expiresAt"] do
      nil ->
        state

      at ->
        expire_at(request_id, at)
        %{state | expiries: Map.put(state.expiries, request_id, at)}
    end
  end

  # Pi answers a dialog with a `timeout` (ms) by itself once it is up. The longest is
  # that of a JavaScript timer.
  defp put_expiry(%{"timeout" => ms} = event) when ms in 1..2_147_483_647,
    do: Map.put(event, "expiresAt", System.system_time(:millisecond) + ms)

  defp put_expiry(event), do: Map.delete(event, "expiresAt")

  defp expire_at(request_id, at) do
    wait = max(at - System.system_time(:millisecond), 0)
    Process.send_after(self(), {:dialog_expired, request_id, at}, wait)
  end

  defp forget_expiry(state, request_id),
    do: %{state | expiries: Map.delete(state.expiries, request_id)}

  defp ui_reply(state, ui_id, reply),
    do: Connection.notify(state.conn, "extension_ui_response", Map.put(reply, "id", ui_id))

  # A user's answer: one Pi did not get leaves its request open to be sent again.
  defp deliver_ui(state, ui_id, reply) do
    case state.conn &&
           Connection.deliver(state.conn, "extension_ui_response", Map.put(reply, "id", ui_id)) do
      :ok -> :ok
      _ -> {:error, "Pi did not get the answer. Send it again."}
    end
  end

  defp answer([value | _]), do: answer(value)
  defp answer(value) when is_binary(value), do: value
  defp answer(_value), do: nil

  defp cancel_requests(state) do
    Enum.reduce(state.requests, %{state | requests: %{}, expiries: %{}}, fn {request_id, request},
                                                                            state ->
      ui_id = elem(request, 1)
      ui_reply(state, ui_id, %{"cancelled" => true})
      resolve_request(state, request_id, nil, "cancelled")
    end)
  end

  # --- end of turn -----------------------------------------------------------------

  # Pi's answer to a steer, which its caller hears. One it took joins the running work,
  # or starts new work that settles after this answer, so the refusals held for that
  # settle are heard now, while the turn runs. One it refused starts nothing, so a settle
  # that waited on it alone ends the turn now, before the caller hears the refusal: it
  # finds the turn over and sends the message on its own (`HalC2.Orchestration`). A
  # refusal while the settle waits on other steers is held until they are answered, and
  # a steer Pi exited without answering until its exit ends the turn (`:EXIT`).
  # A steer Pi turned back for a compaction waits for it to end, then goes again;
  # in a stopped turn it stays unsent, in that turn.
  defp steered(state, from, {:reply, {:error, reason}} = reply, steer) do
    cond do
      steer == nil or state.turn == nil or not compaction_rejection?(reason) ->
        steered(state, from, reply)

      state.interrupted ->
        GenServer.reply(from, :ok)
        announce_unread(state, [steer.text])

      true ->
        hold_rejected(%{state | held_steers: state.held_steers ++ [{from, steer}]})
    end
  end

  defp steered(state, from, reply, _steer), do: steered(state, from, reply)

  defp steered(state, from, reply) do
    {answer, gone?} =
      case reply do
        {:reply, {:ok, _}} -> {:ok, false}
        {:reply, {:error, :closed}} -> {{:error, "Pi exited"}, true}
        {:reply, {:error, %{"exitCode" => _}}} -> {{:error, "Pi exited"}, true}
        {:reply, {:error, reason}} -> {{:error, format(reason)}, false}
        # The connection itself is gone.
        {:error, _down} -> {{:error, "Pi exited"}, true}
      end

    held? =
      state.turn != nil and
        (gone? or (state.settled and :gen_server.reqids_size(state.steers) > 0))

    cond do
      answer == :ok ->
        GenServer.reply(from, :ok)
        refusals(%{state | settled: false})

      held? ->
        %{state | refused: [{from, answer} | state.refused]}

      true ->
        state = settle_held(state)
        # A turn the user stopped keeps the message, as `unanswered/2` keeps an
        # unanswered steer's: an error here would find the run interrupted (the
        # settle above may have recorded it) and send the message on its own.
        GenServer.reply(from, if(state.interrupted, do: :ok, else: answer))
        state
    end
  end

  # A steer Pi has not answered in its budget is answered `:held`, as a Codex steer
  # whose answer is late is (`HalC2.RuntimeSteer`): Pi still holds it and may act on
  # it, so its message is the turn's, though nobody heard it taken. A settle that
  # waited on it alone ends the turn now, and Pi's late answer is a late steer's
  # (`late_steered/3`). Unlike an answered steer (`steered/3`), a timed-out
  # one does not clear `settled` or release the held refusals while other steers are
  # still out. Dropping it here also abandons its entry in the connection's pending
  # map (and the `send_request` monitor on it) until Pi answers or its process
  # exits — one entry per timed-out steer for the connection's lifetime, the same
  # deliberate cost the ACP runtime spells out above its `answer/3`. An answer
  # proves Pi took the steer into work that settles again; a timeout proves
  # nothing, so the owed settle stays. The held refusals then hear
  # once the last steer out resolves (each bounded by its own answer timer, an
  # answer, or Pi's exit), which is the first moment it is known whether the turn
  # ended — releasing them sooner would tell a declined steer's sender it was
  # refused while the run still shows active, and it would not be sent on its own.
  defp steer_timeout(state, from) do
    {late, others} =
      state.steers
      |> :gen_server.reqids_to_list()
      |> Enum.split_with(&match?({_, {^from, _, _}}, &1))

    if late == [] do
      state
    else
      GenServer.reply(from, :held)

      steers =
        for {request, label} <- others,
            reduce: :gen_server.reqids_new(),
            do: (steers -> :gen_server.reqids_add(request, label, steers))

      settle_held(%{state | steers: steers, late_steers: add_late(state, late)})
    end
  end

  # The running turn's steers `requests` (`steers` entries) as late ones.
  defp add_late(%{turn: %{ids: %{run: run}}} = state, requests) do
    for {request, {_from, _timer, %{text: text} = steer}} <- requests,
        is_binary(text),
        reduce: state.late_steers do
      late -> :gen_server.reqids_add(request, {run, text, Map.get(steer, :sent, text)}, late)
    end
  end

  defp add_late(state, _requests), do: state.late_steers

  defp settle_held(state) do
    if state.turn != nil and state.settled and :gen_server.reqids_size(state.steers) == 0 and
         state.held_steers == [],
       do: settle(state),
       else: state
  end

  # The turn's entries from Pi's listing since the turn started: `{:ok, user,
  # retained}`. `user` is the turn's first user entry, `:none` when the turn left
  # nothing on Pi's branch, or `:unknown`. `get_entries` lists in the order
  # entries were written, abandoned branches included, so the turn is the walk
  # from the new leaf up its parents to where the turn started. A walk that never
  # gets there means the turn moved Pi's leaf back (an extension's `navigateTree`):
  # `retained` then lists every user entry still on Pi's branch, from a walk of the
  # whole session to its root. A session switched away has no old leaf in its
  # tree, so is not a rewind. A Pi listing entries without parents is read in order.
  defp turn_entries(state, entries, head) do
    if Enum.all?(entries, &Map.has_key?(&1, "parentId")) do
      case walk(index(entries), head, state.leaf) do
        :loop ->
          :error

        {:reached, seen, users} ->
          {:ok, turn_user(seen, users), nil}

        {:left, seen, users} ->
          {:ok, turn_user(seen, users), retained(state, head)}
      end
    else
      user = Enum.find(entries, &(get_in(&1, ["message", "role"]) == "user"))
      {:ok, if(user, do: user["id"], else: :unknown), nil}
    end
  end

  defp turn_user(_seen, [user | _]), do: user
  defp turn_user(0, []), do: :none
  defp turn_user(_seen, []), do: :unknown

  defp retained(%{leaf: nil}, _head), do: nil

  defp retained(state, head) do
    with {:ok, %{"entries" => entries}} when is_list(entries) <- call(state, "get_entries", %{}),
         index = index(entries),
         true <- Map.has_key?(index, state.leaf),
         {:reached, _seen, users} <- walk(index, head, nil) do
      MapSet.new(users)
    else
      _ -> nil
    end
  end

  defp index(entries), do: Map.new(entries, &{&1["id"], &1})

  # Walks Pi's tree from `id` up its parents until `stop`: `{:reached | :left,
  # entries passed, their user entries oldest first}`, or `:loop` for a parent
  # chain that loops (corrupted session data).
  defp walk(index, id, stop, seen \\ MapSet.new(), users \\ [])

  defp walk(_index, stop, stop, seen, users), do: {:reached, MapSet.size(seen), users}

  defp walk(index, id, stop, seen, users) do
    case index do
      %{^id => entry} ->
        if MapSet.member?(seen, id) do
          :loop
        else
          users = if get_in(entry, ["message", "role"]) == "user", do: [id | users], else: users
          walk(index, entry["parentId"], stop, MapSet.put(seen, id), users)
        end

      _ ->
        {:left, MapSet.size(seen), users}
    end
  end

  # Pi moved its conversation back by itself: the finished runs on this provider
  # thread whose turns are no longer on Pi's branch become `rolled_back`, and their
  # checkpoints `stale`, as a revert leaves them (`HalC2.Orchestration.Rollback`);
  # the files stay as they are. A run whose place in Pi's session was never learned
  # goes with everything after the last run Pi kept; one that left nothing there (a
  # command) goes only from after the first run Pi dropped. The turn that rewound stays.
  defp retire_rewound(stream, ids, retained) do
    turns =
      for turn <- HalC2.StreamState.list(stream, "provider-turn"),
          turn["providerThreadId"] == ids.provider_thread,
          into: %{},
          do:
            {turn["ordinal"],
             case turn["nativeTurnRef"] do
               nil -> :none
               ref -> ref["nativeId"] || :unknown
             end}

    settled =
      for run <- HalC2.StreamState.list(stream, "run"),
          run["id"] != ids.run,
          run["status"] in ~w(completed failed interrupted),
          Map.has_key?(turns, run["ordinal"]),
          do: {run, turns[run["ordinal"]]}

    ordinals = fn keep? ->
      for {run, native} <- settled, is_binary(native), keep?.(native), do: run["ordinal"]
    end

    kept = Enum.max(ordinals.(&(&1 in retained)), fn -> 0 end)
    dropped = Enum.min(ordinals.(&(&1 not in retained)), fn -> :infinity end)

    off =
      for {run, native} <- settled,
          off_branch?(native, run["ordinal"], {kept, dropped, retained}),
          do: run

    off_ids = MapSet.new(off, & &1["id"])
    at = Entities.now()
    rolled_back = &Map.merge(&1, %{"status" => "rolled_back", "completedAt" => at})

    stale =
      for checkpoint <- HalC2.StreamState.list(stream, "checkpoint"),
          checkpoint["status"] == "ready",
          checkpoint["runId"] in off_ids,
          do:
            Orchestration.upsert(
              stream,
              "checkpoint",
              checkpoint["id"],
              &Map.put(&1, "status", "stale")
            )

    stale ++
      Enum.flat_map(off, fn run ->
        [
          Orchestration.upsert(stream, "run", run["id"], rolled_back),
          run["rootNodeId"] &&
            Orchestration.upsert(stream, "node", run["rootNodeId"], rolled_back)
        ]
      end)
  end

  # `dropped` is `:infinity` when Pi dropped no run of a known place: a number is
  # less than any atom.
  defp off_branch?(:none, ordinal, {_kept, dropped, _retained}), do: ordinal > dropped
  defp off_branch?(:unknown, ordinal, {kept, _dropped, _retained}), do: ordinal > kept
  defp off_branch?(native, _ordinal, {_kept, _dropped, retained}), do: native not in retained

  # The held refusals' callers hear them, once the turn ended or runs on — except
  # from a turn the user stopped, whose callers hear `:ok` so their messages stay
  # in the stopped turn instead of being sent on their own (`unanswered/2`).
  defp refusals(state) do
    for {from, answer} <- Enum.reverse(state.refused),
        do: GenServer.reply(from, if(state.interrupted, do: :ok, else: answer))

    %{state | refused: []}
  end

  # The session's entries since the turn started name the turn (its user message)
  # and the conversation's new head; the session's stats give its context usage.
  # A turn that moved Pi's leaf off the branch it started on (an extension's
  # `navigateTree`) retires the runs Pi no longer has (`retire_rewound/3`).
  defp settle(state) do
    ids = state.turn.ids
    driver = ids.driver

    state =
      with {:ok, %{"entries" => entries} = data} when is_list(entries) <-
             call(state, "get_entries", %{"since" => state.leaf}),
           head = data["leafId"],
           {:ok, user, retained} <- turn_entries(state, entries, head) do
        # The head is where the next turn's messages start: a fork from this turn
        # is cut at the first user message after it. A turn that left nothing on
        # Pi's branch has no native turn: a rewind past it needs no fork.
        turn_refs =
          %{
            "nativeTurnRef" =>
              case user do
                :none -> nil
                id when is_binary(id) -> Entities.provider_ref(id, driver)
                _ -> :keep
              end,
            "nativeHeadRef" => head && Entities.provider_ref(head, driver)
          }
          |> Map.reject(fn {key, ref} -> ref == :keep or (key == "nativeHeadRef" and !ref) end)

        commit(state, fn stream ->
          [
            turn_refs != %{} &&
              Orchestration.upsert(
                stream,
                "provider-turn",
                ids.provider_turn,
                &Map.merge(&1, turn_refs)
              ),
            head &&
              Orchestration.upsert(
                stream,
                "provider-thread",
                ids.provider_thread,
                &Map.put(&1, "nativeConversationHeadRef", Entities.provider_ref(head, driver))
              )
            | if(retained, do: retire_rewound(stream, ids, retained), else: [])
          ]
        end)

        %{state | leaf: head || state.leaf}
      else
        _ -> state
      end

    state =
      case session_stats(state.conn) do
        {:ok, %{"contextUsage" => %{"tokens" => used, "contextWindow" => window}} = stats}
        when is_integer(used) and is_integer(window) and window > 0 ->
          totals = stats["tokens"] || %{}

          token_usage(
            state,
            %{
              "usedTokens" => used,
              "maxTokens" => window,
              "inputTokens" => totals["input"],
              "cachedInputTokens" => totals["cacheRead"],
              "outputTokens" => totals["output"]
            },
            :session
          )

        _ ->
          state
      end

    cond do
      state.interrupted -> end_turn(state, "interrupted", nil)
      state.failure -> end_turn(state, "failed", state.failure)
      true -> end_turn(state, "completed", nil)
    end
  catch
    :exit, _ ->
      # A Pi that is gone leaves the turn to its connection's exit, already on its way
      # here, which says how it ended (`:EXIT`).
      cond do
        is_pid(state.conn) and not Process.alive?(state.conn) -> state
        state.interrupted -> end_turn(state, "failed", "Pi process was stopped.")
        true -> end_turn(state, "failed", "Pi process exited unexpectedly.")
      end
  end

  # Pi can be too busy to answer in time, a session's compaction right after the turn say:
  # the turn then ends as it did, without its usage.
  defp session_stats(conn) do
    Connection.call(conn, "get_session_stats", %{}, @stats_ms)
  catch
    :exit, {:timeout, _} -> :timeout
  end

  # A turn that ends while its prompt still waits on a compaction ends without Pi having
  # taken it.
  defp end_turn(state, status, failure) do
    state = if state.prompt_held, do: unsent(state), else: state

    state =
      state
      |> announce_stop_unread([])
      |> flush()
      |> close_open_items(status)
      |> cancel_requests()

    # Nothing waits for a turn that ended: what Pi never read is in its notice.
    mark_steers(state, for({_, id} <- Map.get(state.turn, :waiting_steers, []), do: id), false)
    finish(state, status, failure)
    state = refusals(state)
    state = answer_compact_steer(state, status)

    state =
      answer_held_steers(
        state,
        if(status == "interrupted", do: :ok, else: {:error, "the turn ended"})
      )

    state = keep_late(state, status)

    %{
      state
      | turn: nil,
        items: %{},
        steers: unanswered(state.steers, status),
        settled: false,
        stop_waits: false,
        prompt_held: false,
        compact: nil,
        compact_steer: nil,
        # A compaction this turn saw start is over or abandoned with it: its
        # late end lands between turns or is dropped, and must not keep
        # the next turn's checks thinking Pi still compacts.
        compacting: false,
        # A compaction still out when its turn ends is abandoned: Pi
        # finishes it anyway, and its late events are dropped on arrival
        # (`handle_info` for notifications) while its task is out, so they
        # show in no later turn.
        abandoned_compacts:
          if(state.compact,
            do: MapSet.put(state.abandoned_compacts, state.compact),
            else: state.abandoned_compacts
          )
    }
  end

  # A steered compaction still running when its turn ends (Pi's `abort` does
  # not stop a compaction): its caller hears what an unanswered steer hears,
  # and the task's late result falls into the catch-all. Pi still finishes
  # the compaction and emits its events; `end_turn/3` keeps its task ref as
  # abandoned so those are dropped while it is out, and its reply (or
  # `:DOWN`) forgets it. Nothing of it leaks into the next turn.
  defp answer_compact_steer(%{compact_steer: nil} = state, _status), do: state

  defp answer_compact_steer(state, status) do
    GenServer.reply(
      state.compact_steer,
      if(status == "interrupted", do: :ok, else: {:error, "the turn ended"})
    )

    state
  end

  # Steers whose turn ended before Pi answered them: their callers hear the turn is
  # gone, and send the message on its own. A turn the user stopped is the exception:
  # the message was handed to Pi for that turn, so it stays in the stopped turn,
  # unanswered — sending it on its own would start new work the moment the user
  # asked for none. (Before the steer was a tracked request it had already been
  # answered `:ok` when an interrupt landed, and stayed the same way.)
  defp unanswered(steers, status) do
    answer = if status == "interrupted", do: :ok, else: {:error, "the turn ended"}

    for {_request, {from, timer, _steer}} <- :gen_server.reqids_to_list(steers) do
      Process.cancel_timer(timer)
      GenServer.reply(from, answer)
    end

    :gen_server.reqids_new()
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_n), do: nil

  defp format(reason) when is_binary(reason), do: detail(reason)
  defp format(%{"message" => message}) when is_binary(message), do: detail(message)
  defp format(reason), do: detail(ProviderEnding.words(reason))

  @detail_chars 200

  # A failure Pi explains at length, cut to what a banner can show.
  defp detail(text) do
    if String.length(text) > @detail_chars,
      do: String.slice(text, 0, @detail_chars) <> "…",
      else: text
  end

  # A model error with no reason of its own, and a model at capacity, in the
  # words the thread's error banner reads.
  defp model_failure(message) do
    case nonblank(message) do
      nil ->
        "Pi reported a model error."

      message ->
        if String.contains?(String.downcase(message), "at capacity"),
          do: "Provider overloaded: #{message}",
          else: message
    end
  end

  defp nonblank(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp nonblank(_value), do: nil
end
