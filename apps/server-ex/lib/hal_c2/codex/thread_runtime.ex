defmodule HalC2.Codex.ThreadRuntime do
  @moduledoc """
  Runs one thread's Codex turns through `codex app-server` and writes them into the
  thread's log.

  The process owns the app-server connection for its thread. A turn starts with
  `thread/start` (or `thread/resume` for a thread Codex already knows) and
  `turn/start`; the app-server's notifications then become entity patches.
  Streamed text and command output are written as appends (`HalC2.Orchestration.TurnWriter`),
  so a long answer costs its new bytes, not its whole length, per update.

  A command Codex leaves running in a background terminal (unified exec) when its turn
  completes keeps its item running after the turn: the thread lists it as background
  work (`HalC2.Projection.BackgroundWork`), which keeps the idle reaper from stopping
  the app-server that runs it. Codex's late `item/completed` for it ends the item. An
  interrupted turn, or a stop between turns, terminates those terminals
  (`thread/backgroundTerminals/terminate`) along with the turn's own commands, which
  Codex leaves running when it interrupts; the app-server exiting or being released
  ends them too.
  """

  use GenServer, restart: :temporary

  require Logger

  import HalC2.Orchestration.TurnWriter

  alias HalC2.Codex.{Allowances, GeneratedImages, Goals, TurnUsage}
  alias HalC2.Orchestration

  alias HalC2.Orchestration.{
    AppliedModel,
    ContinuationRetry,
    Entities,
    FileDiff,
    TurnWatch,
    UnreadSteers,
    Unrecorded,
    UserFacingErrors
  }

  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderEnding
  alias HalC2.PullRequests.GitHub
  alias HalC2.Subprocess.Durable

  @state_version 4

  # The steer's two budgets, one source so their ordering cannot drift: the
  # handler's nested `turn/steer` call (`steer_call_timeout/0`, passed
  # explicitly rather than left to `Connection.call`'s default) and the outer
  # steer call's default above it. See `steer_call/3`.
  @steer_call_timeout_ms 30_000
  @steer_timeout_ms @steer_call_timeout_ms + 5_000

  # How long after the user's stop of a command its end is that stop's doing.
  @command_stop_ms 10_000

  # How long Codex may take to read the workspace's configuration (`configured/3`).
  @config_read_ms 5_000

  # How long Codex waits, from a thread's opening, for its MCP servers to start, unless its
  # configuration says; its own default is one second. A slower server's tools join a later turn.
  @mcp_startup_grace_ms 10_000

  # runtimeMode -> {approvalPolicy, approvalsReviewer, sandboxPolicy type}. Auto lets Codex's own reviewer answer what it would ask the user.
  @runtime_policies %{
    "approval-required" => {"untrusted", "user", "readOnly"},
    "auto-accept-edits" => {"on-request", "user", "workspaceWrite"},
    "auto" => {"on-request", "auto_review", "workspaceWrite"},
    "full-access" => {"never", "user", "dangerFullAccess"}
  }

  def driver, do: "codex"

  @spec start_turn(String.t(), map) :: :ok | :provider_updating
  def start_turn(thread_id, turn),
    do: thread_id |> ensure() |> GenServer.call({:start_turn, turn}, 60_000)

  @doc """
  Has Codex archive the conversation of a thread at rest, whose runtime is about to be
  released. The next turn brings it back, in this runtime or a new one (`unarchive/2`).
  """
  def archive(thread_id) do
    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, thread_id),
        do: GenServer.call(pid, :archive, 15_000)

    :ok
  end

  @queued_stop "Codex did not start the queued turn within 10 seconds; Stop could not be delivered."
  @leftover_running UserFacingErrors.turn_failure(:previous_turn_active)
  # How `managed_refusal/1` begins, by which `unsent/1` knows it.
  @managed_policy "its managed requirements policy"

  # The steps of starting a turn a failure names (`TurnWriter.start_failure/2`).
  @start_steps [:open_session, :resume_thread, :turn_start]

  @spec interrupt(String.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def interrupt(thread_id, run_id) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] ->
        # A turn Codex has not started yet keeps this call queued in the runtime
        # behind its start: it is delivered as soon as the turn starts, and a turn
        # that never starts fails the stop rather than holding it forever. The
        # queued call carries an id the runtime checks, so a timed-out stop is
        # not delivered late after all. Time the runtime spends waiting on the store
        # is not counted (`HalC2.RuntimeStop`), so only Codex's own delay fails it, up
        # to the stop's try in Effects: the stop is cancelled before the try is given
        # up, so one Effects tries again is never also delivered by the earlier try.
        id = System.unique_integer([:positive])
        budget = Application.get_env(:hal_c2, :codex_interrupt_timeout_ms, 10_000)

        try do
          HalC2.RuntimeStop.call(pid, {:interrupt, run_id, id}, budget)
        catch
          :exit, _ -> {:error, "no active Codex turn in this thread"}
        else
          :held ->
            now = System.monotonic_time(:millisecond)

            cancelled =
              :persistent_term.get({__MODULE__, :cancelled_stops}, %{})
              |> Enum.filter(fn {_id, at} -> is_integer(at) and now - at < 60_000 end)
              |> Map.new()
              |> Map.put(id, now)

            HalC2.PersistentTerm.put({__MODULE__, :cancelled_stops}, cancelled)
            {:error, @queued_stop}

          answer ->
            answer
        end

      [] ->
        {:error, "no active Codex turn in this thread"}
    end
  end

  @doc """
  Adds a message (`%{text, attachments}`) to the running turn of `run_id` (`turn/steer`).

  When Codex refuses, whatever it said before refusing (a `turn/completed`, say) is
  applied before this returns, so the caller sees whether the turn is still running.
  `:held` when the runtime did not answer in time and may still take it.
  Non-timeout exits (the runtime stopping mid-call, its nested provider call
  timing out) propagate: the caller must treat them as a refusal. See
  `HalC2.RuntimeSteer`.
  """
  @spec steer(String.t(), String.t(), map) :: :ok | :held | {:error, String.t()}
  def steer(thread_id, run_id, message) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] -> steer_call(pid, run_id, message)
      [] -> {:error, "no running turn"}
    end
  end

  @doc false
  # The outer steer call's budget. Its default is derived above
  # `steer_call_timeout/0` (see the module attributes), so the two stay
  # ordered; an env override below the inner budget reorders them on purpose
  # (tests timeout a steer quickly that way).
  def steer_timeout,
    do: Application.get_env(:hal_c2, :codex_steer_timeout_ms, @steer_timeout_ms)

  @doc false
  # The handler's nested `turn/steer` budget, passed explicitly at the call.
  def steer_call_timeout, do: @steer_call_timeout_ms

  # `HalC2.RuntimeSteer` owns which timeout means held. The handler blocks in
  # a nested `Connection.call` on the inner budget, so the outer defaults
  # above it: with equal budgets the outer deadline — started strictly before
  # the handler starts the inner call — would always win, and a provider that
  # never answers `turn/steer` would be reported as a delivery. Ordered this
  # way, a promptly started handler whose provider hangs is decided by the
  # inner exit (a refusal), while a steer stuck behind mailbox backlog past
  # the outer budget still falls through to `:ok`. A refusal is always the
  # refusal: settling the runtime so the caller sees whether the turn still
  # runs is best-effort, and a settle that itself times out or finds the
  # runtime gone must not turn it into a delivery. The two budgets stack: a
  # wedged runtime blocks the dispatching process for the steer budget plus
  # the settle budget (35s + 30s by default) before the sender hears the
  # refusal, so tune them together, not one in isolation.
  defp steer_call(pid, run_id, message) do
    timeout = steer_timeout()

    with {:error, _} = error <- HalC2.RuntimeSteer.call(pid, run_id, message, timeout) do
      # Notifications that preceded the refusal sit in the runtime's mailbox ahead
      # of this call.
      settle(pid)
      error
    end
  end

  defp settle(pid) do
    timeout = Application.get_env(:hal_c2, :codex_steer_settle_timeout_ms, 30_000)
    GenServer.call(pid, :settle, timeout)
  catch
    :exit, _ -> :ok
  end

  @doc """
  Answers a prompt: an approval's `%{"decision" => ProviderApprovalDecision}` (with
  `"byAgent" => true` when an agent decided it), questions' `%{"answers" => answers}`, or
  `%{"dismissed" => true}`.
  """
  @spec respond(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def respond(thread_id, request_id, response) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] -> HalC2.RuntimeRespond.call(pid, request_id, response)
      [] -> {:error, "no pending request"}
    end
  end

  @doc """
  The thread's access changed: what the user always allowed this session
  (`HalC2.Codex.Allowances`) ends at once, in a running turn too. Codex itself takes the
  mode with the next turn. Sent without waiting: a busy Codex must not hold up the switch.
  """
  @spec set_runtime_mode(String.t(), String.t()) :: :ok
  def set_runtime_mode(thread_id, _mode) do
    with registry when registry != nil <- Process.whereis(HalC2.Codex.Registry),
         [{pid, _}] <- Registry.lookup(HalC2.Codex.Registry, thread_id),
         do: send(pid, :runtime_mode_set)

    :ok
  end

  @doc "Drops the last `drop` turns of the thread's Codex conversation (`thread/rollback`)."
  @spec rollback(String.t(), map) :: {:ok, map} | {:error, String.t()}
  def rollback(thread_id, plan),
    do: thread_id |> ensure() |> GenServer.call({:rollback, plan}, 60_000)

  @doc false
  @spec mcp_origin_run_id(String.t(), String.t() | nil, map | nil) ::
          {:ok, String.t()}
          | {:candidates, [String.t()]}
          | {:ambiguous, [String.t()]}
          | :none
  def mcp_origin_run_id(thread_id, tool_name, arguments) do
    if Process.whereis(HalC2.Codex.Registry) do
      case Registry.lookup(HalC2.Codex.Registry, thread_id) do
        [{pid, _}] -> GenServer.call(pid, {:mcp_origin_run_id, tool_name, arguments}, 15_000)
        [] -> :none
      end
    else
      :none
    end
  catch
    :exit, _ -> :none
  end

  @doc """
  `provider.uploadFeedback`: sends Codex a bug report with its logs for this
  thread's provider thread. Needs the thread's session to be running.
  """
  def upload_feedback(thread_id, reason) do
    gone = {:error, "The provider session is no longer running. Send a message first."}

    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      # A session that stopped after the lookup, however it stopped, is as gone as one
      # the lookup did not find. One that is only slow still exits the caller.
      [{pid, _}] ->
        Orchestration.session_call(
          fn -> GenServer.call(pid, {:upload_feedback, reason}, 60_000) end,
          gone
        )

      [] ->
        gone
    end
  end

  @doc """
  The user is stopping the command with Codex's item id `command` by a signal to its
  process (`stop` is `:sent`, told before the signal), or that signal did not reach it
  (`:failed`). Codex is not woken with the end of a command the user stopped.
  """
  def command_stop(command, stop) when stop in [:sent, :failed] do
    for pid <- Registry.select(HalC2.Codex.Registry, [{{:_, :"$1", :_}, [], [:"$1"]}]),
        do: send(pid, {:command_stop, command, stop})

    :ok
  end

  @doc """
  The thread's live connection, native thread and the instance the connection was
  opened for, for `HalC2.Codex.McpApps`, or nil when no session runs. Never starts one.
  """
  def mcp_session(thread_id) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] ->
        Orchestration.session_call(fn -> GenServer.call(pid, :mcp_session, 5_000) end, nil)

      [] ->
        nil
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  Opens `thread_id`'s native thread again on its live connection, with the settings
  it was opened with and without its turns, for an MCP app request that found Codex
  had unloaded it (`HalC2.Codex.McpApps`): `:ok` or `{:error, reason}`. Never starts
  a session.
  """
  def mcp_resume(thread_id) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] ->
        Orchestration.session_call(
          fn -> GenServer.call(pid, :mcp_resume, 60_000) end,
          {:error, :stopped}
        )

      [] ->
        {:error, :stopped}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  # A deleted thread gets no runtime, not even one asked for just before the delete
  # (#612): whatever asked for it gets `:noproc` (`ensure/1`).
  def start_link(thread_id) do
    if Orchestration.thread_deleted?(thread_id), do: :ignore, else: start_runtime(thread_id)
  end

  defp start_runtime(thread_id),
    do:
      GenServer.start_link(__MODULE__, thread_id,
        name: {:via, Registry, {HalC2.Codex.Registry, thread_id}}
      )

  defp ensure(thread_id) do
    # Under its provider plugin, so a crash there stays with this provider.
    case DynamicSupervisor.start_child(HalC2.Plugins.sessions("codex"), {__MODULE__, thread_id}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
      :ignore -> exit({:noproc, {__MODULE__, :start_link, [thread_id]}})
    end
  end

  @doc "Goes on with the program an earlier MC left running (`HalC2.Subprocess.Durable`)."
  def adopt(thread_id, survivor),
    do: GenServer.call(ensure(thread_id), {:adopt, survivor}, 30_000)

  # --- server ------------------------------------------------------------------

  @impl true
  def init(thread_id) do
    # Its exit, however it ends, is the storage sweep's cue (`HalC2.StorageCleanup`).
    HalC2.StorageCleanup.watch_session(thread_id)
    # The app-server exiting ends the turn it was running (`{:EXIT, conn, _}`).
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       v: @state_version,
       thread_id: thread_id,
       conn: nil,
       # The provider instance the app-server was started for: nil until the first
       # `connect/2`; `:unknown` after a hot update of a runtime that predates the field.
       # Apart from `instance`, which is the resolved one a turn's quota belongs to.
       conn_instance: nil,
       # Which Codex the app-server was started from (`HalC2.Codex.Installation.fingerprint/2`).
       conn_binary: nil,
       # Whether HAL-C2 signed that instance in (`HalC2.Codex.ChatGpt.managed?/1`) then.
       conn_managed: nil,
       # Which login HAL-C2 had given it by then (`HalC2.Codex.ChatGpt.login_id/1`);
       # `:unknown` when not recorded.
       conn_login: :unknown,
       # Which tables of `@launch_tables` the app-server's launch arguments set. Their names
       # alone: the values can hold the user's secrets, and this state is saved for the
       # next MC.
       launch_tables: [],
       native_thread_id: nil,
       # The settings the native thread was last opened with (`thread_params/2`): an
       # MCP app's request that finds Codex unloaded it opens it again with them.
       resume_params: nil,
       # Whether the native thread was started kept to HAL-C2's workers
       # (`HalC2.Mcp.workers_only?/1`): its features and every turn's instructions follow it.
       workers_only: false,
       # Whether the native thread was opened for a trusted project: Codex reads the
       # working directory's trust level when it opens one (`config/2`).
       trusted: nil,
       # The `additionalContext` Codex's history holds (`context/2`): put back
       # after Codex compacts the thread.
       context: nil,
       # Whether Codex compacted while it ran a turn of the thread: the context goes
       # back once it runs none (`restore_compacted/1`).
       compacted: false,
       turn: nil,
       # The instance the latest turn runs as: a turn's quota belongs to it.
       instance: nil,
       items: %{},
       mcp_calls: %{},
       buffer: %{},
       flush_timer: nil,
       failure: nil,
       # Open approval prompts: request id -> the app-server request to answer.
       requests: %{},
       # The kinds of request the user always allowed this session (`HalC2.Codex.Allowances`).
       allowances: Allowances.new(),
       # The turn's commands still running: native item id -> Codex's process id (nil
       # outside unified exec).
       running: %{},
       # Commands an earlier turn left running in the background: native item id ->
       # `%{item: turn item, process: process id | nil}`.
       background: %{},
       # The commands of both the user is stopping: native item id -> when, by the
       # system clock (a checkpoint outlives the MC and its monotonic time).
       stopped_commands: %{},
       # The run the latest turn ran as, also one that failed to start: the run a
       # client names to stop the commands left running between turns.
       last_run: nil,
       # Native threads Codex runs to consolidate its memories: their work is not
       # this thread's, and none of it is shown.
       memory_threads: %{},
       # The turn's final-answer items, the ones Codex tags `final_answer`
       # (`finals`: their native ids, `final_first`: the first one's,
       # `final_texts`: what they said, `suppressed`: later ones held back until
       # they finish, `commentary`: items Codex tagged as commentary). A message
       # with no phase is neither: it streams as any message does.
       final_first: nil,
       finals: %{},
       final_texts: %{},
       suppressed: %{},
       commentary: %{},
       # Dynamic tool calls Codex marked persistent: native id -> turn item handle.
       # They stay running after a completed turn, like background commands.
       persistent: %{},
       # The native turn a stop was delivered for, and whether a stop settled the
       # last turn (a subagent starting under it is interrupted at once).
       interrupting: nil,
       stopped: false,
       # A turn whose run ended without Codex ending it (`leave_over/2`), so may still be
       # running: `%{turn:, thread:, provider_turn:}`, and `hold:` while the next
       # turn waits for it to end (`stop_leftover/1`). The next turn stops it first. One
       # Codex started for a goal no run waits on (`stop_goal_turn/2`) has no provider turn.
       leftover: nil,
       # A usage-limit failure whose reset Codex had not named when the turn
       # stopped: `%{ids: the turn's ids, reported: whether it ended a delegated task}`
       # while its reset is still unknown.
       usage_failure: nil,
       # A delegated child's turn Codex ended on a limit, its run going on until Codex
       # says when the limit resets (`hold_for_reset/4`): how the turn ended.
       reset_hold: nil,
       # Codex's goal for the native thread (`HalC2.Codex.Goals.from_codex/1`), the
       # provider thread it is shown on, the follow-up turn a goal's run waits for
       # (`hold_for_goal/1`), and whether a turn Codex starts for the goal now is
       # stopped (its run ended or was stopped while the goal was active).
       goal: nil,
       goal_thread: nil,
       goal_hold: nil,
       goal_stop: false,
       # The native thread whose goal is paused until a delegated task's result wakes the
       # thread (`pause_for_wake/1`): its next turn that is no goal command resumes it.
       goal_waits: nil,
       # Background results that came in while a goal's run waits for its next turn,
       # `{item, origin_run_id}` oldest first (`goal_wake/3`).
       goal_wakes: [],
       # A run whose turn Codex ended as overloaded, retried in the same conversation
       # (`hold_for_overload/2`), and the error code Codex last reported for the turn.
       overload: nil,
       failure_code: nil,
       # Images Codex generates, per native turn, until they join its reply
       # (`HalC2.Codex.GeneratedImages`); kept past the turn for late ones.
       images: %{},
       # What the conversation's turns used (`HalC2.Codex.TurnUsage`).
       turn_usage: TurnUsage.new()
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
             log: snapshot.state.thread_id,
             program: "Codex App Server",
             max_message: max_message(),
             stderr_tail: true
           ),
         {:ok, restored} <- code_change(nil, snapshot.state, nil) do
      # The save can be older than the mode the user has set since.
      restored = %{restored | allowances: Allowances.forget(restored.allowances)}

      # A stop that was out when the MC went keeps its deadline.
      if restored.interrupting do
        deadline = Application.get_env(:hal_c2, :codex_interrupt_deadline_ms, 10_000)
        Process.send_after(self(), {:interrupt_deadline, restored.interrupting}, deadline)
      end

      # A left-over turn is watched again, so a crash of this runtime still ends it.
      with %{leftover: %{provider_turn: id}} when is_binary(id) <- restored,
           do: TurnWatch.watch_leftover(restored.thread_id, id)

      # A turn held for a left-over one waits its deadline again.
      restored =
        case restored do
          %{leftover: %{hold: _}, turn: %{ids: %{run: _}}} -> hold_for_leftover(restored)
          _ -> restored
        end

      # As a goal's run waiting on Codex's next turn does its grace.
      if restored.goal_hold,
        do: Process.send_after(self(), {:goal_grace, restored.goal_hold}, goal_grace_ms())

      # As does one waiting to retry a turn Codex ended as overloaded.
      with %{overload: %{hold: hold, attempt: attempt}} when hold != nil <- restored,
           do: Process.send_after(self(), {:overload_retry, hold}, overload_delay_ms(attempt))

      # And as does one waiting for Codex to say when its limit resets.
      with %{reset_hold: %{hold: hold}} <- restored,
           do: Process.send_after(self(), {:reset_unanswered, hold}, reset_answer_ms())

      state = Durable.restored(restored, :conn, conn, snapshot)
      {:reply, :ok, resend_stop(state)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # A turn that needs a new app-server while an update replaces Codex is not taken; the
  # caller waits and sends it again (`HalC2.ProviderUpdates.running?/1`).
  @impl true
  def handle_call({:start_turn, turn}, from, state) do
    if HalC2.ProviderUpdates.running?("codex") and not keeps_conn?(state, turn),
      do: {:reply, :provider_updating, state},
      else: handle_call({:take_turn, turn}, from, state)
  end

  def handle_call({:take_turn, turn}, _from, state) do
    # A thread saved under an older model name runs on the model it names today.
    turn = %{turn | model: HalC2.Codex.Provider.current_slug(turn.model)}
    turn = HalC2.OpenShell.Review.in_sandbox(turn)

    # The instance is resolved once, here: settings changing mid-turn (the
    # instance removed, say) do not re-attribute the rest of the turn.
    instance =
      case turn[:ids] do
        %{} = ids -> Entities.instance(ids)
        _ -> nil
      end

    state = abandoned_leftover(state)

    state = %{
      state
      | turn: turn,
        instance: resolved_instance(instance),
        items: %{},
        failure: nil,
        running: %{},
        last_run: turn[:ids][:run],
        allowances: Allowances.turn(state.allowances, turn[:runtime_mode])
    }

    # The threads this turn's subagents run in (`spawnAgent`): native thread id ->
    # `%{sub: NativeSubagent handle, done: bool}`.
    state =
      Map.merge(state, %{
        # Subagents an earlier turn left running carry on in their own threads:
        # their reports still land, and a later finish can still wake this one.
        # Ended ones stay too, so a late report of one does not start it again.
        subagents: Map.get(state, :subagents, %{}),
        mcp_calls: %{},
        file_changes: %{},
        sharing_limit: false,
        final_first: nil,
        finals: %{},
        final_texts: %{},
        suppressed: %{},
        commentary: %{},
        interrupting: nil,
        stopped: false,
        usage_failure: nil,
        reset_hold: nil,
        goal_hold: nil,
        goal_stop: false,
        overload: nil,
        failure_code: nil
      })

    # A turn an earlier stop left running is stopped first, and this one waits for it.
    case stop_leftover(state) do
      {:held, state} -> {:reply, :ok, state}
      state -> {:reply, :ok, turn_begun(begin_turn(state, turn))}
    end
  end

  # IdleSessions' release: a runtime that took a turn since the thread looked idle keeps it.
  # It leaves the registry before it answers: the registry drops a dead runtime's key
  # only when it gets to its exit, so a lookup right after the release would find a pid
  # that is gone. `terminate/2` runs after that, with the key free: a turn may start a
  # new runtime meanwhile, so for a moment two run for the thread, and nothing in
  # `terminate/2` may count on having the thread to itself. What it ends there is
  # named by ids from this runtime's own state (its work, background commands and
  # subagents), which a replacement runtime never reuses, so its writes to the shared
  # thread stream cannot touch the new runtime's work.
  def handle_call(:release, _from, %{turn: nil} = state) do
    Registry.unregister(HalC2.Codex.Registry, state.thread_id)
    {:stop, {:shutdown, :released}, :ok, state}
  end

  def handle_call(:release, _from, state), do: {:reply, :busy, state}

  # Codex unloads what it archives, so a turn that comes before the release resumes it, as
  # one does after no answer in time. An older Codex refuses, and keeps it as it is.
  def handle_call(:archive, _from, %{turn: nil, conn: conn, native_thread_id: id} = state)
      when conn != nil and is_binary(id) do
    case ask(conn, "thread/archive", %{"threadId" => id}, 5_000) do
      {:error, %{} = _refused} -> {:reply, :kept, state}
      _ -> {:reply, :ok, %{state | native_thread_id: nil}}
    end
  end

  def handle_call(:archive, _from, state), do: {:reply, :kept, state}

  # Pinned to a run, the interrupt stops only that run's turn: a different
  # turn that began since the caller read the run is not the caller's to stop.
  def handle_call({:interrupt, run_id}, _from, %{turn: %{ids: %{run: other}}} = state)
      when is_binary(run_id) and run_id != other,
      do: {:reply, {:error, "no running turn"}, state}

  # Between turns a stop naming a run that started before the latest turn's (a
  # restart that read it as active) leaves the commands that later run left
  # (#474); one naming that run or a later one, on another provider, ends it.
  def handle_call({:interrupt, run_id}, from, %{turn: nil, last_run: last} = state)
      when is_binary(run_id) and is_binary(last) and run_id != last do
    if HalC2.Orchestration.earlier_run?(state.thread_id, run_id, last),
      do: {:reply, {:error, "no running turn"}, state},
      else: handle_call(:interrupt, from, state)
  end

  def handle_call({:interrupt, _run_id}, from, state), do: handle_call(:interrupt, from, state)

  # A stop whose caller already timed out (`interrupt/2`) is not delivered late.
  def handle_call({:interrupt, run_id, id}, from, state) do
    cancelled = :persistent_term.get({__MODULE__, :cancelled_stops}, %{})

    if cancelled[id] do
      HalC2.PersistentTerm.put({__MODULE__, :cancelled_stops}, Map.delete(cancelled, id))
      {:reply, {:error, @queued_stop}, state}
    else
      handle_call({:interrupt, run_id}, from, state)
    end
  end

  # A goal's run between Codex's turns stops at once, its goal paused first so
  # Codex does not go on with it.
  def handle_call(:interrupt, _from, %{turn: %{}, goal_hold: hold} = state) when hold != nil do
    state = state |> pause_goal() |> Map.merge(%{goal_hold: nil, goal_stop: true, stopped: true})
    {:reply, :ok, end_turn(state, "interrupted", nil)}
  end

  # A run waiting to retry a turn Codex ended as overloaded stops at once: no retry starts.
  def handle_call(:interrupt, _from, %{turn: %{}, overload: %{hold: hold}} = state)
      when hold != nil do
    state = state |> pause_goal() |> Map.put(:stopped, true)
    {:reply, :ok, end_turn(state, "interrupted", nil)}
  end

  # Codex ended the turn already, on a limit: the run ends with it, not waiting to hear
  # when it resets.
  def handle_call(:interrupt, _from, %{turn: %{}, reset_hold: %{}} = state) do
    state = state |> pause_goal() |> Map.put(:stopped, true)
    {:reply, :ok, end_turn(state, "failed", nil)}
  end

  # A turn held for a left-over one to end (`stop_leftover/1`) has not started: it ends.
  def handle_call(:interrupt, _from, %{turn: %{}, leftover: %{hold: _} = leftover} = state) do
    finish(state, "interrupted", nil)
    {:reply, :ok, %{state | turn: nil, leftover: Map.delete(leftover, :hold)}}
  end

  def handle_call(:interrupt, from, %{turn: %{native_turn_id: turn_id}} = state)
      when is_binary(turn_id) do
    # Stopping a goal's turn pauses the goal first: Codex would start the next one.
    {state, goal} = ask_goal_paused(state)

    # Asked, not awaited: an app-server that does not answer (frozen, throttled by the
    # kernel) must not hold this runtime or the thread's later actions behind the stop
    # (upstream #27252). Its turn keeps running until Codex ends it; the MC says the
    # stop went unanswered and offers Force stop (`HalC2.Orchestration.stop_unanswered/2`).
    Connection.ask(
      state.conn,
      "turn/interrupt",
      %{"threadId" => state.native_thread_id, "turnId" => turn_id},
      {:interrupt_answered, turn_id}
    )

    # The turn's subagents stop with it, each on its own native thread.
    for {thread, entry} <- Map.get(state, :subagents, %{}),
        not entry.done and entry[:turn_id] != nil do
      Connection.ask(
        state.conn,
        "turn/interrupt",
        %{"threadId" => thread, "turnId" => entry.turn_id},
        :subagent_interrupt_answered
      )
    end

    # Answered before anything is written: a write the store holds must not have a stop
    # Codex was asked for read as one that could not be delivered (hal-c2#4348). The
    # runtime's own stops (`nil`) wait for no answer.
    if from, do: GenServer.reply(from, :ok)

    # Codex may never end the turn, and a stopped one's questions are not the user's to
    # answer (upstream #30695).
    state =
      %{state | interrupting: turn_id, stopped: true} |> put_goal(goal) |> cancel_requests()

    if from, do: {:noreply, state}, else: {:reply, :ok, state}
  end

  # Between turns, stopping the thread stops the commands it left running.
  def handle_call(:interrupt, _from, %{turn: nil} = state) when state.background != %{} do
    {state, errors} = end_background(state, "interrupted", :errors)
    Orchestration.Delegation.work_ended(state.thread_id)

    case errors do
      [] -> {:reply, :ok, state}
      [reason | _] -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:interrupt, _from, state), do: {:reply, {:error, "no running turn"}, state}

  # A steer while the run waits to retry an overloaded turn goes to the retried turn:
  # it is that turn's input, in place of none.
  def handle_call(
        {:steer, run_id, message},
        _from,
        %{turn: %{ids: %{run: run_id}}, overload: %{hold: hold} = overload} = state
      )
      when hold != nil,
      do: {:reply, :ok, %{state | overload: %{overload | steers: overload.steers ++ [message]}}}

  # Nor is there a turn to steer while the run waits to hear when its limit resets: it
  # ends, and the message starts a run of its own.
  def handle_call(
        {:steer, run_id, _message},
        _from,
        %{turn: %{ids: %{run: run_id}}, reset_hold: %{}} = state
      ),
      do: {:reply, {:error, "no running turn"}, end_turn(state, "failed", nil)}

  # Between a run's provider turns (a goal goes on in turns of Codex's own) no turn can
  # take it either: Codex would only refuse one that names none.
  def handle_call(
        {:steer, run_id, _message},
        _from,
        %{turn: %{ids: %{run: run_id}, native_turn_id: nil}} = state
      ),
      do: {:reply, {:error, "no running turn"}, state}

  # Codex refuses the steer if its turn has moved on, so a late steer fails cleanly.
  # One it accepts waits until the turn's next step records it as a `userMessage`; a
  # stop or a failure before that drops it (`announce_unread/2`), and an overloaded end
  # carries it into the retry (`hold_for_overload/2`).
  def handle_call(
        {:steer, run_id, message},
        _from,
        %{turn: %{ids: %{run: run_id}, native_turn_id: turn_id} = turn} = state
      ) do
    input = codex_input(message)

    params = %{
      "threadId" => state.native_thread_id,
      "expectedTurnId" => turn_id,
      "input" => input
    }

    unread = Map.get(turn, :unread_steers, []) ++ [{user_message_key(input), message}]
    held = %{state | turn: Map.put(turn, :unread_steers, unread)}

    case sent_call(state.conn, "turn/steer", params, steer_call_timeout()) do
      {:ok, _} ->
        {:reply, :ok, held}

      # The app-server ended before it got the steer, and its turn with it: heard of before
      # the refusal, so the message finds the run ended and starts one of its own.
      {:unsent, reason} ->
        hear_end(state.conn)
        {:reply, {:error, rpc_message(reason)}, state}

      # It may have taken the steer before it ended: the message stays in the turn, never
      # sent again, and the turn's failure quotes it as one Codex may not have read.
      {:error, reason} ->
        if ended?(reason),
          do: {:reply, :held, held},
          else: {:reply, {:error, rpc_message(reason)}, state}
    end
  end

  def handle_call({:rollback, _plan}, _from, %{turn: turn} = state) when turn != nil,
    do: {:reply, {:error, "Interrupt the current turn before rewinding."}, state}

  # A rewind to before the turn Codex was given the thread's earlier conversation for
  # (`give_history/2`): Codex cuts its history at a turn, and that came before one, so it
  # would stay. The provider thread leaves this native thread, and the next run hands a
  # new one what is left of the thread (`HalC2.Orchestration.Handoff`).
  def handle_call({:rollback, plan}, _from, state) when plan.leaves do
    state = end_background(state, "interrupted")
    {:reply, {:ok, rewound(nil, plan)}, left(state)}
  end

  def handle_call({:rollback, plan}, _from, state) do
    state = end_background(state, "interrupted")

    # A rewind to a turn of an older native thread resumes that one (`Rollback`, #3415).
    state =
      if is_binary(plan.native_thread_id) and state.native_thread_id != plan.native_thread_id,
        do: %{state | native_thread_id: nil},
        else: state

    # A session carried from another machine is forked from its copy before rewinding.
    turn = %{
      cwd: plan.cwd,
      project_id: plan[:project_id],
      model: plan.model,
      native_thread_id: plan.native_thread_id,
      ids: %{thread: plan.thread_id, instance: plan.instance},
      fork: plan[:fork]
    }

    with {:ok, state} <-
           HalC2.ProjectEnvironment.once(fn ->
             with {:ok, state} <- connect(state, turn), do: ensure_native_thread(state, turn)
           end),
         {fresh, state} = Map.pop(state, :fresh_start, false),
         {:ok, %{"thread" => %{"id" => id}}} <- rewind(state, plan, fresh) do
      # Codex may count the conversation's tokens from an earlier total now.
      {:reply, {:ok, rewound(id, plan)},
       %{state | native_thread_id: id, turn_usage: TurnUsage.new()}}
    else
      {:error, reason, state} -> {:reply, {:error, rpc_message(reason)}, state}
      {:error, reason} -> {:reply, {:error, rpc_message(reason)}, state}
    end
  end

  # The live connection and native thread an MCP app's requests go through.
  def handle_call(:mcp_session, _from, state),
    do: {:reply, {state.conn, state.native_thread_id, state.conn_instance}, state}

  def handle_call({:mcp_origin_run_id, tool_name, arguments}, _from, state) do
    case claim_mcp_call(state, tool_name, arguments) do
      {reply, state} -> {:reply, reply, state}
      nil -> {:reply, mcp_origin_guess(state, tool_name, arguments), state}
    end
  end

  # Codex unloads a thread it has had idle a while, and an MCP app's request on it
  # then fails "thread not found" until it is opened again (Upstream #29498).
  def handle_call(:mcp_resume, _from, %{conn: conn, native_thread_id: native} = state)
      when conn != nil and is_binary(native) do
    params =
      Map.merge(Map.get(state, :resume_params) || %{}, %{
        "threadId" => native,
        "excludeTurns" => true
      })

    case open_native(state, "thread/resume", params) do
      {:ok, _} -> {:reply, :ok, %{state | allowances: opened_allowances(state)}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:mcp_resume, _from, state), do: {:reply, {:error, :stopped}, state}

  def handle_call({:upload_feedback, reason}, _from, state) do
    params =
      %{"classification" => "bug", "includeLogs" => true, "threadId" => state.native_thread_id}
      |> then(&if(is_binary(reason), do: Map.put(&1, "reason", reason), else: &1))

    reply =
      with conn when conn != nil <- state.conn,
           true <- is_binary(state.native_thread_id),
           {:ok, %{"threadId" => id}} <- native_call(conn, "feedback/upload", params) do
        {:ok, %{"feedbackId" => id}}
      else
        {:error, reason} -> {:error, rpc_message(reason)}
        _ -> {:error, "The provider session is no longer running. Send a message first."}
      end

    {:reply, reply, state}
  end

  def handle_call({:steer, _run_id, _message}, _from, state),
    do: {:reply, {:error, "no running turn"}, state}

  def handle_call(:settle, _from, state), do: {:reply, :ok, state}

  def handle_call({:respond, request_id, response}, _from, state) do
    case Map.pop(state.requests, request_id) do
      {nil, _} ->
        {:reply, {:error, "no pending request #{request_id}"}, state}

      {{:question, rpc_id, question_ids}, requests} ->
        # Codex takes no refusal: a dismissed question is left unanswered, or has the
        # reason it was refused as its answer.
        answers =
          case response do
            %{"dismissed" => true, "reason" => reason} -> every_answer(question_ids, reason)
            %{"dismissed" => true} -> %{}
            _ -> response["answers"] || %{}
          end

        Connection.respond(
          state.conn,
          rpc_id,
          {:ok, %{"answers" => codex_answers(answers, question_ids)}}
        )

        status = if response["dismissed"], do: "cancelled", else: "resolved"
        state = resolve_request(%{state | requests: requests}, request_id, response, status)
        {:reply, :ok, state}

      {{:elicitation, rpc_id, params}, requests} ->
        decision = response["decision"] || "decline"
        told = if by_user?(response), do: decision, else: once(decision)
        answer = HalC2.Codex.Elicitation.response(params, told)
        Connection.respond(state.conn, rpc_id, {:ok, answer})
        state = resolve_request(%{state | requests: requests}, request_id, decision)
        {:reply, :ok, state}

      {{:permissions, rpc_id, grant, {thread, turn_id}}, requests} ->
        decision = response["decision"] || "decline"
        # The answer has no cancel, which for the other approvals ends the turn that asked.
        if decision == "cancel", do: interrupt_unwaited(state, thread, turn_id)
        answer = HalC2.Codex.Permissions.answer(grant, decision)
        Connection.respond(state.conn, rpc_id, {:ok, answer})
        state = resolve_request(%{state | requests: requests}, request_id, decision)
        {:reply, :ok, state}

      {request, requests} ->
        decision = response["decision"] || "decline"
        told = codex_decision(request, decision, by_user?(response))
        Connection.respond(state.conn, request_rpc_id(request), {:ok, %{"decision" => told}})
        state = %{state | requests: requests} |> answered(request_id, response)
        state = resolve_request(state, request_id, decision)
        {:reply, :ok, state}
    end
  end

  # The user is stopping the command `native` (`command_stop/2`). Every runtime hears of every
  # stop: only the one whose command it is keeps it.
  @impl true
  def handle_info({:command_stop, native, stop}, state) do
    stopped = Map.get(state, :stopped_commands, %{})
    ours? = is_map_key(state.background, native) or is_map_key(state.running, native)

    stopped =
      case stop do
        :sent when ours? -> Map.put(stopped, native, System.system_time(:millisecond))
        _ -> Map.delete(stopped, native)
      end

    {:noreply, Map.put(state, :stopped_commands, stopped)}
  end

  def handle_info(:runtime_mode_set, state),
    do: {:noreply, %{state | allowances: Allowances.forget(state.allowances)}}

  def handle_info({:json_rpc, _conn, {:checkpoint, checkpoint}}, state),
    do: {:noreply, Durable.checkpoint(checkpoint, __MODULE__, state, &flush(&1, :timer))}

  def handle_info(:durable_save, state),
    do: {:noreply, Durable.save_due(state, &flush(&1, :timer))}

  # What an app-server stopped for another instance's (`connect/2`) had already sent
  # belongs to no turn of this one.
  @impl true
  def handle_info({:json_rpc, conn, _message}, %{conn: current} = state) when conn != current,
    do: {:noreply, state}

  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state),
    do: {:noreply, notified(method, params || %{}, state)}

  # A turn held for a left-over one (`stop_leftover/1`) has not started: what Codex asks
  # meanwhile is the left-over turn's, and is answered as between turns.
  def handle_info(
        {:json_rpc, _conn, {:request, _id, _method, _params}} = message,
        %{turn: %{}, leftover: %{hold: _}} = state
      ),
      do: {:noreply, asked_between_turns(message, state)}

  # So is what a stopped turn still asks.
  def handle_info(
        {:json_rpc, _conn, {:request, _id, _method, _params}} = message,
        %{turn: %{native_turn_id: turn_id}, interrupting: turn_id} = state
      )
      when is_binary(turn_id),
      do: {:noreply, asked_between_turns(message, state)}

  # Codex may not pile up requests on the user: with 32 already waiting, another
  # is refused at once and the waiting ones are unaffected. One of a kind the user always
  # allowed this session waits on nobody.
  def handle_info({:json_rpc, conn, {:request, id, method, params}}, state)
      when method in [
             "item/commandExecution/requestApproval",
             "item/fileChange/requestApproval",
             "item/permissions/requestApproval",
             "execCommandApproval",
             "applyPatchApproval",
             "item/tool/requestUserInput",
             "mcpServer/elicitation/request"
           ] and map_size(state.requests) >= 32 do
    if allowed?(state, method, params) do
      accept_allowed(state, id, method)
    else
      Connection.respond(
        conn,
        id,
        {:error, %{"code" => -32001, "message" => "Too many Codex requests are already active."}}
      )
    end

    {:noreply, state}
  end

  def handle_info({:json_rpc, _conn, {:request, id, method, params}}, %{turn: turn} = state)
      when turn != nil and
             method in [
               "item/commandExecution/requestApproval",
               "item/fileChange/requestApproval",
               "item/permissions/requestApproval",
               "execCommandApproval",
               "applyPatchApproval"
             ] do
    if allowed?(state, method, params) do
      accept_allowed(state, id, method)
      {:noreply, state}
    else
      {:noreply, ask_approval(state, id, method, params)}
    end
  end

  def handle_info(
        {:json_rpc, _conn, {:request, id, "item/tool/requestUserInput", params}},
        %{turn: turn} = state
      )
      when turn != nil do
    questions =
      (params["questions"] || [])
      |> Enum.with_index(1)
      |> Enum.map(fn {question, index} ->
        %{
          "id" => text(question["id"], "question-#{index}"),
          "header" => text(question["header"], "Question"),
          "question" => text(question["question"], "Choose an answer."),
          "options" =>
            for {option, n} <- Enum.with_index(question["options"] || [], 1) do
              label = text(option["label"], "Option #{n}")
              %{"label" => label, "description" => text(option["description"], label)}
            end
        }
      end)

    native = params["itemId"] || "request-#{id}"
    {state, request_id} = open_question(flush(state), native, questions)

    # The user answers each question by the id shown, trimmed; Codex takes the answer
    # under its own id, byte for byte (upstream #35886).
    ids =
      for {question, shown} <- Enum.zip(params["questions"] || [], questions),
          into: %{},
          do: {shown["id"], native_question_id(question["id"], shown["id"])}

    {:noreply, %{state | requests: Map.put(state.requests, request_id, {:question, id, ids})}}
  end

  # A tool asking for access to another app: an approval naming the app, with the
  # scopes the request offers. One the user's decision could not answer is declined.
  def handle_info(
        {:json_rpc, conn, {:request, id, "mcpServer/elicitation/request", params}},
        %{turn: turn} = state
      ) do
    if turn == nil or HalC2.Codex.Elicitation.response(params, "accept")["action"] != "accept" do
      Connection.respond(conn, id, {:ok, %{"action" => "decline"}})
      {:noreply, state}
    else
      native =
        if params["mode"] == "url",
          do: params["elicitationId"] || "request-#{id}",
          else: "mcp-elicitation:#{params["serverName"]}"

      %{app: app, options: options} = HalC2.Codex.Elicitation.describe(params)

      {state, request_id} =
        open_request(flush(state), native, "mcp-elicitation", params["message"])

      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "turn-item",
            "turn-item:approval:#{native}",
            &Map.merge(&1, %{"appName" => app, "options" => options})
          )
        ]
      end)

      request = {:elicitation, id, params}
      {:noreply, %{state | requests: Map.put(state.requests, request_id, request)}}
    end
  end

  # Other requests are not wired up yet; refuse rather than hang the turn.
  def handle_info({:json_rpc, conn, {:request, id, method, _params}}, state) do
    Connection.respond(
      conn,
      id,
      {:error, %{"code" => -32601, "message" => "Method not found: #{method}"}}
    )

    {:noreply, state}
  end

  def handle_info({:EXIT, conn, reason}, %{conn: conn} = state) do
    session_ended(state, :failed)
    state = %{state | conn: nil}

    # A turn left running went with the app-server.
    state =
      if HalC2.Orchestration.Recovery.stopping?(),
        do: state,
        else: leftover_ended(state, "interrupted")

    # A connection that could no longer write to the app-server says why.
    message =
      case reason do
        {:shutdown, {:write_failed, %{"message" => message}}} -> message
        reason -> ProviderEnding.exited("Codex", reason) || "Codex exited unexpectedly"
      end

    ProviderEnding.log("codex", state.thread_id, state.turn != nil, reason)

    # A stream the MC itself ends while shutting down is not the provider failing the
    # turn: the run and the work left running stay as they are for the next boot's
    # recovery to settle.
    state =
      cond do
        HalC2.Orchestration.Recovery.stopping?() -> state
        state.turn -> state |> end_turn("failed", message, :ended) |> work_gone()
        true -> work_gone(state)
      end

    # The native thread was loaded in that app-server, and the turn a compaction waited
    # on went with it: the next one resumes it.
    {:noreply,
     %{GeneratedImages.forget(state) | conn: nil, native_thread_id: nil, compacted: false}}
  end

  # Codex answered a stop and has not ended the turn. A user's Stop goes on waiting for
  # that end, marked unanswered, with Force stop offered (`HalC2.Orchestration.stop_unanswered/2`):
  # Codex may still be running it. Nobody is shown the stop of a turn the store failed, of a
  # restart or of a retry past its window, so that turn ends here.
  def handle_info({:interrupt_deadline, turn_id}, %{turn: %{native_turn_id: turn_id}} = state) do
    if is_map_key(state, :unrecorded) or not stop_requested?(state),
      do: {:noreply, leave_over(state, turn_id)},
      else: {:noreply, state}
  end

  def handle_info({:interrupt_deadline, _turn_id}, state), do: {:noreply, state}

  # Codex answered the stop of `turn_id`, which it ends with a `turn/completed` of its own.
  def handle_info(
        {:json_rpc, _conn, {:reply, {:interrupt_answered, turn_id}, _reply}},
        %{interrupting: turn_id, turn: %{native_turn_id: turn_id}} = state
      ) do
    deadline = Application.get_env(:hal_c2, :codex_interrupt_deadline_ms, 10_000)
    Process.send_after(self(), {:interrupt_deadline, turn_id}, deadline)
    {:noreply, state}
  end

  # The limits a turn stopped on, which Codex had not reported (`ask_reset/2`). The run
  # held for them ends, whether or not they name a reset.
  def handle_info({:json_rpc, _conn, {:reply, {:limits_read, hold}, reply}}, state) do
    state =
      case reply do
        {:ok, %{} = response} ->
          snapshot = HalC2.ProviderUsageLimits.Codex.snapshot(response) || %{}
          notification("account/rateLimits/updated", %{"rateLimits" => snapshot}, state)

        _ ->
          state
      end

    {:noreply, reset_answered(state, hold)}
  end

  # Codex did not say in time.
  def handle_info({:reset_unanswered, hold}, state), do: {:noreply, reset_answered(state, hold)}

  # Codex did not end the left-over turn in time: the turn held for it fails, and the
  # left-over turn is stopped again before the next one.
  def handle_info({:leftover_deadline, hold}, %{leftover: %{hold: hold} = leftover} = state) do
    Logger.warning("codex left-over turn #{leftover.turn} did not end when stopped")
    state = %{state | leftover: Map.delete(leftover, :hold)}
    {:noreply, turn_begun({:error, {:leftover, @leftover_running}, state})}
  end

  def handle_info({:leftover_deadline, _hold}, state), do: {:noreply, state}

  # A retry an MC upgraded in place armed before TurnWatch took them.
  def handle_info({:leftover_ended, id, status}, state) do
    record_leftover_end(state, id, status)
    {:noreply, state}
  end

  # A grace whose run already ended (Stop, or the app-server exited) has nothing
  # left to end.
  def handle_info({:goal_grace, hold}, %{turn: %{}, goal_hold: hold} = state) when hold != nil,
    do: {:noreply, goal_grace_over(state)}

  def handle_info({:goal_grace, _hold}, state), do: {:noreply, state}

  # The wait before retrying an overloaded turn is over, unless the run ended (Stop) first.
  def handle_info({:overload_retry, hold}, %{turn: %{}, overload: %{hold: hold}} = state)
      when hold != nil,
      do: {:noreply, retry_overloaded(state)}

  def handle_info({:overload_retry, _hold}, state), do: {:noreply, state}

  # Output that is not a protocol message at all ends the session: the turn fails
  # rather than waits on a connection HAL-C2 can no longer read. A message that
  # decodes but is not one HAL-C2 knows is `{:invalid, decoded}` and is skipped.
  def handle_info({:json_rpc, conn, {:invalid, line}}, %{conn: conn} = state)
      when is_binary(line) do
    Process.unlink(conn)
    stop_conn(conn)
    session_ended(state, :failed)
    state = %{state | conn: nil, native_thread_id: nil, compacted: false}

    state =
      if state.turn,
        do: end_turn(state, "failed", "Codex sent output that is not a protocol message", :ended),
        else: state

    {:noreply, state |> work_gone() |> GeneratedImages.forget()}
  end

  # Codex ended the turn already.
  def handle_info({:retry_deadline, _token}, %{turn: %{}, reset_hold: %{}} = state),
    do: {:noreply, state}

  # A turn stuck in a provider retry past its window stops as the user's Stop does, and
  # fails with the retry's failure (`HalC2.Orchestration.TurnWriter.retrying/2`).
  def handle_info({:retry_deadline, token}, state) do
    case retry_deadline(state, token) do
      {:stop, state} ->
        {:reply, _, state} = handle_call(:interrupt, nil, usage_limited_retry(state))
        {:noreply, state}

      state ->
        {:noreply, state}
    end
  end

  def handle_info(:flush, state),
    do: {:noreply, Durable.flushed(state, flush(%{state | flush_timer: nil}, :timer))}

  def handle_info(_other, state), do: {:noreply, state}

  # A turn the store fails to record fails, and stops (`HalC2.Orchestration.Unrecorded`).
  defoverridable handle_info: 2, handle_call: 3

  @impl true
  def handle_info(message, state) do
    handle = fn m, s -> answering(m, s, fn m, s -> super(m, s) end) end
    Unrecorded.handle_info(__MODULE__, message, state, handle)
  end

  @impl true
  def handle_call(request, from, state),
    do: Unrecorded.handle_call(request, from, state, fn r, f, s -> super(r, f, s) end)

  # A request Codex waits on is answered whatever its handling does: one the MC fails
  # to handle is refused as an internal error and the session goes on, where this
  # runtime's crash would end it (upstream #31192). The log names the method, the
  # exception's module and its stacktrace, never the request's params or the exception's
  # message, as either may quote the request. Any other message's failure still crashes
  # the runtime, and a store that refuses the turn's writes is `Unrecorded`'s to handle.
  defp answering({:json_rpc, conn, {:request, id, method, _}} = message, state, handle) do
    handle.(message, state)
  rescue
    error in HalC2.Streams.Unrecorded -> reraise error, __STACKTRACE__
  catch
    kind, reason when kind in [:error, :exit, :throw] ->
      Logger.error(
        "codex request #{inspect(method)} failed while it was handled (#{kind}: " <>
          "#{failure_shape(kind, reason)})\n#{failure_trace(kind, __STACKTRACE__)}"
      )

      Connection.respond(conn, id, {:error, %{"code" => -32603, "message" => "Internal error"}})
      {:noreply, state}
  end

  defp answering(message, state, handle), do: handle.(message, state)

  # What a failure is, without what it carries: the exception module, or the tag of a
  # tuple exit or throw.
  defp failure_shape(:error, %module{}), do: inspect(module)
  defp failure_shape(:error, reason) when is_atom(reason), do: inspect(reason)

  defp failure_shape(_kind, reason) when is_tuple(reason) and tuple_size(reason) > 0,
    do: shape_tag(elem(reason, 0))

  defp failure_shape(_kind, reason) when is_atom(reason), do: inspect(reason)
  defp failure_shape(_kind, _reason), do: "other"

  defp shape_tag(tag) when is_atom(tag), do: "{#{inspect(tag)}, ...}"
  defp shape_tag(_tag), do: "tuple"

  # A stacktrace carries module, function, arity and location, but the arguments only
  # of a failed call's top frame, so that one is formatted without them.
  defp failure_trace(:error, stacktrace) do
    stacktrace
    |> Enum.map(fn
      {module, function, [_ | _] = args, location} -> {module, function, length(args), location}
      frame -> frame
    end)
    |> Exception.format_stacktrace()
  end

  defp failure_trace(_kind, _stacktrace), do: ""

  # The app-server, and the terminals it runs, stop with this process: released when
  # idle, or stopped with its thread. Its writes may fail when the MC itself is
  # stopping; the next boot ends what is left (`HalC2.Orchestration.Recovery`).
  @impl true
  def terminate(_reason, state) do
    Durable.leaving(state, &flush(&1, :timer))

    # A turn left running goes with the app-server, as do its terminals.
    # Results a goal's next turn waited for are delivered after the run; with the MC
    # stopping they stay in the saved state, as the run does.
    unless HalC2.Orchestration.Recovery.stopping?(),
      do:
        state
        |> release_goal_wakes()
        |> leftover_ended("interrupted")
        |> Map.put(:conn, nil)
        |> end_background("interrupted")

    :ok
  catch
    _, _ -> :ok
  after
    # The app-server goes before the runtime does, helpers and all (`Subprocess.stop/2`):
    # left to its link, its stop would race the MC's own.
    if state.conn, do: Connection.stop(state.conn)
  end

  @impl true
  def code_change(_old, state, _extra) do
    # A runtime upgraded mid-turn derives the turn's instance, so the rest of
    # that turn's quota still belongs to it; between turns there is none yet
    # (the next quota update recovers the latest turn's from the thread —
    # `with_instance/1`, not here: the streams may be mid-upgrade too).
    # What is captured is resolved against settings once, as at turn start.
    instance =
      case state do
        %{instance: instance} when is_binary(instance) -> resolved_instance(instance)
        %{turn: %{ids: ids}} when is_map(ids) -> resolved_instance(Entities.instance(ids))
        _ -> nil
      end

    {:ok,
     state
     |> Map.put_new(:allowances, Allowances.new())
     |> Map.put_new(:running, %{})
     |> Map.put_new(:background, %{})
     |> Map.put_new(:stopped_commands, %{})
     |> Map.put_new(:last_run, nil)
     |> Map.put_new(:workers_only, false)
     # A thread opened before workspace trust was opened trusted.
     |> Map.put_new(:trusted, true)
     |> Map.put_new(:context, nil)
     |> Map.put_new(:compacted, false)
     |> Map.put_new(:memory_threads, %{})
     |> Map.put_new(:final_first, nil)
     |> Map.put_new(:finals, %{})
     |> Map.put_new(:final_texts, %{})
     |> Map.put_new(:suppressed, %{})
     |> Map.put_new(:commentary, %{})
     |> Map.put_new(:persistent, %{})
     |> Map.put_new(:last_turn, nil)
     |> Map.put_new(:mcp_calls, %{})
     |> Map.put_new(:file_changes, %{})
     |> Map.put_new(:interrupting, nil)
     |> Map.put_new(:stopped, false)
     |> Map.put_new(:usage_failure, nil)
     |> Map.put_new(:reset_hold, nil)
     |> Map.put_new(:leftover, nil)
     |> Map.put_new(:goal, nil)
     |> Map.put_new(:goal_thread, nil)
     |> Map.put_new(:goal_hold, nil)
     |> Map.put_new(:goal_wakes, [])
     |> Map.put_new(:goal_stop, false)
     |> Map.put_new(:goal_waits, nil)
     |> Map.put_new(:overload, nil)
     |> Map.put_new(:failure_code, nil)
     |> Map.put_new(:images, %{})
     |> Map.put_new_lazy(:turn_usage, fn -> uncounted_usage(state) end)
     |> Map.put(:instance, instance)
     |> Map.put_new(:conn_instance, :unknown)
     |> Map.put_new(:conn_binary, :unknown)
     |> Map.put_new(:conn_login, :unknown)
     |> Map.put_new(:launch_tables, [])
     |> Map.put(:v, @state_version)}
  end

  # A turn an MC that did not count started has used tokens no one counted.
  defp uncounted_usage(%{
         native_thread_id: thread,
         turn: %{native_turn_id: native, ids: %{run: run}}
       })
       when is_binary(thread) and is_binary(native),
       do: TurnUsage.begin(TurnUsage.new(), thread, native, run, false)

  defp uncounted_usage(_state), do: TurnUsage.new()

  # The message, with where its files are, and its images inline.
  defp codex_input(turn) do
    attachments = Map.get(turn, :attachments, [])
    text = HalC2.Attachments.prompt_text(turn.text, attachments)

    if(text == "", do: [], else: [%{"type" => "text", "text" => text}]) ++
      for {mime, data} <- HalC2.Attachments.native_images(attachments),
          do: %{"type" => "image", "url" => "data:#{mime};base64,#{data}"}
  end

  defp non_empty(value, default) when is_binary(value),
    do: if(String.trim(value) == "", do: default, else: String.trim(value))

  defp non_empty(_value, default), do: default

  # "preCompact hook (project): <its stop entries>", as Codex's own TUI names it.
  defp hook_stop_reason(%{"eventName" => event} = run) when is_binary(event) do
    reason =
      for %{"kind" => "stop", "text" => text} when is_binary(text) <- List.wrap(run["entries"]),
          String.trim(text) != "",
          do: String.trim(text)

    source = if is_binary(run["source"]), do: " (#{run["source"]})", else: ""

    if reason != [], do: "#{event} hook#{source}: #{Enum.join(reason, "\n")}"
  end

  defp hook_stop_reason(_run), do: nil

  # Codex takes each answered question's choices as strings; what is not text is left
  # out rather than failing the answer.
  # `question_ids` maps the id each question was shown under to Codex's own (a list of
  # ids alone in a runtime an earlier MC checkpointed, shown as Codex sent them).
  defp codex_answers(answers, question_ids) when is_list(question_ids),
    do: codex_answers(answers, Map.new(question_ids, &{&1, &1}))

  defp codex_answers(answers, question_ids) when is_map(answers) do
    for {id, value} <- answers,
        {:ok, native} <- [Map.fetch(question_ids, id)],
        into: %{},
        do: {native, %{"answers" => choices(value)}}
  end

  defp codex_answers(_answers, _question_ids), do: %{}

  defp every_answer(ids, answer) when is_map(ids), do: Map.new(ids, &{elem(&1, 0), answer})
  defp every_answer(ids, answer), do: Map.new(ids, &{&1, answer})

  defp choices(%{"answers" => values}), do: choices(values)
  defp choices(values) when is_list(values), do: Enum.flat_map(values, &choices/1)
  defp choices(value) when is_binary(value), do: [value]
  defp choices(value) when is_number(value), do: [to_string(value)]
  defp choices(_value), do: []

  defp native_question_id(id, shown) when is_binary(id),
    do: if(String.trim(id) == "", do: shown, else: id)

  defp native_question_id(_id, shown), do: shown

  defp text(value, default) when is_binary(value) do
    if String.trim(value) == "", do: default, else: String.trim(value)
  end

  defp text(_value, default), do: default

  # --- turn lifecycle -------------------------------------------------------------

  # A Codex this release marks broken fails the turn saying so (and what to
  # update to), instead of failing inside a protocol it no longer speaks. A sandboxed
  # review's Codex is the review image's (#1412), not the one installed here.
  defp version_gate(state, %{sandbox: true}), do: {:ok, state}

  defp version_gate(state, turn) do
    case HalC2.Codex.Provider.broken_version(resolved_instance(Entities.instance(turn.ids))) do
      nil ->
        {:ok, state}

      {version, recommended} ->
        update = if recommended, do: " Update Codex to #{recommended}, then retry."

        {:error,
         {:broken_version, "Codex #{version} does not work with this HAL-C2 release.#{update}"},
         state}
    end
  end

  # The turn's start, as `begin_turn/2` went: started, or failed before Codex took it.
  defp turn_begun(result) do
    case unsent(result) do
      {:ok, state} ->
        state

      {:error, {:leftover, message}, state} ->
        finish(state, "failed", message)
        %{state | turn: nil}

      {:error, :stopped, state} ->
        finish(state, "interrupted", nil)
        %{state | turn: nil}

      # The run ended while the thread opened: whatever ended it wrote its end.
      {:error, :ended, state} ->
        %{state | turn: nil}

      {:error, %{"message" => "Codex App Server process exited" <> _} = exit, state} ->
        Logger.warning("codex turn failed to start: the app-server exited\n#{exit["stderr"]}")

        # The spawner's exit 125: `codex` itself could not be exec'd.
        why =
          if HalC2.Subprocess.Priority.not_started?(exit),
            do: "Codex could not start: " <> HalC2.Subprocess.Priority.binary_hint("Codex"),
            else: stopped_while_starting(exit)

        finish(state, "failed", why)
        %{state | turn: nil}

      {:error, {:broken_version, message}, state} ->
        finish(state, "failed", message)
        %{state | turn: nil}

      # A goal Codex would refuse is refused before Codex is asked.
      {:error, {:goal_refused, message}, state} ->
        finish(state, "failed", message)
        %{state | turn: nil}

      # The app-server exited before the turn began.
      {:error, :closed, state} ->
        Logger.warning("codex turn failed to start: the app-server exited")
        finish(state, "failed", "The provider stopped while starting the turn.")
        %{state | turn: nil}

      {:error, reason, state} ->
        Logger.warning("codex turn failed to start: #{inspect(reason)}")
        finish(state, "failed", start_failure("Codex", reason))
        %{state | turn: nil}
    end
  end

  # Marks a turn that failed with Codex not asked to start it yet, so that a restart's
  # continuation may be tried again (`HalC2.Orchestration.ContinuationRetry`) and the next
  # run is handed its message. One that would only fail the same way is not tried again: a
  # Codex that does not work with this release, a managed policy that forbids the access
  # mode, or a request Codex calls invalid.
  defp unsent({:error, reason, %{turn: %{} = turn} = state}) when not is_map_key(turn, :asked) do
    state = %{state | turn: Map.put(turn, :unsent, true)}

    state =
      case reason do
        {:broken_version, _message} -> ContinuationRetry.refused(state)
        {_step, %{"message" => @managed_policy <> _}} -> ContinuationRetry.refused(state)
        {_step, refusal} -> ContinuationRetry.refused(state, refusal)
        refusal -> ContinuationRetry.refused(state, refusal)
      end

    {:error, reason, state}
  end

  defp unsent(result), do: result

  # A turn whose failure is no longer an unsent one's (`unsent/1`): a goal's, whose
  # commands change what Codex keeps, and any turn on its way to Codex (`sending/1`).
  defp asked(%{turn: %{} = turn} = state),
    do: %{state | turn: turn |> Map.delete(:unsent) |> Map.put(:asked, true)}

  defp asked(state), do: state

  # From here on Codex may have the turn's prompt, whatever it answers, so the turn never
  # begins again (`begin_on_new/3`). Only a call that certainly never got to Codex takes
  # this back (`sent_call/4`).
  defp sending(state), do: state |> asked() |> Map.update!(:turn, &Map.put(&1, :sent, true))

  # Codex may have started the held turn when the store refuses its start: replayed dry
  # (`Unrecorded`), it would start another. The runtime stops instead, Codex's turn with
  # it, as a `start_turn` call the store refuses does, and TurnWatch, which holds the
  # run's claim (`hold_for_leftover/1`), fails the run, and records the left-over turn's
  # end the store refused with it.
  defp begin_held(state, leftover) do
    turn_begun(begin_turn(state, state.turn))
  rescue
    error in HalC2.Streams.Unrecorded ->
      Logger.error("the store refused run #{state.turn.ids.run}'s start: #{error.message}")

      TurnWatch.unrecorded(state.thread_id, state.turn.ids.run, %{
        at: Entities.now(),
        failure: UserFacingErrors.turn_failure(:database),
        provider_turn: nil,
        leftover: leftover
      })

      exit({:unrecorded_start, error.message})
  end

  defp begin_turn({:leftover, message, state}, _turn), do: {:error, {:leftover, message}, state}

  # A model a turn's native thread opened on is that turn's: one whose turn never
  # started (`native_turn_started/3`) is not the next turn's on the same thread.
  # Its connect and native thread share one project environment load
  # (`HalC2.ProjectEnvironment.once/1`).
  defp begin_turn(state, turn) do
    state = goal_thread(state, turn)
    HalC2.ProjectEnvironment.once(fn -> begin_on_new(begin_on(state, turn), state, turn) end)
  end

  defp begin_on(state, turn) do
    state = Map.drop(state, [:opened_model, :summary])

    case Goals.command(turn) do
      nil -> begin_native_turn(state, turn)
      command -> begin_goal_turn(asked(state), turn, command)
    end
  end

  # An app-server can end at any call that leads to the turn's start, unheard of here until
  # that call meets it. Until Codex may have the prompt (`sending/1`) nothing is lost with
  # it, so the turn begins once more, on a new app-server, from where it `began`; a second
  # end fails it as any failed start (`turn_begun/1`). A stop or an end of the run that came
  # meanwhile starts no app-server, nor does the MC's own shutdown, which ends them all, nor
  # an update that is replacing the CLI.
  defp begin_on_new({:error, reason, state} = failed, began, turn) do
    if ended?(reason) do
      state = if state.conn, do: conn_gone(state), else: state

      if begins_again?(reason, state) do
        Logger.info("codex app-server ended before turn #{turn.ids.run} was sent; starts another")
        state = Map.put(state, :fresh_start, Map.get(began, :fresh_start, false))

        with :ok <- unstopped(state, turn),
             {:error, reason, %{conn: conn} = state} when conn != nil <- begin_on(state, turn) do
          {:error, reason, if(ended?(reason), do: conn_gone(state), else: state)}
        end
      else
        {:error, reason, state}
      end
    else
      failed
    end
  end

  defp begin_on_new(begun, _began, _turn), do: begun

  defp begins_again?(reason, state) do
    not is_map_key(state.turn, :sent) and not HalC2.Subprocess.Priority.not_started?(reason) and
      not HalC2.Orchestration.Recovery.stopping?() and
      not HalC2.ProviderUpdates.running?("codex")
  end

  # Whether `reason`, what a call or a step failed with, is the app-server's end and not an
  # answer of Codex's (`HalC2.JsonRpc.Connection`).
  defp ended?(:closed), do: true
  defp ended?(%{"ended" => true}), do: true
  defp ended?({step, reason}) when step in @start_steps, do: ended?(reason)
  defp ended?(_reason), do: false

  defp begin_native_turn(state, turn) do
    with {:ok, state} <- version_gate(state, turn),
         {:ok, state} <- connect(state, turn),
         {:ok, state, turn} <- open_thread(state, turn),
         :ok <- unstopped(state, turn),
         {:ok, native_turn, state, turn} <- send_turn(state, turn),
         {:ok, %{turn: %{}} = state} <- native_turn_started(state, turn, native_turn) do
      resume_waiting_goal(state)
    end
  end

  # A stop that came while the thread opened keeps the prompt from Codex (#1737), and
  # so does a run that ended meanwhile, as its thread's delete ends it (#612).
  defp unstopped(state, turn) do
    cond do
      stop_requested?(%{state | turn: turn}) -> {:error, :stopped, state}
      run_ended?(%{state | turn: turn}) -> {:error, :ended, state}
      true -> :ok
    end
  end

  # A Stop the thread recorded that the save does not hold as sent: the MC went between
  # the two, before this runtime asked Codex to stop or before it saved that it had.
  # The interrupt goes out now, or the turn would run on (hal-c2#3375).
  defp resend_stop(%{turn: %{}, stopped: false} = state) do
    if stop_requested?(state) do
      {:reply, _, state} = handle_call(:interrupt, nil, state)
      state
    else
      state
    end
  end

  defp resend_stop(state), do: state

  # What a rewind past the provider turn must know of what Codex was sent for `turn`
  # (`HalC2.Orchestration.Rollback`): the thread's history went in as Codex's own, or it had
  # nothing to say (`noInput`). An MC from before `noInput` would count the latter's message
  # and drop one the user kept, so it finds what makes it leave the native thread instead.
  defp sent(%{given_history: true}), do: %{"givenHistory" => true}

  defp sent(turn),
    do: if(codex_input(turn) == [], do: %{"givenHistory" => true, "noInput" => true}, else: %{})

  # The run is Codex's turn `native_turn` from here.
  defp native_turn_started(state, turn, native_turn) do
    at = Entities.now()
    ids = Map.put(turn.ids, :provider_turn, "provider-turn:codex:#{native_turn}")

    turn =
      %{turn | ids: ids}
      |> Map.put(:native_turn_id, native_turn)
      |> Map.put(:initial_echo, user_message_key(codex_input(turn)))

    # As `started/1` does, with Codex's native turn and thread.
    TurnWatch.claim(state.thread_id, ids.run)
    # Codex can leave the turn's tier out of its rollout; Usage prices it at this. Codex
    # took the prompt, so the turn runs whatever happens to the run below. Kept before
    # the run shows as running, so a Usage scan that sees it running prices it; the
    # call never raises or waits on a missing store, so it cannot keep the commit below
    # from landing.
    if tier = service_tier(turn), do: HalC2.Usage.asked_codex_tier(native_turn, tier)
    state = begin_usage(state, native_turn, ids.run)

    commit_active(state, ids.run, fn stream ->
      [
        Orchestration.create(
          "provider-turn",
          ids.provider_turn,
          state
          |> provider_turn(ids, native_turn, turn.run_ordinal, at)
          |> Map.merge(turn_tokens(state, stream, native_turn, false))
          |> Map.merge(sent(turn))
        ),
        Orchestration.upsert(
          stream,
          "run-attempt",
          ids.attempt,
          &Map.merge(&1, %{
            "status" => "running",
            "providerTurnId" => ids.provider_turn,
            "startedAt" => at
          })
        ),
        Orchestration.upsert(
          stream,
          "run",
          ids.run,
          &Map.merge(&1, %{
            "status" => "running",
            "startedAt" => run_clock(stream, ids.run, at)
          })
        ),
        Orchestration.upsert(
          stream,
          "node",
          ids.root_node,
          &Map.merge(&1, %{"status" => "running", "providerTurnId" => ids.provider_turn})
        ),
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &(Map.merge(&1, %{
              "status" => "active",
              "nativeThreadRef" => Entities.provider_ref(state.native_thread_id),
              "updatedAt" => at
            })
            |> took(turn))
        ),
        Orchestration.upsert(
          stream,
          "thread",
          ids.thread,
          &Map.put(&1, "activeProviderThreadId", ids.provider_thread)
        )
        # Codex answering `turn/start` took the prompt.
        | confirmed(stream, ids)
      ] ++ Orchestration.run_taken(stream, ids.run)
    end)
    |> case do
      :ok ->
        state = state |> Map.put(:last_turn, native_turn) |> Map.put(:turn, turn)
        observe_started(state)
        state = mcp_notices(state)
        # The model Codex opened the thread on, else the one `turn/start` named, which
        # Codex runs unless it reroutes the turn (`model/rerouted`).
        {opened, state} = Map.pop(state, :opened_model)
        {:ok, AppliedModel.record(state, opened || turn.model)}

      # The run ended while Codex started its turn: nothing wants the turn now. Codex
      # took the prompt all the same, which the run's start says: a run that ended
      # unstarted sent nothing (`HalC2.Orchestration.Handoff.plan/6`). The agent got
      # the message, so it closes what it answers, as the boot repair would.
      :ended ->
        commit(state, fn stream ->
          [
            Orchestration.upsert(
              stream,
              "run",
              ids.run,
              &(&1 && Map.update(&1, "startedAt", at, fn started -> started || at end))
            ),
            Orchestration.upsert(
              stream,
              "provider-thread",
              ids.provider_thread,
              &(&1 && took(&1, turn))
            )
          ] ++ Orchestration.run_taken(stream, ids.run)
        end)

        native_call(state.conn, "turn/interrupt", %{
          "threadId" => state.native_thread_id,
          "turnId" => native_turn
        })

        # A conversation the turn opened holds its prompt under an id the MC never
        # learnt, which no handoff counts: the next turn opens its own instead. A fork's
        # it did learn (`forked/2`): the next turn resumes that one by it.
        native = if state.native_thread_id == turn.native_thread_id, do: turn.native_thread_id

        {:ok, %{state | turn: nil, native_thread_id: native}}
    end
  end

  # The provider turn of Codex's turn `native`, with the native thread it ran in, which
  # a rewind to it resumes once the thread has gone on in another (`Rollback`, #3415).
  defp provider_turn(state, ids, native, ordinal, at) do
    ids
    |> Entities.provider_turn(native, ordinal, at)
    |> then(
      &if(is_binary(state.native_thread_id),
        do: Map.put(&1, "nativeThreadRef", Entities.provider_ref(state.native_thread_id)),
        else: &1
      )
    )
  end

  # Where the provider thread stands after a rewind: in an older native thread it went
  # back to, its runs begin where that thread's did.
  defp rewound(nil, _plan), do: %{"nativeThreadRef" => nil}

  defp rewound(id, %{head_since: since}) when is_integer(since),
    do: %{"nativeThreadRef" => Entities.provider_ref(id), "nativeSinceRunOrdinal" => since}

  defp rewound(id, _plan), do: %{"nativeThreadRef" => Entities.provider_ref(id)}

  # An older native thread Codex no longer has gave way to a new, empty one: the
  # provider thread leaves it, and the next run hands the new conversation the thread
  # (`HalC2.Orchestration.Handoff`). Back in one that has no turns after the target,
  # nothing is dropped.
  defp rewind(_state, %{head_since: since}, true) when is_integer(since),
    do: {:ok, %{"thread" => %{"id" => nil}}}

  defp rewind(state, %{drop: 0}, _fresh),
    do: {:ok, %{"thread" => %{"id" => state.native_thread_id}}}

  defp rewind(state, plan, _fresh), do: rewind(state, plan)

  # Paginated threads (current Codex) cut history before a turn; legacy threads
  # only take a count of turns to drop, which are the user's messages to them.
  defp rewind(state, plan) do
    thread = state.native_thread_id
    messages = Map.get(plan, :drop_messages, plan.drop)

    revert =
      if plan.first_dropped,
        do:
          Connection.call(state.conn, "thread/revert", %{
            "threadId" => thread,
            "beforeTurnId" => plan.first_dropped
          }),
        else: {:error, :no_turn_id}

    case revert do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        cond do
          not (reason == :no_turn_id or unknown_method?(reason, "thread/revert")) ->
            {:error, reason}

          # Asked before, perhaps with effect: the same count would drop earlier turns.
          plan[:repeat] ->
            {:error,
             %{"message" => "this Codex only drops turns by count, which is not safe to repeat"}}

          # Turns none of the user's messages opened are not ones Codex can count.
          messages == 0 ->
            {:ok, %{"thread" => %{"id" => thread}}}

          true ->
            Connection.call(state.conn, "thread/rollback", %{
              "threadId" => thread,
              "numTurns" => messages
            })
        end
    end
  end

  # Whether `reason` is an app-server (an older Codex) saying it has no `method`: -32601,
  # or -32600 naming it as an unknown variant, since a method it cannot deserialize into
  # its request type never reaches dispatch. A refusal of the request itself (a revert of
  # a legacy-history thread on a Codex that has no `thread/rollback` either) is Codex's
  # answer, not a cue to fall back.
  defp unknown_method?(%{"code" => -32601}, _method), do: true

  defp unknown_method?(%{"code" => -32600, "message" => message}, method)
       when is_binary(message) do
    message = String.downcase(message)

    String.contains?(message, method) and
      (String.contains?(message, "unknown variant") or
         String.contains?(message, "unknown method"))
  end

  defp unknown_method?(_reason, _method), do: false

  # An approval's reason when Codex gave one, else what it wants to do.
  defp reason_or(params, fallback) do
    case params["reason"] do
      reason when is_binary(reason) -> if String.trim(reason) == "", do: fallback, else: reason
      _ -> fallback
    end
  end

  # What a file-change approval is for when Codex gives no reason: each file with
  # what would be done to it (the first 20, the rest counted), or the folder it
  # wants to write under (`codexFileChangeApprovalPrompt`). The request itself
  # may name no files: they are the ones Codex listed when it started the change
  # the request belongs to (`item/started`, kept in `state.file_changes`).
  defp file_change_prompt(state, params) do
    case reason_or(params, nil) do
      reason when is_binary(reason) ->
        reason

      _ ->
        lines = file_change_lines(state, params)

        cond do
          lines != [] ->
            described = Enum.take(lines, 20)
            remaining = length(lines) - length(described)
            text = Enum.join(described, "\n")
            if remaining > 0, do: "#{text}\n+#{remaining} more", else: text

          is_binary(params["grantRoot"]) and String.trim(params["grantRoot"]) != "" ->
            String.trim(params["grantRoot"])

          true ->
            nil
        end
    end
  end

  defp file_change_lines(_state, %{"fileChanges" => %{} = changes}) when map_size(changes) > 0 do
    for {path, change} <- Enum.sort_by(changes, fn {path, _change} -> path end) do
      move = if change["type"] == "update", do: change["move_path"]
      if move, do: "#{change["type"]} #{path} -> #{move}", else: "#{change["type"]} #{path}"
    end
  end

  defp file_change_lines(state, params) do
    for change <- Map.get(state, :file_changes, %{})[params["itemId"]] || [] do
      kind = change["kind"] || %{}
      move = if kind["type"] == "update", do: kind["move_path"]

      if move,
        do: "#{kind["type"]} #{change["path"]} -> #{move}",
        else: "#{kind["type"]} #{change["path"]}"
    end
  end

  # The text of a Codex user message item, from its content parts.
  defp user_message_text(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _ -> ""
    end)
    |> Enum.join("")
  end

  defp user_message_text(_content), do: ""

  # What identifies a user message: its text and its images. A `userMessage` item
  # carries no id of the steer it records (`turn/steer` answers with the turn's id
  # only), so the whole input is the key, and an attachment-only steer is not `""`.
  defp user_message_key(content) when is_list(content) do
    {user_message_text(content), for(%{"type" => "image", "url" => url} <- content, do: url)}
  end

  defp user_message_key(_content), do: {"", []}

  # The turn's own prompt is echoed as a `userMessage` too, first: it is consumed once,
  # never taken for a steer that happens to carry the same input.
  defp steer_read(%{turn: %{initial_echo: key} = turn} = state, key),
    do: %{state | turn: Map.delete(turn, :initial_echo)}

  defp steer_read(%{turn: %{unread_steers: [_ | _] = steers}} = state, key),
    do: %{state | turn: %{state.turn | unread_steers: List.keydelete(steers, key, 0)}}

  defp steer_read(state, _key), do: state

  # A turn stopped or failed before Codex took in the steers it accepted drops them, as
  # does one that ended while it waited to retry an overloaded turn with them, and the
  # next turn never sees them (hal-c2#3331, hal-c2#3437): the thread quotes each and asks
  # for it again.
  defp announce_unread(%{turn: turn} = state, status) do
    held = (state[:overload] || %{})[:steers] || []
    texts = for message <- unread_messages(turn) ++ held, do: message.text

    if texts == [] do
      state
    else
      titles = {"Codex never read your steer", "Codex never read your steers"}
      ended = if status == "failed", do: "failed", else: "stopped"
      fields = UnreadSteers.notice(texts, titles, "The turn #{ended} before Codex read")
      native = "unread-steers:#{turn.ids.run}:#{System.unique_integer([:positive])}"

      state
      |> ensure_item(native, :notice, fields)
      |> finish_item(native, "completed", & &1)
      |> Map.update!(:turn, &Map.put(&1, :unread_steers, []))
    end
  end

  # A notice in the turn under way for each MCP server that failed to start and that no
  # turn showed yet.
  defp mcp_notices(%{turn: %{native_turn_id: turn}} = state) when is_binary(turn) do
    for {name, %{shown: false, error: error}} <- Map.get(state, :mcp_failures, %{}),
        reduce: state do
      state ->
        # An id of its own: a server tried again in the turn may fail again.
        native = "mcp-startup-failed:#{HalC2.Environment.uuid4()}"
        fields = %{"title" => "MCP server #{name} failed to start", "message" => error}

        state
        |> ensure_item(native, :notice, fields)
        |> finish_item(native, "completed", & &1)
        |> put_in([:mcp_failures, name, :shown], true)
    end
  end

  defp mcp_notices(state), do: state

  defp mcp_error(name, error) do
    case is_binary(error) and String.trim(error) do
      said when said in [false, ""] -> "MCP server #{name} failed to start."
      said -> said
    end
  end

  # The steers Codex accepted in the turn and never took in, oldest first. A runtime
  # upgraded in place may hold them as their text alone.
  defp unread_messages(turn) do
    for {_key, message} <- Map.get(turn, :unread_steers, []) do
      if is_binary(message), do: %{text: message, attachments: []}, else: message
    end
  end

  # Codex's `spawnAgent` tool: each thread it starts is a subagent of this turn.

  # A persistent tool call that ends after its turn: its item, kept running since,
  # finishes with what the call came back with.
  defp persistent_done(state, native, item) do
    {handle, persistent} = Map.pop(state.persistent, native)
    fields = tool_fields(item)
    status = if item["status"] == "failed", do: "failed", else: "completed"

    state = %{state | persistent: persistent, items: Map.put(state.items, native, handle)}
    state = finish_item(state, native, status, &Map.merge(&1, fields))
    %{state | items: Map.delete(state.items, native)}
  end

  # Codex's fuller explanation when it gives one, else its short message.
  defp error_text(error) do
    case String.trim(error["additionalDetails"] || "") do
      "" -> error["message"] || "Codex reported an error"
      details -> details
    end
  end

  # The end of a turn let go of before it started (`begin_turn/2`).

  # What Codex said on its way out is the only account of why it died: a wrapper
  # script that failed, a config it could not read.
  defp stopped_while_starting(%{"stderr" => said}) when said != "",
    do: "The provider stopped while starting the turn. It said:\n#{said}"

  defp stopped_while_starting(_exit), do: "The provider stopped while starting the turn."

  defp rpc_message(%{"message" => message}) when is_binary(message), do: message

  defp rpc_message({step, reason}) when step in @start_steps,
    do: rpc_message(reason)

  defp rpc_message(reason), do: ProviderEnding.words(reason)

  # Whether the user always allowed this kind of request for the session
  # (`HalC2.Codex.Allowances`). A turn being stopped starts nothing more unasked.
  defp allowed?(%{turn: %{}, interrupting: nil} = state, method, params),
    do: Allowances.allowed?(state.allowances, Allowances.kind(method, params))

  defp allowed?(_state, _method, _params), do: false

  defp accept_allowed(state, rpc_id, method) do
    told = codex_decision(answerable(method, rpc_id), "accept", true)
    Connection.respond(state.conn, rpc_id, {:ok, %{"decision" => told}})
  end

  # The older approval methods take their answers in other words.
  defp answerable(method, rpc_id) when method in ["execCommandApproval", "applyPatchApproval"],
    do: {:legacy, rpc_id}

  defp answerable(_method, rpc_id), do: rpc_id

  # What Codex is told. A session answer has it remember that exact command, patch or host
  # until its session ends, whatever mode the user moves the thread to, and nothing takes
  # that back. So a request `HalC2.Codex.Allowances` can remember is accepted this once, and
  # only one that it cannot (`:untracked`) gets the session answer, from the user alone.
  # Codex has no "always"; the closest is for the rest of the session.
  defp codex_decision({:untracked, request}, decision, true)
       when decision in ["acceptForSession", "acceptAlways"] do
    if match?({:legacy, _}, request), do: "approved_for_session", else: "acceptForSession"
  end

  defp codex_decision({:untracked, request}, decision, by_user?),
    do: codex_decision(request, decision, by_user?)

  defp codex_decision({:legacy, _rpc_id}, decision, _by_user?) do
    case once(decision) do
      "accept" -> "approved"
      "cancel" -> "abort"
      _ -> "denied"
    end
  end

  defp codex_decision(_rpc_id, decision, _by_user?), do: once(decision)

  defp once(decision) when decision in ["acceptForSession", "acceptAlways"], do: "accept"
  defp once(decision), do: decision

  # An agent that answers for the user (`"byAgent"`) decides this request, not the next.
  defp by_user?(response), do: response["byAgent"] != true

  defp answered(state, request_id, response) do
    decision = response["decision"] || "decline"
    thread = HalC2.Streams.get(state.thread_id, "thread", state.thread_id) || %{}
    mode = thread["runtimeMode"] || "full-access"

    allowances =
      Allowances.answered(state.allowances, request_id, decision, mode, by_user?(response))

    %{state | allowances: allowances}
  end

  # Codex's reason is the prompt; what approving allows is the approval's own reason, which
  # clients show in full.
  defp ask_approval(state, id, "item/permissions/requestApproval", params) do
    %{kind: kind, text: text, grant: grant} =
      HalC2.Codex.Permissions.read(params["permissions"])

    native = params["approvalId"] || params["itemId"] || "request-#{id}"
    options = HalC2.Codex.Permissions.options()
    fields = %{"reason" => text}

    {state, request_id} =
      open_request(flush(state), native, kind, params["reason"], options, fields)

    request = {:permissions, id, grant, {params["threadId"], params["turnId"]}}
    %{state | requests: Map.put(state.requests, request_id, request)}
  end

  defp ask_approval(state, id, method, params) do
    {kind, prompt} =
      case method do
        "item/commandExecution/requestApproval" ->
          {"command", reason_or(params, params["command"])}

        "item/fileChange/requestApproval" ->
          {"file-change", file_change_prompt(state, params)}

        # An older Codex's approvals: its command is a list of words, and its patch
        # lists the files the way `file_change_prompt/1` reads them.
        "execCommandApproval" ->
          command =
            case params["command"] do
              words when is_list(words) -> Enum.join(words, " ")
              command -> command
            end

          {"command", reason_or(params, command)}

        "applyPatchApproval" ->
          {"file-change", file_change_prompt(state, params)}
      end

    native =
      params["approvalId"] || params["itemId"] || params["callId"] || "request-#{id}"

    {state, request_id} = open_request(flush(state), native, kind, prompt)

    allows = Allowances.kind(method, params)
    request = answerable(method, id)
    request = if allows, do: request, else: {:untracked, request}
    allowances = Allowances.asked(state.allowances, request_id, allows)

    %{state | requests: Map.put(state.requests, request_id, request), allowances: allowances}
  end

  # The app-server request id a pending request is waiting to answer.
  defp request_rpc_id({:question, id, _question_ids}), do: id
  defp request_rpc_id({:elicitation, id, _params}), do: id
  defp request_rpc_id({:permissions, id, _grant, _turn}), do: id
  defp request_rpc_id({:untracked, request}), do: request_rpc_id(request)
  defp request_rpc_id({:legacy, id}), do: id
  defp request_rpc_id(id), do: id

  # A sandboxed review's app-server runs in its sandbox (#1412) with the sandbox's
  # environment only: no instance command, variables or home of this machine's, and
  # nothing durable, since an exec stream ends with the MC.
  defp connect(%{conn: nil} = state, %{sandbox: true, ids: ids} = turn) do
    with {:ok, sandbox} <- HalC2.OpenShell.Review.for_turn(turn),
         {:ok, conn} <-
           Connection.start_link(
             cmd: HalC2.OpenShell.Review.command(turn, "codex"),
             sandbox: sandbox,
             handler: self(),
             log: ids.thread,
             program: "Codex App Server",
             max_message: max_message(),
             stderr_tail: true,
             eof_grace: 250
           ),
         {:ok, _} <- initialize(conn) do
      Connection.notify(conn, "initialized", nil)

      {:ok,
       state
       |> Map.put(:last_turn, nil)
       |> Map.merge(%{
         conn: conn,
         conn_instance: Entities.instance(ids),
         launch_tables: [],
         sandboxed: true
       })}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  # Hardened AgentSandbox review: Codex routes strictly through the per-review
  # CLIProxyAPI gateway (`ReviewSandbox.launch_args/1` + `AgentSandbox.env/2`)
  # with an isolated `CODEX_HOME`, no host `launch_args`/`instance_env`, and
  # `sandboxed: true` so quota updates, generated images, and late token usage
  # notifications all respect the review sandbox boundary.
  defp connect(%{conn: nil} = state, %{ids: ids, review_sandbox: true} = turn) do
    instance = Entities.instance(ids)
    cmd = HalC2.Codex.Installation.command(instance)
    args = HalC2.ReviewSandbox.launch_args(turn)
    env = HalC2.Codex.Provider.app_server_env([])

    with {:ok, conn} <-
           Connection.start_link(
             cmd: cmd ++ args,
             handler: self(),
             cd: turn.cwd,
             env: env,
             log: turn.ids.thread,
             durable: turn.ids.thread,
             contain: Map.get(turn, :contain),
             program: "Codex App Server",
             max_message: max_message(),
             stderr_tail: true,
             eof_grace: 250
           ),
         {:ok, _} <- initialize(conn) do
      Connection.notify(conn, "initialized", nil)

      {:ok,
       state
       |> Map.put(:last_turn, nil)
       |> Map.merge(%{
         conn: conn,
         conn_instance: instance,
         conn_binary: HalC2.Codex.Installation.fingerprint(instance, cmd),
         launch_tables: [],
         sandboxed: true
       })}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp connect(%{conn: nil} = state, %{ids: ids} = turn) do
    instance = Entities.instance(ids)
    # Read before Codex starts: a login that changes as it does is not taken for the one it has.
    login = HalC2.Codex.ChatGpt.login_id(instance)

    cmd = HalC2.Codex.Installation.command(instance)

    # The instance's variables in settings (such as CODEX_HOME) reach Codex, over the
    # home its settings name (`HalC2.Codex.Home`), and both over the project's
    # environment when the project loads it. A managed instance's shadow home wins.
    env = HalC2.Codex.Home.instance_env(instance)

    with {:ok, launch} <- HalC2.Codex.Provider.launch_args(instance),
         {:ok, home} <- home_env(instance),
         env =
           HalC2.ProjectEnvironment.for_turn(
             turn,
             HalC2.Codex.Provider.app_server_env(home ++ env),
             cmd ++ launch
           ),
         # The project's environment may name the home a profile is read from, but not a
         # sandboxed project's: that one stays hidden (`HalC2.AgentSandbox.Carried`), since
         # the MC would read outside the sandbox what the agent wrote there.
         {:ok, args} <- HalC2.Codex.Provider.app_server_args(instance, turn.cwd, env),
         binary = HalC2.Codex.Installation.fingerprint(instance, cmd),
         # In an agent sandbox no other copy takes over.
         started =
           if(Map.get(turn, :contain) == nil, do: HalC2.ProviderCli.starting(instance, cmd)),
         {:started, {:ok, conn}, _} <-
           {:started,
            Connection.start_link(
              cmd: cmd ++ args,
              handler: self(),
              cd: turn.cwd,
              env: env,
              cli: started,
              log: turn.ids.thread,
              durable: turn.ids.thread,
              # The agent sandbox the project asks for (`HalC2.AgentSandbox`), or nil.
              contain: Map.get(turn, :contain),
              program: "Codex App Server",
              max_message: max_message(),
              stderr_tail: true,
              # One that closes its output and runs on fails its calls now (upstream #24600).
              eof_grace: 250
            ), started},
         {:started, {:ok, _}, _} <- {:started, initialize(conn), started} do
      Connection.notify(conn, "initialized", nil)
      HalC2.ProviderCli.worked(started)
      # A new app-server's turns are its own: an id an earlier connection used
      # is not an earlier run's turn here.
      {:ok,
       state
       |> Map.put(:last_turn, nil)
       |> Map.merge(%{
         conn: conn,
         conn_instance: instance,
         conn_binary: binary,
         conn_managed: HalC2.Codex.ChatGpt.managed?(instance),
         conn_login: login,
         launch_tables: launch_tables(args)
       })}
    else
      # Another installed Codex takes the place of one that ended as it started.
      {:started, {:error, reason}, started} ->
        if HalC2.ProviderCli.failover(started, reason) == :next,
          do: connect(state, turn),
          else: {:error, reason, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # The app-server runs with its instance's command, variables and home, so a turn on
  # another instance of Codex needs its own: the open one, and the commands it left
  # running, stop, and the turn opens the thread it has there. One whose instance is
  # not known (started before a hot update) may run as another account, so it is
  # replaced too. So is one started from a Codex that is no longer the one the
  # instance runs (upgraded, or another earlier on the PATH): Codex's backend serves
  # each client version its own models, so an old app-server refuses models the
  # picker, read from the new Codex, offers. And so is one whose instance changed since
  # between the Codex CLI's login and the account HAL-C2 connects, or was signed in or out
  # through HAL-C2 since: it holds the other login.
  #
  # One that has exited may not have been heard of here yet: its connection still winds
  # down, or its end of output is on the way. So the open one is asked what the turn
  # needs of it anyway, its reasoning summary, before anything is sent for the turn, and
  # one that has gone is replaced as if its exit had come first.
  defp connect(state, %{ids: ids} = turn) do
    if keeps_conn?(state, turn) do
      case reasoning_summary(state.conn, turn.cwd) do
        :gone -> state |> conn_gone() |> connect(turn)
        summary -> {:ok, Map.put(state, :summary, summary)}
      end
    else
      if state.conn_instance == Entities.instance(ids), do: log_replaced(state)

      # Pending requests are a turn's: every request handler needs a running
      # turn and `end_turn/3` cancels and clears them, so none is live here.
      # Settle any that somehow remain anyway — their rpc ids belong to the
      # app-server being stopped, never to the new instance's.
      # Subagents an earlier turn left running end with the app-server that held
      # their threads: nothing will report them again.
      state =
        state
        |> cancel_requests()
        |> end_background("interrupted")
        |> finish_subagents("interrupted")

      Process.unlink(state.conn)
      stop_conn(state.conn)
      connect(%{state | conn: nil, native_thread_id: nil, compacted: false}, turn)
    end
  end

  # What the app-server's `:EXIT` does with no turn on it, for one found gone before that
  # was handled: it is taken here, or ignored once it comes, being another connection's.
  defp conn_gone(%{conn: conn} = state) do
    stop_conn(conn)

    reason =
      receive do
        {:EXIT, ^conn, reason} -> reason
      after
        # The link's exit is here once the connection has stopped: only a bound.
        1_000 -> :noproc
      end

    ProviderEnding.log("codex", state.thread_id, false, reason)

    state =
      if HalC2.Orchestration.Recovery.stopping?(),
        do: state,
        else: state |> finish_subagents("failed") |> end_background("failed")

    %{GeneratedImages.forget(state) | conn: nil, native_thread_id: nil, compacted: false}
  end

  # The app-server's longest message: one line of history, or of a tool's output. Upstream
  # ends the session on a longer one too (#19733).
  defp max_message,
    do: Application.get_env(:hal_c2, :codex_max_message_bytes, 128 * 1024 * 1024)

  # Whether `turn` runs on the open app-server (`connect/2`).
  defp keeps_conn?(%{conn: conn} = state, %{ids: ids}) when conn != nil,
    do:
      state.conn_instance == Entities.instance(ids) and current_binary?(state) and
        current_login?(state)

  defp keeps_conn?(_state, _turn), do: false

  # A sandboxed review's app-server runs the sandbox's Codex, never this machine's.
  # One adopted from an earlier MC (`:unknown`) is checked like any other.
  defp current_binary?(%{sandboxed: true}), do: true

  defp current_binary?(state),
    do: installed(state) in [nil, Map.get(state, :conn_binary, :unknown)]

  # One started before the field was, or by a review's sandbox, says nothing.
  defp current_login?(%{sandboxed: true}), do: true

  defp current_login?(%{conn_managed: managed?, conn_instance: instance} = state)
       when is_boolean(managed?) do
    managed? == HalC2.Codex.ChatGpt.managed?(instance) and
      (not managed? or
         Map.get(state, :conn_login, :unknown) in [
           :unknown,
           HalC2.Codex.ChatGpt.login_id(instance)
         ])
  end

  defp current_login?(_state), do: true

  defp installed(%{conn_instance: instance}),
    do:
      HalC2.Codex.Installation.fingerprint(
        instance,
        HalC2.Codex.Installation.command(instance)
      )

  defp log_replaced(state) do
    started = inspect(Map.get(state, :conn_binary, :unknown))

    why =
      if current_login?(state),
        do: "started from #{started}, now #{inspect(installed(state))}",
        else: "its instance's login changed"

    Logger.info("codex app-server restarts: " <> why)
  end

  defp duration(ms) when ms < 1000, do: "#{ms} ms"
  defp duration(ms), do: "#{div(ms, 1000)} seconds"

  # An app-server that dies at once can stop its connection before this call reaches
  # it; the call then fails with its exit and what it printed (`Connection.gone/2`).
  # One that does not answer in time (hung while starting) fails the waiting run and
  # is stopped, as is one that refuses: the connection is not kept, so the next run
  # starts a fresh app-server with the settings it has then (upstream #26555).
  defp initialize(conn) do
    timeout = Application.get_env(:hal_c2, :codex_initialize_timeout_ms, 30_000)

    reply =
      try do
        Connection.call(conn, "initialize", initialize_params(), timeout)
      catch
        :exit, {:timeout, _} ->
          {:error, "the Codex App Server did not answer within #{duration(timeout)}"}

        :exit, reason ->
          Connection.gone(conn, reason)
      end

    with {:error, _} <- reply do
      Process.unlink(conn)
      stop_conn(conn)
    end

    reply
  end

  defp initialize_params do
    %{
      "clientInfo" => %{
        "name" => "hal_c2_desktop",
        "title" => "HAL-C2 Desktop",
        "version" => "0.1.0"
      },
      "capabilities" => %{
        "experimentalApi" => true,
        "optOutNotificationMethods" => ["turn/diff/updated"],
        "extensions" => HalC2.McpApps.client_extensions()
      }
    }
  end

  # An app-server that has just exited (its `:EXIT` not handled yet) is already stopped.
  defp stop_conn(conn) do
    Connection.stop(conn)
  catch
    :exit, _ -> :ok
  end

  # A shadow home that cannot be made fails the turn before Codex starts: running
  # against the shared home instead would sign the turn in as another account.
  defp home_env(instance) do
    case HalC2.Codex.Home.env(instance) do
      {:ok, env} ->
        {:ok, env}

      {:error, reason} ->
        Logger.warning("codex shadow home not prepared: #{reason}")
        {:error, "Failed to materialize the Codex shadow home."}
    end
  end

  # A session carried from another machine that this Codex cannot open (a newer
  # Codex wrote it, say) starts a new thread with the handoff instead, and the user
  # is told.
  defp open_thread(state, %{fork: %{carried: true}} = turn) do
    case ensure_native_thread(state, turn) do
      {:ok, state} ->
        {:ok, state, turn}

      {:error, reason, state} ->
        # An app-server that ended says nothing of the session: the next one opens it.
        if ended?(reason) do
          {:error, reason, state}
        else
          turn = HalC2.Orchestration.Handoff.not_carried(turn)

          with {:ok, state} <- ensure_native_thread(state, turn) do
            not_carried(state, turn, rpc_message(reason))
            {:ok, state, turn}
          end
        end
    end
  end

  defp open_thread(state, turn) do
    with {:ok, state} <- ensure_native_thread(state, turn), do: {:ok, state, turn}
  end

  # Starts `turn` (as `shape` leaves it) in Codex. A thread Codex no longer had
  # starts afresh with the whole thread (`HalC2.Orchestration.Handoff.fresh_start/2`),
  # and only a turn that goes to `turn/start` hands it: a goal command that sends
  # Codex no text (`begin_goal_turn/3`) leaves that to the next turn that does.
  defp send_turn(state, turn, shape \\ & &1) do
    {state, turn} = HalC2.Orchestration.Handoff.fresh_start(state, turn)

    case give_history(state, shape.(turn)) do
      {:ok, turn} ->
        case start_native_turn(state, turn) do
          {:ok, native_turn, state} ->
            {:ok, native_turn, Map.delete(state, :unused), turn}

          # The next turn hands the thread to a conversation that does not have it yet.
          {:error, reason, state} when is_map_key(turn, :given_history) ->
            {:error, reason, left(state)}

          {:error, reason, state} ->
            {:error, reason, unsent_fresh(state, turn)}
        end

      {:error, reason} ->
        {:error, reason, left(state)}
    end
  end

  # The native thread is left for a new one the next turn opens.
  defp left(state), do: Map.drop(%{state | native_thread_id: nil}, [:unused, :fresh_start])

  # The thread's earlier conversation, which the turn carries ahead of the user's text
  # (`Handoff.ahead/2`), given to Codex as its thread's own history, so that the message is
  # only what the user wrote. What the plugins put ahead goes in as the user's words, which
  # it reads as in front of a message; the conversation goes in as Codex marks what it is
  # to trust no further than a document, as it holds what other agents and tools said.
  # Only a native thread that has run nothing takes it (`:unused`), since a rewind of Codex
  # cannot take it back out (`givenHistory` on the provider turn, `sent/1`). What a conversation
  # already going missed stays ahead of the message, as does all of it on a Codex from
  # before `thread/inject_items` (0.121), and what a resume with nothing else to say is
  # handed (`Handoff.bare_resume?/1`).
  defp give_history(state, turn) do
    with true <- state.native_thread_id != nil and state[:unused] == state.native_thread_id,
         {items, text} <- history_items(turn),
         false <- turn[:resume] == true and String.trim(text) == "" do
      case inject(state, items) do
        {:ok, _} -> {:ok, Map.merge(turn, %{text: text, given_history: true})}
        {:error, reason} -> not_given(turn, reason)
      end
    else
      _ -> {:ok, turn}
    end
  end

  defp not_given(turn, reason) do
    if unknown_method?(reason, "thread/inject_items") do
      {:ok, turn}
    else
      case step_failure(:turn_start, reason) do
        {step, reason} ->
          {:error,
           {step, "it did not take the thread's earlier conversation: #{rpc_message(reason)}"}}

        gone ->
          {:error, gone}
      end
    end
  end

  defp inject(state, items) do
    native_call(state.conn, "thread/inject_items", %{
      "threadId" => state.native_thread_id,
      "items" => items
    })
  catch
    :exit, {:timeout, _} -> {:error, "Codex did not answer in time"}
  end

  # What the turn carries ahead of its text as items of Codex's history, with the text
  # left; nil when that is nothing but the plugins' context.
  defp history_items(%{history: history, text: text} = turn) when is_binary(history) do
    ahead = history <> "\n\n"

    with true <- String.starts_with?(text, ahead),
         {context, conversation} when conversation != "" <-
           apart(history, Map.get(turn, :shape_context)) do
      {Enum.map(List.wrap(context), &message_item("user", &1)) ++
         [context_item("conversation", %{"kind" => "untrusted", "value" => conversation})],
       binary_part(text, byte_size(ahead), byte_size(text) - byte_size(ahead))}
    else
      _ -> nil
    end
  end

  defp history_items(_turn), do: nil

  # The plugins' context and the conversation of a turn's history. The context comes first,
  # or last where a carried session gave way to the transcript (`open_thread/2`).
  defp apart(history, nil), do: {nil, history}
  defp apart(context, context), do: {context, ""}

  defp apart(history, context) do
    cond do
      String.starts_with?(history, context <> "\n\n") ->
        {context, String.replace_prefix(history, context <> "\n\n", "")}

      String.ends_with?(history, "\n\n" <> context) ->
        {context, String.replace_suffix(history, "\n\n" <> context, "")}

      true ->
        {nil, history}
    end
  end

  # A turn that started afresh but Codex refused to start leaves the new conversation
  # as empty as it found it: the next turn hands it the thread. Deliberately so for
  # every refusal, even one Codex may have taken the text for (a timed-out
  # `turn/start`, or one answered with an earlier run's turn): the thread handed
  # twice beats a conversation that never had it.
  defp unsent_fresh(state, %{fresh_start: true}), do: Map.put(state, :fresh_start, true)
  defp unsent_fresh(state, _turn), do: state

  defp not_carried(state, turn, reason) do
    at = Entities.now()
    id = "turn-item:codex:session-not-carried:#{turn.ids.run}"

    message =
      "Codex on #{HalC2.ThreadArchive.label()} could not continue its own session (#{reason}), so it started a new one with a summary of the conversation."

    commit(state, fn stream ->
      [
        Orchestration.create(
          "turn-item",
          id,
          Entities.turn_item(
            turn.ids,
            id,
            "error",
            Orchestration.next_ordinal(stream),
            "completed",
            at,
            %{
              "title" => "Session not carried",
              "failure" => %{
                "class" => "provider_error",
                "message" => String.slice(message, 0, 4096),
                "code" => "session_not_carried",
                "retryable" => false
              }
            }
          )
        )
      ]
    end)
  end

  # A session Codex archived outside HAL-C2 (its own app, say) is unarchived
  # and the fork tried once more, as is one Codex was too busy for or failed at;
  # any other failure is the fork's own.
  defp fork_call(state, params, source) do
    case open_native(state, "thread/fork", params) do
      {:error, reason} = error ->
        if passing_error?(reason) or
             (archived_error?(reason) and unarchive(state, source) == :ok),
           do: open_native(state, "thread/fork", params),
           else: error

      result ->
        result
    end
  end

  # Codex's app-server says it is overloaded, or that something went wrong inside it.
  defp passing_error?(%{"code" => code}), do: code in [-32001, -32603]
  defp passing_error?(_reason), do: false

  defp archived_error?(reason) do
    not ended?(reason) and
      reason |> rpc_message() |> String.downcase() |> String.contains?("archived")
  end

  defp unarchive(state, thread_id) do
    case native_call(state.conn, "thread/unarchive", %{"threadId" => thread_id}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A live native thread keeps its session while its MCP credential still
  # matches the access settings and its project's trust is the one it was opened
  # with; a flip resumes it with fresh config below, so its tool calls never carry
  # a rotated-away token and a revoked project's configuration is not kept.
  # A sandboxed review's broker token lasts its sandbox, which its thread outlives.
  defp ensure_native_thread(%{native_thread_id: id} = state, %{sandbox: true}) when is_binary(id),
    do: {:ok, state}

  defp ensure_native_thread(%{native_thread_id: id} = state, turn) when is_binary(id) do
    if HalC2.Mcp.prepared?(state.thread_id, Entities.instance(turn.ids)) and
         state.trusted == turn_trusted(turn, state.trusted) do
      {:ok, state}
    else
      ensure_native_thread(%{state | native_thread_id: nil}, turn)
    end
  end

  # A fork point Codex cannot honour (`HalC2.Orchestration.Handoff.fork_boundary/3`)
  # fails the fork's first turn before Codex is asked for anything.
  defp ensure_native_thread(state, %{fork: %{error: message}}),
    do: {:error, message, state}

  # A fork's first turn starts from a copy of the source thread, cut after its turn;
  # a session carried from another machine is forked whole from its rollout's path.
  # A fork at a turn with no native reference (`trim`) is taken whole and then
  # trimmed (`trim_fork/4`); where neither way of cutting works the turn
  # fails saying so. Only the copy is ever cut; the source conversation
  # keeps every turn. A source Codex no longer has leaves the fork a new
  # conversation, handed the thread.
  defp ensure_native_thread(state, %{fork: %{thread: source, turn: last} = fork} = turn) do
    state = state |> workers_only(turn) |> trusted(turn)

    opened = thread_params(state, turn)

    params =
      opened
      |> Map.put("threadId", source)
      # A long thread's turns would pass Codex's transport limit; only the id is read.
      |> Map.put("excludeTurns", true)
      |> then(&if(last, do: Map.put(&1, "lastTurnId", last), else: &1))
      |> then(&if(copy?(fork[:path]), do: Map.put(&1, "path", fork.path), else: &1))

    case fork_call(state, params, source) do
      {:ok, %{"thread" => %{"id" => id}}} ->
        state |> trim_fork(fork, source, id) |> forked(turn)

      {:error, reason} ->
        if not is_map_key(fork, :carried) and source_gone?(reason),
          do: start_over(state, opened),
          else: {:error, reason, state}
    end
    |> opened_with(opened)
  end

  defp ensure_native_thread(state, turn) do
    state = state |> workers_only(turn) |> trusted(turn)
    params = thread_params(state, turn)

    resume = fn ->
      open_native(
        state,
        "thread/resume",
        Map.merge(params, %{"threadId" => turn.native_thread_id, "excludeTurns" => true})
      )
    end

    result =
      if turn.native_thread_id,
        do: resume.(),
        else: start_native(state, params)

    # A session Codex archived outside HAL-C2 is unarchived and resumed once:
    # the same session, not a fresh conversation. Any other resume error is
    # shown as it is below.
    result =
      case result do
        {:error, reason} when turn.native_thread_id != nil ->
          if archived_error?(reason) and unarchive(state, turn.native_thread_id) == :ok,
            do: resume.(),
            else: result

        _ ->
          result
      end

    case result do
      {:ok, %{"thread" => %{"id" => id}} = reply} ->
        state = opened(state, id, reply)
        {:ok, if(turn.native_thread_id, do: state, else: started_thread(state, id))}

      {:error, reason} when turn.native_thread_id != nil ->
        resume_failed(state, params, reason)

      {:error, reason} ->
        {:error, step_failure(:open_session, reason), state}
    end
    |> opened_with(params)
  end

  # A new Codex conversation. A delegated child's says it is a subagent's, so Codex does
  # not count it among the threads a user started (upstream #36525).
  defp start_native(state, params) do
    params =
      if subagent_thread?(state),
        do: Map.put(params, "threadSource", "subagent"),
        else: params

    open_native(state, "thread/start", params)
  end

  # Conversation `id` has run nothing.
  defp started_thread(state, id),
    do: Map.merge(state, %{unused: id, turn_usage: TurnUsage.started(id)})

  # The conversation a fork's first turn opened holds the thread up to the fork point
  # whatever becomes of the turn: kept at once, so the run after one Codex refused, or
  # exited before, goes on in it (#3812). Codex starting the turn moves it on (`took/2`).
  # A session carried from another machine is no fork of a thread, and a later run decided
  # meanwhile, as this one ended, was handed the thread already.
  defp forked({:ok, state}, %{fork: fork, ids: ids, run_ordinal: ordinal})
       when not is_map_key(fork, :carried) do
    opened = %{
      "nativeThreadRef" => Entities.provider_ref(state.native_thread_id),
      "lastRunOrdinal" => ordinal - 1,
      "forkedRunId" => ids.run
    }

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", ids.provider_thread, fn row ->
          if row && (row["lastRunOrdinal"] || 0) <= ordinal, do: Map.merge(row, opened)
        end)
      ]
    end)

    {:ok, state}
  end

  defp forked(result, _turn), do: result

  # The provider thread once Codex took `turn`: a fork's first is no longer owed.
  defp took(%{"forkedRunId" => run} = provider_thread, %{ids: %{run: run}} = turn),
    do: Map.update!(provider_thread, "lastRunOrdinal", &max(&1 || 0, turn.run_ordinal))

  defp took(provider_thread, _turn), do: provider_thread

  # Codex has none of its session approvals left in a thread it just opened, nor has the MC.
  defp opened_with({:ok, state}, params),
    do: {:ok, Map.merge(state, %{resume_params: params, allowances: opened_allowances(state)})}

  defp opened_with(failed, _params), do: failed

  defp opened_allowances(%{turn: %{runtime_mode: mode}}), do: Allowances.new(mode)
  defp opened_allowances(_state), do: Allowances.new()

  # The native thread Codex opened, and the model it says the thread runs on, which
  # the turn records once it starts (`native_turn_started/3`). A thread of another id
  # holds none of the options earlier turns set on the last one (`selected_options/3`).
  defp opened(state, id, reply) do
    state
    |> Map.put(:opened_model, reply["model"])
    |> then(&if(id != state.native_thread_id, do: Map.put(&1, :sent_options, %{}), else: &1))
    |> Map.put(:native_thread_id, id)
  end

  @thread_in_use "This conversation is open in another Codex client, such as the Codex app, " <>
                   "the Codex CLI, or an IDE extension. Codex lets one client write to a " <>
                   "conversation at a time. Quit that client, then send your message again."

  # A conversation Codex can no longer find (its rollout was cleaned up, say)
  # starts fresh: HAL-C2 keeps the thread's history, Codex a new conversation. One
  # another client (the Codex app, the CLI, an IDE) holds open does not: Codex lets
  # one client write to it at a time, and a fresh one would split it (Upstream #21045).
  defp resume_failed(state, params, reason) do
    cond do
      ended?(reason) ->
        {:error, step_failure(:resume_thread, reason), state}

      active_writer?(reason) ->
        {:error, @thread_in_use, state}

      recoverable_resume?(reason) ->
        start_over(state, params)

      true ->
        {:error, step_failure(:resume_thread, reason), state}
    end
  end

  # A new conversation in place of one Codex no longer has, which is handed the thread.
  defp start_over(state, params) do
    case start_native(state, params) do
      {:ok, %{"thread" => %{"id" => id}} = reply} ->
        {:ok, state |> opened(id, reply) |> started_thread(id) |> Map.put(:fresh_start, true)}

      {:error, reason} ->
        {:error, step_failure(:open_session, reason), state}
    end
  end

  # A step of starting a turn that Codex refused, for `TurnWriter.start_failure/2`; an
  # exited app-server stays what it is.
  defp step_failure(_step, :closed), do: :closed

  defp step_failure(_step, %{"message" => "Codex App Server process exited" <> _} = exit),
    do: exit

  defp step_failure(step, reason), do: {step, managed_refusal(reason)}

  # Codex refuses an approval policy or sandbox mode its managed requirements forbid
  # (codex_config's `ConstraintError::InvalidValue`, upstream #34871): retrying cannot
  # help, and the requirement's file and allowed values are the admin's. The failure
  # names the setting and value (a compound one, `Granular(...)`, by its variant)
  # and points at another access mode.
  @managed_refusal ~r/invalid value for `(approval_policy|sandbox_mode)`: `([A-Za-z]{1,32})(?:\([^`]{0,512}\)| \{[^`]{0,512}\})?` is not in the allowed set /

  defp managed_refusal(%{"message" => message} = reason) when is_binary(message) do
    case Regex.run(@managed_refusal, message) do
      [_, setting, value] ->
        %{
          reason
          | "message" =>
              @managed_policy <>
                " does not allow `#{setting}` `#{value}`, " <>
                "which this thread's access mode uses. Switch the thread to an access " <>
                "mode the policy allows."
        }

      nil ->
        reason
    end
  end

  defp managed_refusal(reason), do: reason

  defp active_writer?(%{"code" => -32600, "message" => message}) when is_binary(message),
    do: String.contains?(message, "already has an active writer")

  defp active_writer?(_reason), do: false

  # Paginated history cuts before a turn (`thread/revert`, as `rewind/2` cuts
  # it); legacy history only takes a count (`thread/rollback`). Neither
  # cutting the copy fails the fork rather than running on the whole copy.
  defp trim_fork(state, %{trim: count} = fork, source, id)
       when is_integer(count) and count > 0 do
    reverted =
      if fork[:before] do
        native_call(state.conn, "thread/revert", %{
          "threadId" => id,
          "beforeTurnId" => fork.before
        })
      else
        {:error, :no_turn_to_cut_before}
      end

    # The revert error is kept: when the rollback fallback also fails, it
    # names why the cut could not be made, where the rollback error on
    # paginated history only ever says rollback is rejected there.
    {result, revert_error} =
      case reverted do
        {:ok, %{"thread" => %{"id" => _id}}} = ok ->
          {ok, nil}

        {:error, reason} ->
          {native_call(state.conn, "thread/rollback", %{
             "threadId" => id,
             "numTurns" => count
           }), reason}

        {:ok, _unconfirmed} ->
          {native_call(state.conn, "thread/rollback", %{
             "threadId" => id,
             "numTurns" => count
           }), %{"message" => "thread/revert did not return the trimmed thread"}}
      end

    case result do
      {:ok, %{"thread" => %{"id" => trimmed}}} ->
        {:ok, %{state | native_thread_id: trimmed}}

      # An answer naming no trimmed thread has not confirmed the trim: running
      # on the whole copy would silently carry the turns after the fork point.
      {:ok, _other} ->
        {:error,
         "Cannot fork Codex thread #{source} at that turn: Codex did not return the trimmed thread.",
         state}

      {:error, reason} ->
        if String.contains?(String.downcase(rpc_message(reason)), "paginated") do
          revert =
            if revert_error not in [nil, :no_turn_to_cut_before],
              do: " thread/revert failed: #{rpc_message(revert_error)}."

          {:error,
           "Cannot fork Codex thread #{source} at that turn: the source turn has no native Codex turn reference, and the forked thread uses paginated history which rejects thread/rollback.#{revert}",
           state}
        else
          {:error, reason, state}
        end
    end
  end

  defp trim_fork(state, _fork, _source, id), do: {:ok, %{state | native_thread_id: id}}

  # Whether a carried session's copy is still where it was placed. Codex may have
  # compressed or archived it since, and finds it by the thread's id, as it does its own.
  defp copy?(path), do: is_binary(path) and File.regular?(path)

  # The wordings with which Codex says a thread is gone (`CodexSessionRuntime.ts`
  # `isRecoverableThreadResumeError`).
  @recoverable_resume [
    "not found",
    "missing thread",
    "no such thread",
    "unknown thread",
    "does not exist",
    "no rollout found"
  ]
  defp recoverable_resume?(reason) do
    message = reason |> rpc_message() |> String.downcase()
    Enum.any?(@recoverable_resume, &String.contains?(message, &1))
  end

  # Whether `reason`, a refused fork's, says the source is gone, and not only the turn it
  # was to be cut at.
  defp source_gone?(reason) do
    not ended?(reason) and recoverable_resume?(reason) and
      not (reason |> rpc_message() |> String.downcase() |> String.contains?("turn"))
  end

  # The thread's settings, with HAL-C2's own MCP server for the agent when allowed.
  defp thread_params(state, turn) do
    %{"cwd" => turn.cwd, "model" => turn.model, "config" => config(state, turn)}
  end

  # Codex's own config for the thread: HAL-C2's MCP server when allowed, the
  # user's own connectors (`HalC2.Mcp.Connectors`) beside it, how long to wait for them,
  # its subagent tools off when the user keeps agents to HAL-C2's workers
  # (`nativeSubagents`), and the thread's id in the environment of the commands it runs.
  defp config(state, turn) do
    hal_c2 = hal_c2_servers(mcp(state, turn), turn)
    servers = Map.merge(HalC2.Mcp.Connectors.codex(mcp_connectors(state, turn)), hal_c2)
    mcp = if servers == %{}, do: %{}, else: beside_launch(state, "mcp_servers", servers)

    features =
      if state.workers_only, do: %{"multi_agent" => false, "multi_agent_v2" => false}, else: %{}

    {features, toggles} = capabilities_off(features, Map.get(turn, :denied_tools, []))
    set = configuration(state.conn, turn.cwd)
    features = Map.merge(summaries_beside(set), features)

    trust =
      if state.trusted,
        do: %{},
        else: %{"projects" => %{turn.cwd => %{"trust_level" => "untrusted"}}}

    # What the thread names wins over the configuration, so a wait set there is named again,
    # and none is named when the configuration could not be read.
    grace =
      case set do
        {:ok, %{"mcp_optional_startup_grace_ms" => ms}} when is_integer(ms) ->
          %{"mcp_optional_startup_grace_ms" => ms}

        {:ok, _unset} ->
          %{"mcp_optional_startup_grace_ms" => @mcp_startup_grace_ms}

        _unread ->
          %{}
      end

    config =
      grace
      |> Map.merge(mcp)
      |> Map.merge(toggles)
      |> Map.merge(trust)
      # Named here and not in the app-server's environment, which every thread it has
      # open shares. The key goes down to the variable, so what else the user's own
      # policy sets is kept.
      |> Map.put("shell_environment_policy.set.HAL_C2_THREAD_ID", state.thread_id)

    if features == %{},
      do: config,
      else: Map.merge(config, beside_launch(state, "features", features))
  end

  # Codex goes on to a tool call while OpenAI still writes the summary of the reasoning
  # before it, and gets the summary a finished section at a time (upstream #31149). Codex
  # asks only its own OpenAI provider for that, and one that does not know the feature
  # ignores it. A choice the user made in Codex's configuration stands.
  @summaries_beside "concurrent_reasoning_summaries"

  defp summaries_beside({:ok, config}) do
    if is_map(config["features"]) and is_map_key(config["features"], @summaries_beside),
      do: %{},
      else: %{@summaries_beside => true}
  end

  defp summaries_beside(_unread), do: %{}

  # HAL-C2's tools that hold their answer until other work is done. Code Mode gives a call
  # back to the model after half a minute, which then polls it with its whole context
  # (upstream #29026, #30019), so Codex gets these on a server of their own that Code Mode
  # and the tool search leave alone. A Codex that does not know `omit_tools_from` still
  # has the tools, as it has the others.
  @waiting_tools ~w(delegate_task hal_c2_thread_wait)
  @direct_server "hal-c2-direct"

  defp hal_c2_servers(nil, _turn), do: %{}

  defp hal_c2_servers(mcp, turn) do
    server = %{
      "url" => mcp.url,
      "tool_timeout_sec" => div(HalC2.Mcp.tool_timeout_ms(), 1000),
      "http_headers" => %{"Authorization" => mcp.authorization}
    }

    # A review's broker and a plugin's own tools have none that wait.
    if Map.get(turn, :sandbox) == true or Map.get(mcp, :report) == true,
      do: %{"hal-c2" => server},
      else: %{
        "hal-c2" => Map.put(server, "disabled_tools", @waiting_tools),
        @direct_server =>
          server
          |> Map.merge(%{
            "enabled_tools" => @waiting_tools,
            "omit_tools_from" => ["code_mode", "deferred"]
          })
          # The other server's instructions are about these too (`HalC2.Mcp`).
          |> put_in(["http_headers", "x-hal-c2-no-instructions"], "1")
      }
  end

  # The tables both a thread's config and the launch arguments may set.
  @launch_tables ~w(features mcp_servers)

  defp launch_tables(args) do
    set = HalC2.Codex.LaunchArgs.overrides(args)
    Enum.filter(@launch_tables, &is_map(set[&1]))
  end

  # A table the thread names takes the place of the one the launch arguments set, so each
  # of HAL-C2's settings in it (an MCP server, a feature) is named by a key of its own.
  # Codex splits a key at every dot: with a server whose name has one, the table is named
  # after all, and `open_native/3` adds the launch arguments' servers to it.
  defp beside_launch(state, key, own) do
    if key in state.launch_tables and not Enum.any?(own, fn {name, _} -> name =~ "." end),
      do: Map.new(own, fn {name, value} -> {"#{key}.#{name}", value} end),
      else: %{key => own}
  end

  # Starts, resumes or forks a native thread (`method`). The launch arguments' MCP servers
  # that `beside_launch/3` left out are read from Codex here, for this call alone, so their
  # secrets are not kept with the settings the thread was opened with.
  defp open_native(state, method, %{"config" => %{"mcp_servers" => own}} = params) do
    if "mcp_servers" in state.launch_tables do
      with {:ok, launched} <- launched_servers(state.conn) do
        params = put_in(params["config"]["mcp_servers"], Map.merge(launched, own))
        native_call(state.conn, method, params)
      end
    else
      native_call(state.conn, method, params)
    end
  end

  defp open_native(state, method, params), do: native_call(state.conn, method, params)

  # Codex keeps its launch arguments as a layer of its configuration, `sessionFlags`.
  defp launched_servers(conn) do
    case ask(conn, "config/read", %{"includeLayers" => true}, @config_read_ms) do
      {:ok, %{"layers" => layers}} when is_list(layers) ->
        {:ok,
         for(
           %{"name" => %{"type" => "sessionFlags"}, "config" => config} <- layers,
           server <- config["mcp_servers"] || %{},
           into: %{},
           do: server
         )}

      :gone ->
        {:error, :closed}

      {:error, %{"message" => _} = reason} ->
        {:error, reason}

      _ ->
        {:error,
         %{
           "message" =>
             "Codex did not say which MCP servers its launch arguments set. Try again, or take the dots out of your MCP connectors' names."
         }}
    end
  end

  # The capabilities plugins turned off for the conversation (`HalC2.Orchestration.RunShape`),
  # as Codex's config: `{features, other keys}`.
  @capabilities %{
    "collaboration" =>
      {%{"multi_agent" => false, "multi_agent_v2" => false},
       %{"include_collaboration_mode_instructions" => false}},
    "goals" => {%{"goals" => false}, %{}},
    "image_media" => {%{"view_image" => false}, %{}}
  }

  defp capabilities_off(features, denied) do
    for capability <- denied,
        {more, toggles} <- [@capabilities[capability]],
        reduce: {features, %{}} do
      {features, config} -> {Map.merge(features, more), Map.merge(config, toggles)}
    end
  end

  # Codex takes `features` only when a native thread starts, so the choice is read then
  # and kept for the thread's turns.
  # A sandboxed review's agent has no HAL-C2 workers to hand work to, so it keeps its own.
  defp workers_only(state, %{sandbox: true}), do: %{state | workers_only: false}

  defp workers_only(state, turn),
    do: %{state | workers_only: HalC2.Mcp.workers_only?(mcp(state, turn))}

  # Codex reads the working directory's trust level when a native thread opens, so it
  # is read then and kept for the thread's turns (`ensure_native_thread/2`).
  defp trusted(state, turn), do: %{state | trusted: turn_trusted(turn, false)}

  defp turn_trusted(turn, fallback) do
    if Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true,
      do: false,
      else: HalC2.Projects.trusted?(turn.project_id, fallback)
  end

  # A sandboxed review's agent gets the report broker, never HAL-C2's MCP server.
  defp mcp(_state, %{sandbox: true} = turn), do: HalC2.OpenShell.Review.mcp(turn)
  defp mcp(state, turn), do: HalC2.Mcp.for_agent(state.thread_id, Entities.instance(turn.ids))

  # Nor the user's own connectors (`HalC2.Mcp.Connectors`): a sandboxed review's
  # agent reaches nothing but its broker.
  defp mcp_connectors(_state, %{sandbox: true}), do: []
  defp mcp_connectors(state, _turn), do: HalC2.Mcp.Connectors.for_thread(state.thread_id)

  # `input` in place of the turn's message: a retry's (`retry_overloaded/1`). Context a
  # compaction dropped that Codex refused to take back goes back first.
  defp start_native_turn(state, turn, input \\ nil) do
    state = restore_compacted(state)

    {approval, reviewer, sandbox} =
      Map.get(@runtime_policies, turn.runtime_mode, @runtime_policies["full-access"])

    plan? = Map.get(turn, :interaction_mode) == "plan"
    context = with_app_context(if(not plan?, do: context(state, turn)), state.thread_id)

    # Read already when the turn found its app-server open (`connect/2`).
    {summary, state} = Map.pop(state, :summary)
    summary = summary || reasoning_summary(state.conn, turn.cwd)

    params = %{
      "threadId" => state.native_thread_id,
      "input" => input || codex_input(turn),
      "cwd" => turn.cwd,
      "model" => turn.model,
      "approvalPolicy" => approval,
      "approvalsReviewer" => reviewer,
      "sandboxPolicy" => %{"type" => sandbox},
      "summary" => if(summary == :gone, do: "auto", else: summary),
      # Always explicit: Codex keeps the last collaboration mode on a resumed thread.
      # No `developer_instructions`: Codex brings its own text for the mode (a model
      # catalog's over its bundled one), so a default turn always leaves plan mode.
      "collaborationMode" => %{
        "mode" => if(plan?, do: "plan", else: "default"),
        "settings" => %{"model" => turn.model}
      }
    }

    params = if context, do: Map.put(params, "additionalContext", context), else: params

    {options, state} = selected_options(state, turn)
    params = Map.merge(params, options)

    unsent = state
    state = sending(state)

    case sent_call(state.conn, "turn/start", params) do
      # Codex answering a new run's start with an earlier run's turn has not
      # started this run's turn: taking that turn as its own would leave the
      # run running on a turn that already ended.
      {:ok, %{"turn" => %{"id" => id}}} ->
        if id != nil and id == Map.get(state, :last_turn) do
          {:error, "Codex answered the new turn with an earlier run's turn", state}
        else
          {:ok, id, remember_context(state, plan?, context)}
        end

      {:unsent, reason} ->
        {:error, step_failure(:turn_start, reason), unsent}

      {:error, reason} ->
        {:error, step_failure(:turn_start, reason), state}
    end
  end

  # The reasoning summary the workspace's Codex configuration asks for. The turn has to name
  # one, and what it names wins over the configuration. `:gone` when the app-server is.
  defp reasoning_summary(conn, cwd) do
    case configuration(conn, cwd) do
      {:ok, %{"model_reasoning_summary" => summary}} when is_binary(summary) -> summary
      :gone -> :gone
      _ -> "auto"
    end
  end

  # Codex's configuration as it stands in `cwd`: `{:ok, config}`, `:gone` when the
  # app-server is, or `:error` when it could not be read.
  defp configuration(conn, cwd) do
    params = %{"cwd" => cwd, "includeLayers" => false}

    case ask(conn, "config/read", params, @config_read_ms) do
      {:ok, %{"config" => %{} = config}} -> {:ok, config}
      :gone -> :gone
      _ -> :error
    end
  end

  # A call to the app-server, which may have ended unheard of here: one that finds it gone
  # fails as the calls open at its end did. One it does not answer in time exits.
  defp native_call(conn, method, params) do
    with {:unsent, reason} <- sent_call(conn, method, params), do: {:error, reason}
  end

  # `native_call/3`, with `{:unsent, reason}` for a call Codex certainly never got. Two
  # things prove that: the connection had stopped before it took the call up
  # (`Connection.gone/2`), or it says that the call's line never got into the program
  # (`"unsent"`). Any other end may have come after Codex read the call.
  defp sent_call(conn, method, params, timeout \\ nil) do
    reply =
      if timeout,
        do: Connection.call(conn, method, params, timeout),
        else: Connection.call(conn, method, params)

    case reply do
      {:error, %{"unsent" => true} = reason} -> {:unsent, Map.delete(reason, "unsent")}
      reply -> reply
    end
  catch
    :exit, exit ->
      {:error, reason} = Connection.gone(conn, exit)
      {:unsent, reason}
  end

  # Waits for the exit of a connection that is stopping, and leaves it to be handled next.
  defp hear_end(conn) do
    receive do
      {:EXIT, ^conn, _reason} = message -> send(self(), message)
    after
      # The link's exit is on its way: only a bound.
      1_000 -> :ok
    end
  end

  # `Connection.call/4` on an app-server that may have exited unheard of, or be slow:
  # `:gone` for the first, `{:error, exit}` for one that did not answer in time.
  defp ask(conn, method, params, timeout) do
    case Connection.call(conn, method, params, timeout) do
      {:error, :closed} -> :gone
      {:error, %{"ended" => true}} -> :gone
      reply -> reply
    end
  catch
    :exit, {:timeout, _} = reason -> {:error, reason}
    :exit, _ -> :gone
  end

  # HAL-C2's instructions for a default turn with the `hal-c2` server
  # (`HalC2.Mcp.Instructions.codex_context/1`), or nil. A read, never a
  # preparation: rotating here would strand the header this thread's config
  # already carries. They steer the agent to work, so a plan turn, which must
  # not do the work, gets none.
  # A sandboxed review's agent has none of HAL-C2's tools to be told about.
  defp context(_state, %{sandbox: true}), do: nil

  defp context(state, turn) do
    instance = Entities.instance(turn.ids)

    server = HalC2.Mcp.current(state.thread_id, instance)

    # Nor has one kept to its plugin's tools (`HalC2.Mcp.kept_to/1`).
    if server && not Map.has_key?(server, :report) do
      HalC2.Mcp.Instructions.codex_context(
        # The sections follow what this thread's credential may reach, as an
        # ACP session's do, never tools it lacks.
        capabilities:
          HalC2.Mcp.capabilities(state.thread_id, instance) ||
            HalC2.Mcp.agent_access(state.thread_id),
        runtime: %{
          harness: "Codex",
          model: turn.model,
          model_name: HalC2.Codex.Provider.model_name(turn.model),
          effort: Map.get(turn, :options, %{})["reasoningEffort"]
        },
        extra: if(state.workers_only, do: HalC2.Mcp.workers_only_note(), else: "")
      )
    end
  end

  # The context Codex's history holds, to put back after a compaction: a plan
  # turn sends none and leaves the earlier one in place.
  defp remember_context(state, true, context),
    do: %{state | context: plan_context(state, context)}

  defp remember_context(state, false, context), do: %{state | context: context}

  # Compaction rebuilds Codex's history from the user's messages and its own
  # context, which drops HAL-C2's `additionalContext`, and Codex sends an entry
  # again only once its value changes: the entries go back in as developer
  # messages. Never into a running turn: Codex takes them as more of the turn's
  # input, compacts again and loops (upstream #25911), so a compaction inside a
  # turn waits for that turn's end (`restore_compacted/1`). Awaited, so they are
  # back before the next turn starts. Ones Codex refuses stay due: the next turn's
  # start tries again before Codex gets it (`start_native_turn/3`).
  defp restore_context(%{context: context} = state) when is_map(context) do
    items =
      for {key, entry} <- Enum.sort(context), do: context_item(key, entry)

    params = %{"threadId" => state.native_thread_id, "items" => items}

    case Connection.call(state.conn, "thread/inject_items", params, 10_000) do
      {:ok, _} ->
        %{state | compacted: false}

      {:error, reason} ->
        Logger.warning("codex context not restored after compaction: #{inspect(reason)}")
        state
    end
  catch
    :exit, reason ->
      Logger.warning("codex context not restored after compaction: #{inspect(reason)}")
      state
  end

  defp restore_context(state), do: %{state | compacted: false}

  # The context a compaction dropped goes back once Codex runs no turn of the thread:
  # neither the run's nor one left over from a stop.
  defp restore_compacted(%{compacted: true} = state) do
    if codex_turn?(state), do: state, else: restore_context(state)
  end

  defp restore_compacted(state), do: state

  defp codex_turn?(%{leftover: %{}}), do: true
  defp codex_turn?(%{turn: %{native_turn_id: id}}), do: is_binary(id)
  defp codex_turn?(_state), do: false

  # --- MCP apps (`HalC2.Codex.McpApps`) -----------------------------------------

  # What the thread's MCP apps told the model goes with every turn, a plan turn's
  # too: it informs, it does not steer the work. An MCP server wrote it, so it goes
  # in as untrusted context, which Codex renders as quoted user-side input, never as
  # instructions.
  defp with_app_context(context, thread_id) do
    case Map.merge(context || %{}, HalC2.Codex.McpApps.context_entries(thread_id)) do
      merged when merged == %{} -> nil
      merged -> merged
    end
  end

  # A plan turn keeps the HAL-C2 context Codex's history holds and takes its own
  # turn's app context.
  defp plan_context(state, context) do
    kept =
      for {key, %{"kind" => kind} = entry} <- state.context || %{},
          kind != "untrusted",
          into: %{},
          do: {key, entry}

    apps =
      for {key, %{"kind" => "untrusted"} = entry} <- context || %{}, into: %{}, do: {key, entry}

    if kept == %{} and apps == %{}, do: nil, else: Map.merge(kept, apps)
  end

  # Restored as Codex sent them: HAL-C2's context as developer input, an app's as
  # quoted user-side input.
  defp context_item(key, %{"kind" => "untrusted", "value" => value}),
    do: message_item("user", "<external_#{key}>#{value}</external_#{key}>")

  defp context_item(key, %{"value" => value}),
    do: message_item("developer", "<#{key}>#{value}</#{key}>")

  defp message_item(role, text),
    do: %{
      "type" => "message",
      "role" => role,
      "content" => [%{"type" => "input_text", "text" => text}]
    }

  # --- notifications ----------------------------------------------------------

  # Quota comes alongside token usage, mostly unchanged; it merges onto the turn's own
  # instance entry, so one account never overwrites another's quota.
  # The merged snapshot is kept to name the used-up window when a turn stops on it.
  defp notification("account/rateLimits/updated", %{"rateLimits" => snapshot}, state) do
    state = with_instance(state)

    # A sandboxed review's quota is its sandbox key's (#1412), not this machine's account.
    state =
      if Map.get(state, :sandboxed) || match?(%{sandbox: true}, state.turn) ||
           match?(%{review_sandbox: true}, state.turn),
         do: state,
         else: pass_on_limits(state, HalC2.ProviderUsageLimits.Codex.windows(snapshot))

    state =
      if snapshot["limitId"] in [nil, "codex"],
        do:
          Map.put(state, :rate_limits, Map.merge(Map.get(state, :rate_limits) || %{}, snapshot)),
        else: state

    # A turn that stopped on a limit before Codex named its reset learns it from
    # this report; a reset already named does not move. A run held for it ends with it.
    named = Map.get(state, :rate_limits) || snapshot

    case state do
      %{reset_hold: %{hold: hold}} ->
        if usage_limit_reset(named, DateTime.utc_now()),
          do: reset_answered(state, hold),
          else: state

      _ ->
        learn_reset(state, named)
    end
  end

  # A background command ended, between turns or during a later one. Its output
  # meanwhile is not streamed: the end carries it whole.
  defp notification("item/completed", %{"item" => %{"id" => native} = item}, state)
       when is_map_key(state.background, native),
       do: background_done(state, native, item)

  defp notification("item/commandExecution/outputDelta", %{"itemId" => native}, state)
       when is_map_key(state.background, native),
       do: state

  # A persistent tool call ending after its turn: its item ends with it.
  defp notification("item/completed", %{"item" => %{"id" => native} = item}, state)
       when is_map_key(state.persistent, native) and not is_map_key(state.items, native),
       do: persistent_done(state, native, item)

  # Codex consolidating its memories runs a thread of its own in the background:
  # none of its work is this thread's, and none of it is shown.
  defp notification("thread/started", %{"thread" => thread}, state) do
    source = thread["source"] || %{}

    if thread["threadSource"] == "memory_consolidation" or
         match?(%{"subAgent" => "memory_consolidation"}, source) do
      %{state | memory_threads: Map.put(state.memory_threads, thread["id"], true)}
    else
      state
    end
  end

  defp notification("thread/closed", %{"threadId" => thread}, state)
       when is_map_key(state.memory_threads, thread) do
    %{state | memory_threads: Map.delete(state.memory_threads, thread)}
  end

  # Codex closing its native thread ends the commands a finished turn left
  # running in it: they read as interrupted, the turn that left them stays as
  # it ended, and a late completion for one finds nothing to revive. The next
  # turn resumes the thread Codex no longer has loaded.
  defp notification("thread/closed", %{"threadId" => thread}, %{native_thread_id: thread} = state)
       when is_binary(thread) do
    ended = state |> end_background("interrupted") |> GeneratedImages.forget()
    if state.background != %{}, do: Orchestration.Delegation.work_ended(state.thread_id)
    %{ended | native_thread_id: nil}
  end

  # Codex settling a request itself (its own timeout, say) frees the MC's wait
  # on the user for it: the request closes without an answer going back, and
  # answering it afterwards finds nothing pending.
  defp notification("serverRequest/resolved", %{"requestId" => rpc_id}, state) do
    case Enum.find(state.requests, fn {_id, stored} -> request_rpc_id(stored) == rpc_id end) do
      {request_id, _stored} ->
        state = %{state | requests: Map.delete(state.requests, request_id)}
        if state.turn, do: resolve_request(state, request_id, nil, "cancelled"), else: state

      nil ->
        state
    end
  end

  defp notification(_method, %{"threadId" => thread}, state)
       when is_map_key(state.memory_threads, thread),
       do: state

  # A subagent starting work under a turn the user stopped is interrupted at once.
  defp notification(
         "turn/started",
         %{"threadId" => thread, "turn" => %{"id" => turn_id}},
         %{turn: nil, stopped: true, subagents: subagents} = state
       )
       when is_map_key(subagents, thread) do
    interrupt_unwaited(state, thread, turn_id)
    entry = subagents[thread]

    sub = HalC2.Orchestration.NativeSubagent.finish(entry.sub, "interrupted", entry[:final])
    entry = Map.merge(entry, %{sub: sub, done: true, mcp_calls: %{}})

    %{state | subagents: Map.put(subagents, thread, entry)}
  end

  # Codex's own tools whose calls no thread shows as calls (an image it viewed), as the
  # item type and tool name plugins that hear turns hear them under (`observe_item/3`).
  @unshown %{"imageView" => {"image_view", "view_image"}}

  # How a subagent's own turn ended, as the state Codex gives its agent then.
  @turn_agent_status %{
    "completed" => "completed",
    "interrupted" => "interrupted",
    "failed" => "errored"
  }

  # A subagent's own thread reports under its thread id: its answer goes to its child
  # thread, and nothing it says (its `turn/completed` least of all) is this turn's. Its
  # `turn/completed` ends the subagent, as Codex's own state of the agent then does: once
  # this thread's turn is over, no wait of it asks after the subagent again
  # (hal-c2#2988).
  defp notification(method, %{"threadId" => thread} = params, %{subagents: subagents} = state)
       when is_map_key(subagents, thread) do
    entry =
      subagents[thread]
      |> Map.put_new(:final, nil)
      |> Map.put(
        :turn_id,
        params["turnId"] || get_in(params, ["turn", "id"]) || subagents[thread][:turn_id]
      )

    entry =
      case {method, params} do
        {"item/agentMessage/delta", %{"delta" => delta}} when is_binary(delta) ->
          %{entry | sub: HalC2.Orchestration.NativeSubagent.append(entry.sub, delta)}

        # A message Codex sends a subagent that finished its first task: the
        # subagent runs again, with the message in its thread from its parent.
        {"item/completed", %{"item" => %{"type" => "userMessage"} = item}} when entry.done ->
          text = user_message_text(item["content"])

          entity =
            HalC2.StreamState.get(HalC2.Streams.state(state.thread_id), "subagent")[entry.sub.id]

          if text != "" and is_map(entity) and state.turn do
            sub = HalC2.Orchestration.NativeSubagent.resume(state.turn.ids, entity, text)

            Map.merge(entry, %{
              sub: sub,
              done: false,
              final: nil,
              origin_run_id: sub.run || state.turn.ids.run,
              mcp_calls: %{}
            })
          else
            entry
          end

        {"item/completed", %{"item" => %{"type" => "agentMessage", "text" => text} = item}}
        when is_binary(text) ->
          entry =
            if item["phase"] == "commentary", do: entry, else: %{entry | final: text}

          if entry.sub.text == "" do
            %{entry | sub: HalC2.Orchestration.NativeSubagent.append(entry.sub, text)}
          else
            entry
          end

        # The subagent's own work, in its child thread, as on the turn itself.
        {"item/started", %{"item" => %{"type" => "commandExecution", "id" => native} = item}} ->
          entry = shows_command(entry, item["command"])

          %{
            entry
            | sub:
                HalC2.Orchestration.NativeSubagent.item(
                  entry.sub,
                  native,
                  "command_execution",
                  "running",
                  %{"input" => item["command"] || "", "output" => ""}
                )
          }

        {"item/completed", %{"item" => %{"type" => "commandExecution", "id" => native} = item}} ->
          %{
            entry
            | sub:
                HalC2.Orchestration.NativeSubagent.item(
                  entry.sub,
                  native,
                  "command_execution",
                  command_status(item),
                  %{
                    "input" => item["command"] || "",
                    "output" => item["aggregatedOutput"] || ""
                  }
                )
          }

        {"item/completed",
         %{
           "item" =>
             %{"type" => "fileChange", "id" => native, "changes" => [_ | _] = changes} = item
         }} ->
          %{
            entry
            | sub:
                HalC2.Orchestration.NativeSubagent.item(
                  entry.sub,
                  native,
                  "file_change",
                  command_status(item),
                  file_fields(changes)
                )
          }

        {"item/completed", %{"item" => %{"type" => "webSearch", "id" => native} = item}} ->
          %{
            entry
            | sub:
                HalC2.Orchestration.NativeSubagent.item(
                  entry.sub,
                  native,
                  "web_search",
                  "completed",
                  %{"patterns" => web_patterns(item)}
                )
          }

        {"item/" <> event, %{"item" => %{"type" => "imageGeneration", "id" => native} = item}}
        when event in ["started", "completed"] ->
          {status, fields} = GeneratedImages.call(state, item)
          status = if event == "started", do: "running", else: status

          %{
            entry
            | sub:
                HalC2.Orchestration.NativeSubagent.item(
                  entry.sub,
                  native,
                  "dynamic_tool",
                  status,
                  fields
                )
          }

        {"item/started", %{"item" => %{"type" => type, "id" => native} = item}}
        when type in ["mcpToolCall", "dynamicToolCall"] ->
          mcp_calls =
            entry
            |> Map.get(:mcp_calls, %{})
            |> Map.put(native, mcp_call(item))

          entry |> Map.put(:mcp_calls, mcp_calls) |> shows_command(item["tool"])

        {"item/completed", %{"item" => %{"type" => type, "id" => native} = item}}
        when type in ["mcpToolCall", "dynamicToolCall"] ->
          entry
          |> Map.put(:mcp_calls, Map.delete(Map.get(entry, :mcp_calls, %{}), native))
          |> Map.put(
            :sub,
            HalC2.Orchestration.NativeSubagent.item(
              entry.sub,
              native,
              "dynamic_tool",
              if(item["status"] == "failed", do: "failed", else: "completed"),
              item |> tool_fields() |> store_images(item, entry.sub.child)
            )
          )

        # Its use of tools its child thread does not show, heard as the turn's are.
        {"item/completed", %{"item" => %{"type" => type} = item}}
        when is_map_key(@unshown, type) ->
          HalC2.Orchestration.NativeSubagent.observe(entry.sub, unshown_item(entry.sub, item))
          entry

        # A subagent started before an update in place has a handle with no run.
        {"thread/goal/updated", _} ->
          HalC2.Orchestration.NativeSubagent.observe(
            entry.sub,
            goal_item(Map.get(entry.sub, :run))
          )

          entry

        _ ->
          entry
      end

    state = %{state | subagents: Map.put(subagents, thread, entry)}

    case {method, params} do
      {"turn/completed", %{"turn" => %{"status" => status}}} when not entry.done ->
        agent = %{"status" => Map.get(@turn_agent_status, status, "completed")}
        subagent_states(state, %{"agentsStates" => %{thread => agent}})

      _ ->
        state
    end
  end

  # The app-server can carry conversations besides the thread's own (a reviewer's, or
  # another subagent's than this thread's): nothing one of them reports, its output
  # least of all, is this thread's.
  defp notification(_method, %{"threadId" => thread}, %{native_thread_id: own} = state)
       when is_binary(thread) and is_binary(own) and thread != own,
       do: state

  defp notification(
         "item/" <> event,
         %{"item" => %{"type" => "collabAgentToolCall"} = item} = params,
         state
       )
       when event in ["started", "completed"] do
    # Plugins that hear turns hear each call end: the agent working its subagents,
    # whose start alone the subagent's item tells (`NativeSubagent.start/3`). A call
    # of an earlier turn that ends late is not this turn's use.
    if event == "completed" and this_turn?(params, state),
      do:
        observe_item(state, if(item["status"] == "failed", do: "failed", else: "completed"), %{
          "id" => item_id(state.turn.ids, item["id"]),
          "type" => "collab_tool_call",
          "toolName" => item["tool"]
        })

    # Between turns only their models and states still land (a subagent finishing after
    # its parent's turn): nothing new is spawned for a turn that has ended.
    state = named_models(state, item)

    if state.turn && not held?(state),
      do: state |> flush() |> spawned(item) |> subagent_states(item),
      else: subagent_states(state, item)
  end

  # A turn Codex kept running past its stop ends on its own: its provider turn reads
  # as it ended.
  defp notification(
         "turn/completed",
         %{"turn" => %{"id" => id} = turn},
         %{leftover: %{turn: id}} = state
       ) do
    status = if turn["status"] in ["completed", "failed"], do: turn["status"], else: "interrupted"
    held? = Map.has_key?(state.leftover, :hold)
    leftover = {state.leftover[:provider_turn], status}
    state = state |> leftover_ended(status) |> restore_compacted()

    # The turn held for it (`stop_leftover/1`) starts now, after the context a
    # compaction in the left-over turn dropped is back (or, refused, as it starts).
    if held? and state.turn, do: begin_held(state, leftover), else: state
  end

  # Codex's goal for this thread, and the turns Codex starts for it (see "Codex
  # goals" below).
  defp notification(
         "thread/goal/updated",
         %{"threadId" => thread, "goal" => goal},
         %{native_thread_id: thread} = state
       ),
       do: goal_changed(state, Goals.from_codex(goal))

  defp notification(
         "thread/goal/cleared",
         %{"threadId" => thread},
         %{native_thread_id: thread} = state
       ),
       do: goal_changed(state, nil)

  defp notification(
         "turn/started",
         %{"threadId" => thread, "turn" => %{"id" => native}},
         %{native_thread_id: thread, turn: %{native_turn_id: nil}, goal_hold: hold} = state
       )
       when hold != nil,
       do: adopt_goal_turn(state, native)

  defp notification(
         "turn/started",
         %{"threadId" => thread, "turn" => %{"id" => native}},
         %{native_thread_id: thread, turn: nil} = state
       ) do
    if (Goals.active?(state.goal) or state.goal_stop) and native != Map.get(state, :last_turn),
      do: stop_goal_turn(state, native),
      else: state
  end

  # A usage report naming its turn lands on that turn, running or not: it can come
  # after `turn/completed`, between a goal's turns, or before the next run starts. One of
  # another thread than the conversation's (subagents and memory threads routed above
  # aside) is neither its turn's nor the meter's (`record_usage/4`).
  defp notification(
         "thread/tokenUsage/updated",
         %{"turnId" => native, "tokenUsage" => %{"last" => %{"totalTokens" => used}}} = params,
         state
       )
       when is_binary(native) and is_integer(used),
       do: record_usage(state, params, "provider-turn:codex:#{native}", native)

  # An image Codex generates is a tool call of its turn's, and joins the turn's reply,
  # also one it finishes after the turn ended (`HalC2.Codex.GeneratedImages`).
  defp notification(
         "item/" <> event,
         %{"turnId" => turn_id, "item" => %{"type" => "imageGeneration"} = item} = params,
         state
       )
       when event in ["started", "completed"] and is_binary(turn_id) do
    if params["threadId"] in [nil, state.native_thread_id] do
      case event do
        "started" ->
          state
          |> flush()
          |> image_started(turn_id, item)
          |> GeneratedImages.started(turn_id, item["id"])

        "completed" ->
          state
          |> flush()
          |> image_completed(turn_id, item)
          |> GeneratedImages.completed(turn_id, item)
      end
    else
      state
    end
  end

  # A compaction is the item of the turn under way, of one left over from a stop, or of
  # none (between turns, or between a run's turns): its context goes back once Codex
  # runs no turn of the thread, at once or at that turn's end (`compacted`).
  defp notification(
         "item/completed",
         %{"threadId" => thread, "item" => %{"type" => "contextCompaction"} = item} = params,
         %{native_thread_id: thread} = state
       ) do
    state =
      if this_turn?(params, state) and not held?(state),
        do: complete_item(flush(state), item),
        else: state

    # Last, so a store that refuses the item's write replays this report before it.
    restore_compacted(%{state | compacted: true})
  end

  # An MCP server of the thread's that did not start, which Codex says as it opens the
  # thread, mostly before the turn: the turn shows it. The server starting again (each
  # app-server says so) clears it, so a failure is shown once per try.
  defp notification("mcpServer/startupStatus/updated", %{"name" => name} = params, state)
       when is_binary(name) do
    failures = Map.get(state, :mcp_failures, %{})

    failures =
      if params["status"] == "failed",
        do: Map.put_new(failures, name, %{error: mcp_error(name, params["error"]), shown: false}),
        else: Map.delete(failures, name)

    state |> Map.put(:mcp_failures, failures) |> mcp_notices()
  end

  # Between a goal's turns, Codex's reports of the turn that ended are not the next one's.
  defp notification(_method, _params, %{turn: %{native_turn_id: nil}, goal_hold: hold} = state)
       when hold != nil,
       do: state

  # Nor, while a run waits to retry an overloaded turn, are the failed turn's reports.
  defp notification(
         _method,
         _params,
         %{turn: %{native_turn_id: nil}, overload: %{hold: hold}} = state
       )
       when hold != nil,
       do: state

  # Nor, while a run waits to hear when its limit resets, are those of the turn that
  # stopped on it. A turn Codex starts meanwhile for a goal is not the run's: it ends.
  defp notification(
         "turn/started" = method,
         %{"threadId" => thread} = params,
         %{native_thread_id: thread, turn: %{}, reset_hold: %{}} = state
       ),
       do: notification(method, params, end_turn(state, "failed", nil))

  defp notification(_method, _params, %{turn: %{}, reset_hold: %{}} = state), do: state

  # Nor are the left-over turn's reports the turn held for it (`stop_leftover/1`), which
  # has not started: everything above (its end, background commands, subagents) lands.
  defp notification(_method, _params, %{turn: %{}, leftover: %{hold: _}} = state), do: state

  # Between turns, everything above (background commands, memory threads,
  # subagents and images) still lands; a turn's own notifications need its turn.
  defp notification(_method, _params, %{turn: nil} = state), do: state

  # A hook that stopped this turn says why (upstream #27399): its stop entries, by
  # whichever event it ran on, including ones newer than this MC knows (upstream
  # #35885). The run shows it if the turn then ends interrupted with nobody else
  # having stopped it (`HalC2.Orchestration.TurnWriter.finish/3`).
  defp notification(
         "hook/completed",
         %{"threadId" => thread, "turnId" => turn_id, "run" => %{"status" => "stopped"} = run},
         %{native_thread_id: thread, turn: %{native_turn_id: turn_id}} = state
       )
       when is_binary(turn_id) do
    case hook_stop_reason(run) do
      nil -> state
      reason -> %{state | turn: Map.put(state.turn, :stop_reason, reason)}
    end
  end

  # Another turn's item that is not running any more (a command stopped with its
  # turn, say) is not this turn's.
  defp notification(
         "item/" <> _,
         %{"threadId" => thread, "turnId" => turn_id},
         %{native_thread_id: thread, turn: %{native_turn_id: current}} = state
       )
       when turn_id != current,
       do: state

  # Codex moving the turn to another model than the one it was started on (a model
  # it routes a flagged request away from, say) is recorded on the run, with a notice.
  defp notification(
         "model/rerouted",
         %{"threadId" => thread, "toModel" => model},
         %{native_thread_id: thread} = state
       ),
       do: AppliedModel.record(state, model)

  # A turn's first final answer streams as it comes; a later one is held back
  # until it finishes, when a repeat of an earlier answer (or an empty one) is
  # dropped instead of shown twice.
  defp notification(
         "item/started",
         %{"item" => %{"type" => "agentMessage", "id" => native} = item},
         state
       ) do
    case item["phase"] do
      "commentary" ->
        state
        |> Map.put(:commentary, Map.put(state.commentary, native, true))
        |> ensure_item(native, :assistant)

      "final_answer" ->
        state = Map.put(state, :finals, Map.put(state.finals, native, true))

        if state.final_first in [nil, native] do
          state |> Map.put(:final_first, native) |> ensure_item(native, :assistant)
        else
          Map.put(state, :suppressed, Map.put(state.suppressed, native, true))
        end

      _ ->
        ensure_item(state, native, :assistant)
    end
  end

  # A compaction Codex starts is an item of the turn: if the turn ends before
  # Codex reports it finished, it settles with the turn (stopped, failed).
  defp notification(
         "item/started",
         %{"item" => %{"type" => "contextCompaction", "id" => native}},
         state
       ),
       do:
         ensure_item(state, native, :compaction, %{
           "driver" => "codex",
           "title" => "Compacting context..."
         })

  # A change takes its place in the thread as it starts, so a plugin reading the
  # turn orders it by when Codex began it. The files it will touch are kept for the
  # approval Codex may ask for it: that request names only the change, not its files.
  defp notification("item/started", %{"item" => %{"type" => "fileChange"} = item}, state) do
    state
    |> ensure_item(item["id"], :file, file_fields(item["changes"] || []))
    |> Map.put(
      :file_changes,
      Map.put(Map.get(state, :file_changes, %{}), item["id"], item["changes"] || [])
    )
  end

  defp notification("item/started", %{"item" => %{"type" => "commandExecution"} = item}, state) do
    state
    |> ensure_item(item["id"], :command, %{"input" => item["command"] || "", "output" => ""})
    |> then(&%{&1 | running: Map.put(&1.running, item["id"], item["processId"])})
  end

  # Plan mode's proposed plan streams as its own item.
  defp notification("item/started", %{"item" => %{"type" => "plan", "id" => native}}, state),
    do: ensure_item(state, native, :plan)

  # Codex reports each search's end (`complete_item/2`): one the turn ends without that
  # report was never seen to finish, so a completed turn cancels it
  # (`TurnWriter.close_open_items/2`, upstream #32177); a failed or interrupted one ends
  # it as it ended.
  defp notification(
         "item/started",
         %{"item" => %{"type" => "webSearch", "id" => native} = item},
         state
       ),
       do: ensure_item(state, native, :web, %{"patterns" => web_patterns(item)})

  defp notification("item/started", %{"item" => %{"type" => type, "id" => native} = item}, state)
       when type in ["mcpToolCall", "dynamicToolCall"] do
    mcp_calls =
      state
      |> Map.get(:mcp_calls, %{})
      |> Map.put(native, mcp_call(item))

    state =
      state
      |> Map.put(:mcp_calls, mcp_calls)
      |> ensure_item(native, :tool, tool_fields(item))

    if type == "dynamicToolCall" and get_in(item, ["arguments", "persistent"]) == true do
      Map.put(state, :persistent, Map.put(state.persistent, native, state.items[native]))
    else
      state
    end
  end

  defp notification("item/plan/delta", %{"itemId" => native, "delta" => delta}, state),
    do: state |> ensure_item(native, :plan) |> buffer(native, "markdown", delta)

  # The agent's own todo list for the turn.
  defp notification("turn/plan/updated", %{"plan" => plan} = params, state) when is_list(plan) do
    steps =
      for {step, index} <- Enum.with_index(plan, 1) do
        %{
          "id" => "step-#{index}",
          "text" => non_empty(step["step"], "Step #{index}"),
          "status" =>
            case step["status"] do
              "completed" -> "completed"
              "inProgress" -> "running"
              _ -> "pending"
            end
        }
      end

    explanation =
      if is_binary(params["explanation"]) and params["explanation"] != "",
        do: params["explanation"]

    write_todo(state, "turn-plan:#{params["turnId"]}", steps, explanation)
  end

  defp notification(
         "item/agentMessage/delta",
         %{"itemId" => native, "delta" => delta},
         state
       ) do
    if state.suppressed[native],
      do: state,
      else: state |> ensure_item(native, :assistant) |> buffer(native, "text", delta)
  end

  defp notification("item/reasoning/" <> _, %{"itemId" => native, "delta" => delta}, state),
    do: state |> ensure_item(native, :reasoning) |> buffer(native, "text", delta)

  # A further section of a summary, which starts a paragraph of its own.
  defp notification(
         "item/reasoning/summaryPartAdded",
         %{"itemId" => native, "summaryIndex" => index},
         state
       )
       when is_integer(index) and index > 0,
       do: state |> ensure_item(native, :reasoning) |> buffer(native, "text", "\n\n")

  defp notification(
         "item/commandExecution/outputDelta",
         %{"itemId" => native, "delta" => delta},
         state
       ),
       do:
         state
         |> ensure_item(native, :command, %{"input" => "", "output" => ""})
         |> buffer(native, "output", delta)

  # A question Codex asks without waiting for the answer (`delivery: "async"`): there
  # is no call to answer, so the user's answer goes back as a message
  # (`HalC2.Orchestration`'s `runtime-request.respond`).
  defp notification(
         "item/completed",
         %{
           "item" =>
             %{"type" => "agentMessage", "delivery" => "async", "questions" => [_ | _] = asked} =
               item
         },
         state
       ) do
    questions =
      for {question, index} <- Enum.with_index(asked) do
        %{
          "id" => Integer.to_string(index),
          "header" => "Question",
          "question" => text(question["title"], "Choose an answer."),
          "options" =>
            for(
              label <- question["options"] || [],
              is_binary(label),
              do: %{"label" => label, "description" => ""}
            )
        }
      end

    {state, _request_id} = open_async_question(flush(state), "async:#{item["id"]}", questions)
    state
  end

  # Codex took a steer in: the turn recorded it.
  defp notification(
         "item/completed",
         %{"threadId" => thread, "item" => %{"type" => "userMessage"} = item},
         %{native_thread_id: thread} = state
       ),
       do: steer_read(state, user_message_key(item["content"]))

  # A final reply is the one the turn's generated images join.
  defp notification("item/completed", %{"item" => %{"type" => "agentMessage"} = item}, state),
    do: state |> flush() |> complete_item(item) |> GeneratedImages.answered(item)

  defp notification("item/completed", %{"item" => item}, state),
    do: complete_item(flush(state), item)

  # A usage report naming no turn is the running turn's.
  defp notification(
         "thread/tokenUsage/updated",
         %{"tokenUsage" => %{"last" => %{"totalTokens" => used}}} = params,
         state
       )
       when is_integer(used),
       do:
         record_usage(
           state,
           params,
           Map.get(state.turn.ids, :provider_turn),
           state.turn.native_turn_id
         )

  defp notification("error", %{"error" => error} = params, state) do
    # What a turn that ends failed with no error of its own failed with
    # (`overloaded?/3`); Codex still retrying is not that.
    state =
      if params["willRetry"] == true,
        do: state,
        else: Map.put(state, :failure_code, error_code(error["codexErrorInfo"]))

    if params["willRetry"] == true do
      retry_item(state, error)
    else
      {state, failure} = gave_up(state, error)
      %{state | failure: failure}
    end
  end

  defp notification(
         "turn/completed",
         %{"turn" => %{"id" => id}},
         %{turn: %{native_turn_id: own}} = state
       )
       when is_binary(own) and id != own,
       do: state

  defp notification("turn/completed", %{"turn" => turn}, state) do
    status =
      if turn["status"] in ["completed", "interrupted", "failed"],
        do: turn["status"],
        else: "failed"

    # A turn that finishes while it is being stopped was stopped: Codex reporting
    # it completed a moment before it acknowledges the stop does not unstop it.
    status =
      if status == "completed" and Map.get(state, :interrupting) == turn["id"],
        do: "interrupted",
        else: status

    # A turn that failed as it was stopped (a usage limit Codex reported before it
    # acknowledged the stop) failed: the stop does not overwrite the failure (upstream #35948).
    status = if status == "interrupted" and state.failure, do: "failed", else: status

    {state, failure} =
      cond do
        state.failure ->
          {state, state.failure}

        turn["error"] ->
          gave_up(state, turn["error"])

        true ->
          {state, nil}
      end

    code =
      case turn["error"] do
        %{"codexErrorInfo" => info} when info != nil -> error_code(info)
        _ -> Map.get(state, :failure_code)
      end

    state =
      if overloaded?(state, status, code),
        do: hold_for_overload(state, failure || "Codex's servers are overloaded"),
        else: turn_ended(state, status, failure)

    # The turn is over: what a compaction inside it dropped goes back now, once its end
    # is recorded. A store that refuses that end replays this report from before it
    # (`Unrecorded`), so the context goes back once either way.
    restore_compacted(state)
  end

  defp notification(_method, _params, state), do: state

  # A notification whose params are not the shape its method has is reported once, by
  # its method and what was wrong with it, and skipped: the turn goes on, rather than
  # the runtime crashing on it and the run failing for a reason that hides it
  # (upstream #23650).
  defp notified(method, params, state) do
    if method == "thread/tokenUsage/updated", do: spent(state, params)
    notification(method, params, state)
  rescue
    error in [ArgumentError, BadMapError, FunctionClauseError, KeyError, Protocol.UndefinedError] ->
      Logger.error(
        "codex sent an invalid #{inspect(method)} notification: #{Exception.format_banner(:error, error, __STACKTRACE__)}"
      )

      state
  end

  # Whether a notification is of the turn under way, as the notification clauses that drop
  # the others have it: none is between turns or a goal's turns, nor another turn's item.
  defp this_turn?(_params, %{turn: nil}), do: false

  defp this_turn?(_params, %{turn: %{native_turn_id: nil}, goal_hold: hold}) when hold != nil,
    do: false

  defp this_turn?(_params, %{turn: %{native_turn_id: nil}, overload: %{hold: hold}})
       when hold != nil,
       do: false

  defp this_turn?(_params, %{reset_hold: %{}}), do: false

  defp this_turn?(
         %{"threadId" => thread, "turnId" => turn_id},
         %{native_thread_id: thread, turn: %{native_turn_id: current}}
       ),
       do: turn_id == current

  defp this_turn?(_params, _state), do: true

  # How full the conversation's context is, for the context meter. It belongs to the
  # provider thread, so it outlives the run, and a model change, until Codex says more.
  # Provider turn `turn` keeps it too, which says which run it counts
  # (`HalC2.Orchestration.Handoff.room/3`); the provider thread is the one that turn ran
  # on, or the running turn's. A report from another conversation than the runtime's says
  # nothing of either; one of a turn the MC never recorded (one whose run ended as Codex
  # started it) says nothing of the provider thread's. The same report says what Codex's
  # turn `native` used itself (`TurnUsage`).
  defp record_usage(state, %{"tokenUsage" => %{"last" => last} = usage} = params, turn, native) do
    counts =
      for {key, field} <- [
            {"inputTokens", "inputTokens"},
            {"cachedInputTokens", "cachedInputTokens"},
            {"outputTokens", "outputTokens"},
            {"reasoningOutputTokens", "reasoningOutputTokens"}
          ],
          is_integer(last[field]),
          into: %{"usedTokens" => max(last["totalTokens"], 0)},
          do: {key, max(last[field], 0)}

    window = usage["modelContextWindow"]

    snapshot =
      if is_integer(window) and window > 0, do: Map.put(counts, "maxTokens", window), else: counts

    if params["threadId"] in [nil, state.native_thread_id] do
      state
      |> Map.update!(:turn_usage, &TurnUsage.add(&1, state.native_thread_id, native, usage))
      |> put_usage(turn, native, snapshot)
    else
      state
    end
  end

  defp put_usage(state, turn, native, snapshot) do
    commit(state, fn stream ->
      stored = turn && HalC2.StreamState.fetch(stream, "provider-turn", turn)

      provider_thread =
        cond do
          stored ->
            stored["providerThreadId"]

          state.turn && turn in [nil, Map.get(state.turn.ids, :provider_turn)] ->
            state.turn.ids.provider_thread

          true ->
            nil
        end

      [
        provider_thread &&
          Orchestration.upsert(
            stream,
            "provider-thread",
            provider_thread,
            &Map.put(&1, "contextUsage", snapshot)
          ),
        stored &&
          Orchestration.upsert(
            stream,
            "provider-turn",
            turn,
            &(&1
              |> Map.put("tokenUsage", Map.put(snapshot, "updatedAt", Entities.now()))
              |> Map.merge(turn_tokens(state, stream, native, &1["status"] == "completed")))
          )
      ]
    end)

    state
  end

  defp begin_usage(state, native, run) do
    usage = TurnUsage.begin(state.turn_usage, state.native_thread_id, native, run)
    %{state | turn_usage: usage}
  end

  # What Codex's turn `native` used itself, as its provider turn has it; nothing to
  # change for a turn the runtime no longer counts.
  defp turn_tokens(state, stream, native, completed) do
    case TurnUsage.run(state.turn_usage, native) do
      nil ->
        %{}

      run ->
        subagents = HalC2.Orchestration.NativeSubagent.ran?(stream, run)
        usage = TurnUsage.report(state.turn_usage, native, completed, subagents)
        %{"turnTokenUsage" => usage}
    end
  end

  # The turn's own usage as it ends `status`, before its provider turn does.
  defp usage_ended(%{turn: %{native_turn_id: native, ids: %{provider_turn: id}}} = state, status)
       when is_binary(native) do
    commit(state, fn stream ->
      [
        HalC2.StreamState.get(stream, "provider-turn")[id] &&
          Orchestration.upsert(
            stream,
            "provider-turn",
            id,
            &Map.merge(&1, turn_tokens(state, stream, native, status == "completed"))
          )
      ]
    end)

    %{state | turn_usage: TurnUsage.ended(state.turn_usage)}
  end

  # A goal's run that ends between Codex's turns, whose last one ended already.
  defp usage_ended(state, _status), do: state

  # The instance quota is published under, resolved once: a turn's own
  # instance when settings here know it, or the driver when they do not (a
  # thread carried from another machine, say — such a turn physically ran
  # under the built-in configuration).
  defp resolved_instance(instance),
    do: if(HalC2.Settings.known_instance?(instance, "codex"), do: instance, else: "codex")

  # Fills in the latest turn's instance from the thread when this runtime
  # has captured none (it started, or was upgraded, between turns), so a
  # late update from the still-connected app-server joins that turn's
  # instance. Resolved once, here, and kept from then on.
  defp with_instance(state) do
    case Map.get(state, :instance) do
      instance when is_binary(instance) ->
        state

      _ ->
        Map.put(state, :instance, resolved_instance(latest_run_instance(state)))
    end
  end

  defp latest_run_instance(state) do
    case Map.get(state, :thread_id) do
      thread_id when is_binary(thread_id) ->
        run =
          thread_id
          |> HalC2.Streams.state()
          |> HalC2.StreamState.list("run")
          |> Enum.max_by(& &1["ordinal"], fn -> nil end)

        if run, do: run["providerInstanceId"]

      _ ->
        nil
    end
  end

  # Codex retries a failed request itself and reports each attempt: one work-log item
  # per turn (`terminal-failure:<provider turn>`), updated by every attempt and closed
  # with the turn. The attempt comes from Codex's own "2/5" when the message has one.
  # A turn the MC retried after Codex was overloaded goes on with the run's open retry
  # entry (`hold_for_overload/2`), so one turn never shows two.
  defp retry_item(state, error) do
    native =
      case state.overload do
        %{native: native} when is_map_key(state.items, native) -> native
        _ -> "terminal-failure:#{state.turn.ids.provider_turn}"
      end

    message = error["message"] || "Codex is retrying a failed request"
    code = error_code(error["codexErrorInfo"])

    failure = %{
      "class" =>
        cond do
          code in ["usageLimitExceeded", "rateLimitExceeded"] -> "usage_limit"
          transport_error?(code) -> "transport_error"
          true -> "provider_error"
        end,
      "message" =>
        case String.trim(error["additionalDetails"] || "") do
          "" -> message
          details -> details
        end,
      "code" => code,
      "retryable" => true
    }

    state =
      state
      |> flush()
      |> ensure_item(native, :error, %{"title" => "Provider retry", "failure" => failure})

    %{id: item_id} = state.items[native]
    at = Entities.now()

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "turn-item", item_id, fn item ->
          previous = item["retry"] || %{}

          retry =
            case Regex.run(~r/\b([1-9]\d*)\s*\/\s*([1-9]\d*)\b/, message) do
              [_, attempt, max] ->
                %{
                  "attempt" => String.to_integer(attempt),
                  "maxAttempts" => String.to_integer(max)
                }

              # Counted on, with no limit: an earlier notice's ("5/5") no longer
              # holds once Codex retries past it, waiting for the network (upstream #29224).
              nil ->
                %{"attempt" => (previous["attempt"] || 0) + 1, "maxAttempts" => nil}
            end

          Map.merge(item, %{
            "failure" => failure,
            "retry" => Map.put(retry, "retryDelayMs", nil),
            "updatedAt" => at
          })
        end)
      ]
    end)

    # Whether the latest attempt was refused with 429 Too Many Requests
    # (`usage_limited_retry/1`).
    %{state | turn: Map.put(state.turn, :retry_429, http_429?(error))}
    |> retrying(native)
  end

  # Codex retrying on 429 Too Many Requests until the retry's deadline is out of usage,
  # as Codex giving up after repeated 429s is (`usage_limit_error?/1`): the turn fails
  # as a usage limit, with the reset when Codex has reported one (upstream #33130).
  # Other retries, and other providers', fail as the provider error they were.
  defp usage_limited_retry(%{turn: %{retry_429: true, retry_failure: failure} = turn} = state) do
    at = DateTime.utc_now()

    reset =
      usage_limit_reset(Map.get(state, :rate_limits), at) ||
        text_reset(failure["message"], at, state)

    failure = Map.merge(failure, %{"class" => "usage_limit", "resetAt" => reset})
    %{state | turn: %{turn | retry_failure: failure}}
  end

  defp usage_limited_retry(state), do: state

  # A turn an earlier stop left running (`state.leftover`) is stopped before the
  # next one starts, so Codex never runs two turns of the thread at once. Codex's
  # answer to the stop is not its end: the next turn is held until Codex reports the
  # left-over one ended (`turn/completed`), and fails if it has not by the stop's
  # deadline (`{:leftover_deadline, _}`), the turn still left over for the one after.
  # One that cannot be stopped (the app-server does not answer) fails the next at once;
  # one whose app-server is gone ended with it.
  defp stop_leftover(%{leftover: %{turn: turn_id, thread: thread}, conn: conn} = state)
       when conn != nil do
    case ask(conn, "turn/interrupt", %{"threadId" => thread, "turnId" => turn_id}, 5_000) do
      :gone ->
        leftover_ended(state, "interrupted")

      {:error, reason} when not is_map(reason) ->
        Logger.warning("codex left-over turn #{turn_id} did not stop: #{inspect(reason)}")
        {:leftover, @leftover_running, state}

      reply ->
        with {:error, reason} <- reply,
             do:
               Logger.warning(
                 "codex refused to stop left-over turn #{turn_id}: #{inspect(reason)}"
               )

        {:held, hold_for_leftover(state)}
    end
  end

  defp stop_leftover(state), do: %{state | leftover: nil}

  defp asked_between_turns(message, %{turn: turn} = state) do
    {:noreply, state} = handle_info(message, %{state | turn: nil})
    %{state | turn: turn}
  end

  # Closes what the turn asked the user, unanswered.
  defp cancel_requests(state) do
    Enum.reduce(
      Map.keys(state.requests),
      %{state | requests: %{}},
      &resolve_request(&2, &1, nil, "cancelled")
    )
  end

  # Ends the run of a turn Codex may go on running: the next one stops it first
  # (`stop_leftover/1`), what it sends for the turn afterwards is not the thread's, and a
  # turn the store failed leaves its provider turn reading as running until then.
  # TurnWatch watches it until its end records, so a crash here still ends it.
  defp leave_over(state, turn_id) do
    leftover = %{
      turn: turn_id,
      thread: state.native_thread_id,
      provider_turn: state.turn.ids[:provider_turn]
    }

    if is_binary(leftover.provider_turn),
      do: TurnWatch.watch_leftover(state.thread_id, leftover.provider_turn)

    state =
      case Map.put(state, :leftover, leftover) do
        %{unrecorded: %{} = unrecorded} = state ->
          %{state | unrecorded: %{unrecorded | provider_turn: "running"}}

        state ->
          state
      end

    end_turn(state, "interrupted", nil)
  end

  # A turn still running here when the next starts lost its run without this runtime
  # ending it (cancelled, rolled back): Codex may go on with it, so it is left over and
  # stopped first, as a stop that missed its deadline leaves one (upstream #34639).
  defp abandoned_leftover(%{turn: %{native_turn_id: native} = turn, leftover: nil} = state)
       when is_binary(native) do
    leftover = %{
      turn: native,
      thread: state.native_thread_id,
      provider_turn: turn.ids[:provider_turn]
    }

    if is_binary(leftover.provider_turn),
      do: TurnWatch.watch_leftover(state.thread_id, leftover.provider_turn)

    %{state | leftover: leftover}
  end

  defp abandoned_leftover(state), do: state

  defp held?(state), do: match?(%{turn: %{}, leftover: %{hold: _}}, state)

  # The held run is the runtime's from here, so its crash ends the run (TurnWatch). Codex
  # has not been asked for its turn, whatever ends it meanwhile.
  defp hold_for_leftover(state) do
    TurnWatch.claim(state.thread_id, state.turn.ids.run)
    hold = make_ref()
    deadline = Application.get_env(:hal_c2, :codex_interrupt_deadline_ms, 10_000)
    Process.send_after(self(), {:leftover_deadline, hold}, deadline)
    turn = Map.put(state.turn, :unsent, true)
    %{state | turn: turn, leftover: Map.put(state.leftover, :hold, hold)}
  end

  defp leftover_ended(%{leftover: %{provider_turn: id}} = state, status) do
    if is_binary(id), do: record_leftover_end(state, id, status)
    %{state | leftover: nil}
  end

  defp leftover_ended(state, _status), do: state

  # Nothing else ends the left-over turn's provider turn, its run long over: an end the
  # store refuses, or that a turn it failed drops (`Unrecorded`), goes to TurnWatch,
  # which tries it again until it records, whether or not this runtime lives (#1436).
  defp record_leftover_end(state, id, status) do
    recorded? =
      not Map.has_key?(state, :unrecorded) and
        try do
          HalC2.Orchestration.TurnWriter.provider_turn_ended(state.thread_id, id, status)
        rescue
          error in HalC2.Streams.Unrecorded ->
            Logger.warning("codex left-over turn #{id} ended unrecorded: #{error.message}")
            false
        end

    if recorded?,
      do: TurnWatch.leftover_recorded(state.thread_id, id),
      else: TurnWatch.leftover_ended(state.thread_id, id, status)
  end

  # `stream` is `:ended` when the turn ends because its app-server (and with
  # it the event stream) is gone, not because Codex reported the turn's end.
  defp end_turn(state, status, failure, stream \\ :open)

  # The turn ended already, and its run waited to hear when its limit resets
  # (`hold_for_reset/4`): it ends as that turn did, whatever ends the wait.
  defp end_turn(%{turn: turn, reset_hold: %{} = held} = state, _status, _failure, stream) do
    turn = %{turn | native_turn_id: held.turn}
    close_turn(%{state | turn: turn, reset_hold: nil}, held.status, held.failure, stream)
  end

  defp end_turn(state, status, failure, stream) do
    state = state |> flush() |> named_retry_reset()
    failure = named_reset(state, failure)

    with :open <- stream,
         true <- unnamed_reset?(state, status, failure),
         hold = System.unique_integer([:positive]),
         :asked <- ask_reset(state, hold),
         true <- reset_awaited?(state) do
      hold_for_reset(state, status, failure, hold)
    else
      _ -> close_turn(state, status, failure, stream)
    end
  end

  # Settles the turn and its run.
  defp close_turn(state, status, failure, stream) do
    state = state |> flush() |> named_retry_reset()
    failure = named_reset(state, failure)

    state =
      if status in ["interrupted", "failed"], do: announce_unread(state, status), else: state

    state = cancel_requests(state)

    # A completed turn's commands still running go on in the background; an
    # interrupted or failed turn stops them, and an interrupt everything else too.
    # Other items the provider left running end with the turn, as with Claude and ACP.
    state =
      case status do
        "completed" ->
          state |> to_background() |> to_persistent()

        _ ->
          for {_native, process} <- state.running, do: terminate_terminal(state, process)

          state = %{
            state
            | running: %{},
              persistent: Map.drop(Map.get(state, :persistent, %{}), Map.keys(state.items))
          }

          if status == "interrupted", do: end_background(state, status), else: state
      end

    # The turn's subagents end with an interrupted turn (Stop stops them too)
    # and with a turn whose stream ended: the app-server that held their
    # threads is gone, so nothing will report them again. A failed or
    # completed turn Codex itself reported leaves them carrying on in their
    # own threads, settled by Codex's own reports of them.
    state =
      if status == "interrupted" or stream == :ended,
        do: finish_subagents(state, status),
        else: state

    # A usage-limit stop whose reset Codex had not named learns it from a later
    # report (`learn_reset/2`).
    state =
      if unnamed_reset?(state, status, failure),
        do:
          Map.put(state, :usage_failure, %{
            ids: state.turn.ids,
            reported: Orchestration.Delegation.open_child?(state.thread_id)
          }),
        else: state

    state = end_images(state, status, stream)
    state = state |> close_open_items(status) |> usage_ended(status)
    finish(state, status, failure)

    run_id = state.turn.ids.run

    state
    |> Map.merge(%{
      turn: nil,
      items: %{},
      mcp_calls: %{},
      requests: %{},
      interrupting: nil,
      goal_hold: nil,
      overload: nil
    })
    |> Map.put(:last_turn_status, status)
    |> Map.put(:last_run, run_id)
    # A goal's run ended before Codex's next turn: what waited for it comes after.
    |> release_goal_wakes()
    # Windows reported while the turn was ending already name the reset.
    |> learn_reset(Map.get(state, :rate_limits))
  end

  # Codex repeats the readings it has cached, which an account check may have overtaken
  # since: a window goes on to the published limits only when it says something this
  # session has not already passed on for the instance (upstream #26331).
  defp pass_on_limits(%{instance: instance} = state, windows) do
    passed =
      case Map.get(state, :limits_passed) do
        {^instance, passed} -> passed
        _ -> %{}
      end

    now = Map.new(windows, &{&1["id"], Map.merge(passed[&1["id"]] || %{}, &1)})
    new = for w <- windows, now[w["id"]] != passed[w["id"]], do: w
    HalC2.ProviderUsageLimits.update(instance, new)
    Map.put(state, :limits_passed, {instance, Map.merge(passed, now)})
  end

  # Whether a turn ending so ends on a usage limit whose reset Codex has not named. The
  # failure is the one the run ends with: a turn stopped at its retry deadline ends with
  # the retry's (`retry_ending/3`). A sharing limit has no reset of its own: an ordinary
  # usage window's reset reported later is not taken as its.
  defp unnamed_reset?(state, status, failure) do
    case retry_ending(state, status, failure) do
      {"failed", %{"class" => "usage_limit"} = ending} ->
        ending["resetAt"] == nil and !Map.get(state, :sharing_limit)

      _ ->
        false
    end
  end

  # A turn can stop on a limit whose windows Codex did not report (the first request of a
  # session, upstream #27791): the reset is asked for, and `learn_reset/2` takes it from
  # the answer unless a report names one first. An instance on another endpoint is not
  # asked: its answer would be the home's ChatGPT login's.
  defp ask_reset(%{conn: conn} = state, hold) when conn != nil do
    if HalC2.ProviderUsageLimits.unsupported?(with_instance(state).instance) do
      :unsupported
    else
      Connection.ask(conn, "account/rateLimits/read", nil, {:limits_read, hold})
      :asked
    end
  end

  defp ask_reset(_state, _hold), do: :gone

  # Whether the run's end waits for the answer. Only a delegated child's does: its caller
  # is told of the end once, and one that resumes at the reset has not ended yet
  # (`HalC2.Orchestration.Delegation.finished/3`). Any other thread shows the reset when
  # it is known. Nor does a run that was stopped wait, or one the store already failed; a
  # stop at a retry's deadline is nobody's.
  defp reset_awaited?(state) do
    stopped? = state.stopped and not is_map_key(state.turn, :retry_failure)

    not stopped? and not is_map_key(state, :unrecorded) and not stop_requested?(state) and
      Orchestration.Delegation.open_child?(state.thread_id)
  end

  # The turn is over but its run goes on until Codex answers, names the reset in a report,
  # goes, or takes longer than `reset_answer_ms/0`; a stop or a message ends it at once.
  # Nothing of the turn is settled before that, so it all ends in one step.
  defp hold_for_reset(state, status, failure, hold) do
    Process.send_after(self(), {:reset_unanswered, hold}, reset_answer_ms())
    held = %{hold: hold, turn: state.turn.native_turn_id, status: status, failure: failure}

    %{
      state
      | turn: %{state.turn | native_turn_id: nil},
        interrupting: nil,
        reset_hold: held
    }
  end

  defp reset_answered(%{turn: %{}, reset_hold: %{hold: hold}} = state, hold),
    do: end_turn(state, "failed", nil)

  defp reset_answered(state, _hold), do: state

  # How long a delegated child's end waits for Codex to say when its limit resets.
  defp reset_answer_ms, do: Application.get_env(:hal_c2, :codex_reset_answer_ms, 5_000)

  # `failure` with the reset Codex named since it reported it. The run ends with it, as a
  # delegated task's child must: with none, its caller is told at once that it failed.
  defp named_reset(state, %{"class" => "usage_limit"} = failure) do
    at = DateTime.utc_now()
    snapshot = Map.get(state, :rate_limits)
    # A sharing limit has no reset of its own.
    unnamed? = failure["resetAt"] == nil and not Map.get(state, :sharing_limit, false)
    reset = if unnamed?, do: usage_limit_reset(snapshot, at)

    if reset,
      do:
        Map.merge(failure, %{
          "resetAt" => reset,
          "message" => usage_limit_message(snapshot, at)
        }),
      else: failure
  end

  defp named_reset(_state, failure), do: failure

  # The same for a retry stopped at its deadline, whose failure the turn ends with
  # (`retry_ending/3`).
  defp named_retry_reset(%{turn: %{retry_failure: failure} = turn} = state),
    do: %{state | turn: %{turn | retry_failure: named_reset(state, failure)}}

  defp named_retry_reset(state), do: state

  # A turn that stopped on a limit before Codex named its reset (`usage_failure`)
  # takes it from `snapshot`, the first reading of Codex's windows that names one, as
  # if the windows had been there when it stopped: its failure, and with it the
  # thread's `usageLimitResetAt` and limit recovery (`HalC2.Orchestration.LimitRecovery`).
  # A delegated child whose task ended without one is not resumed on its own: its caller
  # was told it failed, and nobody waits for more of its work.
  defp learn_reset(%{usage_failure: %{ids: ids} = stopped} = state, snapshot) do
    at = DateTime.utc_now()

    case usage_limit_reset(snapshot, at) do
      nil ->
        state

      reset ->
        fields = %{"message" => usage_limit_message(snapshot, at), "resetAt" => reset}
        commit(state, &learned_reset(&1, ids, fields, Map.get(stopped, :reported, false)))
        Map.put(state, :usage_failure, nil)
    end
  end

  defp learn_reset(state, _snapshot), do: state

  # --- Codex goals ------------------------------------------------------------------
  #
  # `/goal` drives Codex's own goal (`HalC2.Codex.Goals`; upstream CodexAdapterV2's
  # runGoalCommand). While a goal is active Codex starts a turn of its own for it a
  # moment after each one ends: those turns are the same run, which stays Working
  # until the goal stops being active, or Codex does not go on within the grace.

  # The run Codex works toward an active goal in while one of its turns runs, unless
  # the user stopped it. Between the goal's turns there is no turn to steer into. A run
  # whose goal Codex took out of active (finished, paused, out of budget) during a turn
  # is still the goal's until that turn ends (`put_goal/2` marks it).
  defp goal_run(%{
         turn: %{ids: %{run: run}, native_turn_id: turn} = running,
         stopped: false,
         goal_stop: false,
         goal: goal
       })
       when is_binary(turn) do
    if Goals.active?(goal) or Map.get(running, :goal_run, false), do: run
  end

  defp goal_run(_state), do: nil

  # How long a goal's run waits for Codex's next turn (upstream's
  # CODEX_GOAL_CONTINUATION_GRACE).
  defp goal_grace_ms, do: Application.get_env(:hal_c2, :codex_goal_grace_ms, 5_000)

  # The provider thread the goal shows on. A runtime new to it (started since a
  # restart or a release) carries on from the goal it last showed.
  defp goal_thread(%{goal_thread: id} = state, %{ids: %{provider_thread: id}}), do: state

  defp goal_thread(state, %{ids: %{provider_thread: id}}) do
    shown =
      state.thread_id
      |> HalC2.Streams.state()
      |> HalC2.StreamState.get("provider-thread")
      |> Map.get(id, %{})

    %{state | goal_thread: id, goal: shown["goal"]}
  end

  defp goal_thread(state, _turn), do: state

  # A `/goal` command. Only setting a goal and resuming one start Codex working; the
  # others end their run once Codex has answered, with a reply when there is one.
  defp begin_goal_turn(state, turn, command) do
    with {:ok, state} <- goal_allowed(state, command),
         {:ok, state} <- version_gate(state, turn),
         {:ok, state} <- connect(state, turn),
         {:ok, state, turn} <- open_thread(state, turn),
         :ok <- unstopped(state, turn),
         {:ok, got} <- goal_call(state, "thread/goal/get", %{}) do
      # Looking at a goal that waits for a delegated task leaves it waiting.
      state = if command == :show, do: state, else: Map.put(state, :goal_waits, nil)
      run_goal(state, turn, command, Goals.from_codex(got["goal"]))
    end
  end

  defp goal_allowed(state, {:set, objective}) do
    case Goals.check(objective) do
      :ok -> {:ok, state}
      {:error, message} -> {:error, {:goal_refused, message}, state}
    end
  end

  defp goal_allowed(state, _command), do: {:ok, state}

  defp run_goal(state, turn, :show, goal),
    do: goal_command_done(state, turn, Goals.describe(goal))

  defp run_goal(state, turn, command, nil) when command in [:clear, :pause, :resume],
    do: goal_command_done(state, turn, Goals.describe(nil))

  defp run_goal(state, turn, :clear, _goal) do
    with {:ok, _} <- goal_call(state, "thread/goal/clear", %{}) do
      state |> settle_goal(nil) |> goal_command_done(turn, nil)
    end
  end

  defp run_goal(state, turn, :pause, _goal) do
    with {:ok, got} <- goal_call(state, "thread/goal/set", %{"status" => "paused"}) do
      state
      |> settle_goal(Goals.from_codex(got["goal"]))
      |> goal_command_done(turn, nil)
    end
  end

  # Codex starts the resumed goal's turn itself: the run waits for it as it does
  # between a goal's turns. That turn carries none of HAL-C2's text, so a conversation
  # Codex lost is not handed the thread here: the next turn HAL-C2 sends hands it.
  defp run_goal(state, turn, :resume, _goal) do
    case goal_run_started(state, turn) do
      {:ok, state} ->
        # The run has begun, and Codex starts the goal's turn as it takes this.
        with {:ok, got} <-
               goal_call(sending(state), "thread/goal/set", %{"status" => "active"}) do
          state = put_goal(state, Goals.from_codex(got["goal"]))

          if Goals.active?(state.goal),
            do: {:ok, wait_for_goal_turn(state)},
            else: {:ok, end_turn(state, "completed", nil)}
        end

      {:ended, state} ->
        {:ok, state}
    end
  end

  # A new goal replaces the one there is, and starts paused until its first turn is
  # under way, so the turn is the one asked to work toward it. The thread shows only
  # the goal that results, never the cleared or paused ones on the way.
  defp run_goal(state, turn, {:set, objective}, goal) do
    paused = %{"objective" => objective, "status" => "paused"}

    with {:ok, _} <- if(goal, do: goal_call(state, "thread/goal/clear", %{}), else: {:ok, %{}}),
         {:ok, _} <- goal_call(state, "thread/goal/set", paused),
         {:ok, native_turn, state, turn} <-
           send_turn(state, turn, &Goals.first_turn(&1, objective)),
         {:ok, %{turn: %{}} = state} <- native_turn_started(state, turn, native_turn) do
      activate_goal(state)
    end
  end

  # The running turn works toward the thread's goal from here.
  defp activate_goal(state) do
    mark = goal_mark()

    case goal_call(state, "thread/goal/set", %{"status" => "active"}) do
      {:ok, got} ->
        {:ok, state |> drop_goal_reports(mark) |> put_goal(Goals.from_codex(got["goal"]))}

      {:error, reason, state} ->
        Logger.warning("codex goal not activated: #{inspect(reason)}")
        {:ok, state}
    end
  end

  # The turn that just started is the one a goal paused by `pause_for_wake/1` waited
  # for, unless the goal is no longer paused or is another conversation's. A goal Codex
  # did not take up again waits for the next turn.
  defp resume_waiting_goal(state) do
    waiting = Map.get(state, :goal_waits)

    if waiting != nil and waiting == state.native_thread_id and paused?(state.goal) do
      {:ok, state} = activate_goal(state)
      {:ok, if(paused?(state.goal), do: state, else: Map.put(state, :goal_waits, nil))}
    else
      {:ok, Map.put(state, :goal_waits, nil)}
    end
  end

  defp paused?(goal), do: match?(%{"status" => "paused"}, goal)

  defp goal_call(state, method, params) do
    case native_call(state.conn, method, Map.put(params, "threadId", state.native_thread_id)) do
      {:ok, result} when is_map(result) ->
        {:ok, result}

      {:ok, _result} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, if(ended?(reason), do: reason, else: rpc_message(reason)), state}
    end
  end

  # A goal command's run, which no Codex turn of its own carries: it has no provider
  # turn until Codex starts one for the goal (`adopt_goal_turn/2`), and Codex got no
  # prompt of it (`TurnWriter.confirmed/2`).
  defp goal_run_started(state, %{ids: ids} = turn) do
    at = Entities.now()
    ids = ids |> Map.delete(:provider_turn) |> Map.put(:prompt, false)
    turn = Map.merge(turn, %{ids: ids, native_turn_id: nil})
    TurnWatch.claim(state.thread_id, ids.run)

    commit_active(state, ids.run, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "run-attempt",
          ids.attempt,
          &Map.merge(&1, %{"status" => "running", "startedAt" => at})
        ),
        Orchestration.upsert(
          stream,
          "run",
          ids.run,
          &Map.merge(&1, %{
            "status" => "running",
            "startedAt" => run_clock(stream, ids.run, at)
          })
        ),
        Orchestration.upsert(
          stream,
          "node",
          ids.root_node,
          &Map.put(&1, "status", "running")
        ),
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &(Map.merge(&1, %{
              "status" => "active",
              "nativeThreadRef" => Entities.provider_ref(state.native_thread_id),
              "updatedAt" => at
            })
            |> took(turn)
            |> Map.merge(owed_thread(state, ids)))
        ),
        Orchestration.upsert(
          stream,
          "thread",
          ids.thread,
          &Map.put(&1, "activeProviderThreadId", ids.provider_thread)
        )
      ] ++ Orchestration.run_taken(stream, ids.run)
    end)
    |> case do
      :ok ->
        state = %{state | turn: turn}
        observe_started(state)
        observe_item(state, "completed", goal_item(ids.run))
        {:ok, state}

      :ended ->
        {:ended, %{state | turn: nil}}
    end
  end

  # A run that opened a native thread for one Codex lost handed it nothing. The mark any
  # handoff leaves until it is known to have arrived (`Handoff.plan/6`) has the next run
  # hand over the whole thread, also when this runtime is no longer there to say so.
  defp owed_thread(%{fresh_start: true}, ids),
    do: %{"unconfirmedRunId" => ids.run, "unconfirmedSince" => 0}

  defp owed_thread(_state, _ids), do: %{}

  defp goal_command_done(state, turn, reply) do
    case goal_run_started(state, turn) do
      {:ok, state} ->
        state = if reply, do: goal_reply(state, reply), else: state
        {:ok, end_turn(state, "completed", nil)}

      {:ended, state} ->
        {:ok, state}
    end
  end

  defp goal_reply(state, reply) do
    native = "goal-command:#{state.turn.ids.run}"

    state
    |> ensure_item(native, :assistant)
    |> finish_item(native, "completed", &Map.merge(&1, %{"text" => reply, "streaming" => false}))
  end

  # Codex's goal reports already here behind its answer to a goal command are stale
  # once the answer is in, so the answer stands: a clear or pause that Codex answered is
  # newer than its report that it had finished the goal.
  defp settle_goal(state, answered), do: state |> drop_goal_reports() |> put_goal(answered)

  # Drops Codex's goal reports ahead of `mark`, by default all those already here.
  # Setting a goal passes through cleared and paused ones on its way, whose reports are
  # stale once Codex answers the activation, but marks its mailbox before asking: the
  # connection reports to this process in the order Codex wrote, so what Codex said of
  # the goal after it was asked (finishing it in turns of its own, before the answer is
  # read) is behind the mark and still heard, after those turns. A mark left by a call
  # that failed is dropped by `handle_info/2`'s last clause.
  defp goal_mark do
    mark = make_ref()
    send(self(), {:codex_goal_mark, mark})
    mark
  end

  defp drop_goal_reports(%{conn: conn} = state, mark \\ goal_mark()) do
    receive do
      {:codex_goal_mark, ^mark} ->
        state

      {:json_rpc, ^conn, {:notification, "thread/goal/" <> _, _params}} ->
        drop_goal_reports(state, mark)
    end
  end

  defp put_goal(%{goal: goal} = state, goal), do: state

  defp put_goal(state, goal) do
    if state.turn, do: observe_item(state, "completed", goal_item(state.turn.ids.run))

    if id = state.goal_thread do
      at = Entities.now()

      commit(state, fn stream ->
        [
          HalC2.StreamState.get(stream, "provider-thread")[id] &&
            Orchestration.upsert(
              stream,
              "provider-thread",
              id,
              &Map.merge(&1, %{"goal" => goal, "updatedAt" => at})
            )
        ]
      end)
    end

    # A turn that runs while the goal is or was active works toward it to its end.
    turn =
      if state.turn != nil and (Goals.active?(state.goal) or Goals.active?(goal)),
        do: Map.put(state.turn, :goal_run, true),
        else: state.turn

    %{state | goal: goal, turn: turn}
  end

  # A goal that stops being active (Codex finished it, or it was paused, cleared,
  # or ran out of budget) ends the run that waits on its next turn.
  defp goal_changed(state, goal) do
    state = put_goal(state, goal)

    if state.goal_hold != nil and not Goals.active?(goal),
      do: end_turn(%{state | goal_hold: nil}, "completed", nil),
      else: state
  end

  # A turn that completes with its goal still active is not the end of the run:
  # Codex goes on with the goal in a turn of its own.
  defp turn_ended(state, status, failure) do
    if status == "completed" and failure == nil and Goals.active?(state.goal) and
         not state.stopped,
       do: state |> hold_for_goal() |> pause_for_wake(),
       else: end_turn(state, status, failure)
  end

  # A goal has nothing to go on with while a task the thread delegated works for it:
  # Codex's next turn would only find it still running, and the result waits behind the
  # goal's run. The run ends here, its goal paused, and the turn the result starts goes
  # on with the goal (`resume_waiting_goal/1`; upstream #34898).
  defp pause_for_wake(state) do
    if Orchestration.Delegation.wake_due?(state.thread_id) do
      state = goal_grace_over(state)
      paused? = match?(%{"status" => "paused"}, state.goal)
      Map.put(state, :goal_waits, if(paused?, do: state.native_thread_id))
    else
      state
    end
  end

  # Settles the turn as `end_turn/3` would a completed one, but leaves its run
  # running for the next (`adopt_goal_turn/2`).
  defp hold_for_goal(state) do
    state = state |> flush() |> cancel_requests()

    state = state |> to_background() |> to_persistent() |> end_images("completed", :open)
    state = state |> close_open_items("completed") |> usage_ended("completed")

    %{ids: ids} = turn = state.turn
    at = Entities.now()

    # As the run's end would leave it: the run may end before Codex starts another turn.
    commit(state, fn stream ->
      done = %{"status" => "completed", "completedAt" => at}

      [
        HalC2.StreamState.get(stream, "provider-turn")[ids.provider_turn] &&
          Orchestration.upsert(stream, "provider-turn", ids.provider_turn, &Map.merge(&1, done))
        | plans_ended(stream, ids, "completed", at)
      ]
    end)

    turn = %{turn | ids: Map.delete(ids, :provider_turn), native_turn_id: nil}

    state =
      unrecorded_provider_turn(
        Map.merge(state, %{turn: turn, items: %{}, mcp_calls: %{}}),
        ids.run,
        "completed"
      )

    wait_for_goal_turn(state)
  end

  # A provider turn that ended (a goal's turn completed, an overloaded one failed) for a
  # run the store failed (`HalC2.Orchestration.Unrecorded`) reads as it ended, however
  # the run ends after.
  defp unrecorded_provider_turn(
         %{unrecorded: %{run: run, provider_turn: :pending}} = state,
         run,
         status
       ),
       do: put_in(state.unrecorded.provider_turn, status)

  defp unrecorded_provider_turn(state, _run, _status), do: state

  defp wait_for_goal_turn(state) do
    hold = System.unique_integer([:positive])
    Process.send_after(self(), {:goal_grace, hold}, goal_grace_ms())
    %{state | goal_hold: hold}
  end

  # Codex's next turn for the goal: the run's next provider turn.
  # Background results that came in while the run waited for it are steered into it.
  defp adopt_goal_turn(state, native) do
    case next_provider_turn(state, native) do
      {:ok, state} ->
        release_goal_wakes(%{state | goal_hold: nil})

      # The run ended meanwhile (its thread was deleted): nothing watches the turn.
      :ended ->
        %{state | turn: nil, goal_hold: nil} |> release_goal_wakes() |> stop_goal_turn(native)
    end
  end

  # Codex's turn `native` goes on with the run that waits for it (a goal's, or one
  # retried after Codex was overloaded): it is the run's next provider turn, and the
  # turn's own state starts afresh. `:ended` when the run ended meanwhile.
  defp next_provider_turn(state, native) do
    %{ids: ids} = turn = state.turn
    ids = Map.put(ids, :provider_turn, "provider-turn:codex:#{native}")
    at = Entities.now()
    state = begin_usage(state, native, ids.run)

    commit_active(state, ids.run, fn stream ->
      [
        Orchestration.create(
          "provider-turn",
          ids.provider_turn,
          state
          |> provider_turn(ids, native, turn.run_ordinal, at)
          |> Map.merge(turn_tokens(state, stream, native, false))
        ),
        Orchestration.upsert(
          stream,
          "run-attempt",
          ids.attempt,
          &Map.put(&1, "providerTurnId", ids.provider_turn)
        ),
        Orchestration.upsert(
          stream,
          "node",
          ids.root_node,
          &Map.put(&1, "providerTurnId", ids.provider_turn)
        )
      ]
    end)
    |> case do
      :ok ->
        {:ok,
         Map.merge(state, %{
           turn: %{turn | ids: ids, native_turn_id: native},
           last_turn: native,
           failure: nil,
           failure_code: nil,
           running: %{},
           file_changes: %{},
           final_first: nil,
           finals: %{},
           final_texts: %{},
           suppressed: %{},
           commentary: %{}
         })}

      :ended ->
        :ended
    end
  end

  # Codex did not go on with the goal within the grace: the run ends, and the goal
  # is paused so Codex does not go on later with nothing watching.
  defp goal_grace_over(state) do
    state = state |> pause_goal() |> Map.merge(%{goal_hold: nil, goal_stop: true})
    end_turn(state, "completed", nil)
  end

  # A turn Codex starts for a goal no run waits on is stopped, the goal paused. Codex
  # runs it until it reports its end, so it is left over (`stop_leftover/1`): a
  # compaction in it waits for that end, and so does the next turn.
  defp stop_goal_turn(state, native) do
    state = pause_goal(state)
    interrupt_unwaited(state, state.native_thread_id, native)

    leftover =
      state.leftover || %{turn: native, thread: state.native_thread_id, provider_turn: nil}

    %{state | leftover: leftover}
  end

  # Stops a turn no run waits on without waiting for Codex's answer, which may come late
  # or never: waiting would hold up every other report of this app-server (Upstream
  # #25322). The answer reaches this process and is dropped (`handle_info/2`'s last clause).
  defp interrupt_unwaited(%{conn: conn}, thread, turn_id) when conn != nil do
    params = %{"threadId" => thread, "turnId" => turn_id}
    Connection.request(conn, "turn/interrupt", params, :unwaited, :gen_server.reqids_new())
    :ok
  end

  defp interrupt_unwaited(_state, _thread, _turn_id), do: :ok

  # --- Codex overloaded ---------------------------------------------------------------
  #
  # Codex ends a turn failed with `serverOverloaded`, without retrying it itself, when
  # its servers are overloaded. The MC retries it (upstream #25611, CodexAdapterV2's
  # retryCapacityFailure): after a wait it starts a turn in the same conversation with
  # no input but the steers Codex never took in, so Codex goes on from its own history
  # and the message is not sent twice.
  # That turn is the run's next provider turn; the run stays Working through the wait,
  # its retry entry (`terminal-failure:<a failed provider turn>`) showing the attempt.
  # Attempts count over the run, as upstream's do: a sixth overloaded end fails it.

  @overload_retries 5

  # A turn the user stopped, or a `/compact`, is not retried.
  defp overloaded?(state, "failed", "serverOverloaded") do
    attempts =
      case state.overload do
        %{attempt: attempt} -> attempt
        nil -> 0
      end

    attempts < @overload_retries and not state.stopped and state.interrupting == nil and
      not compact_turn?(state.turn)
  end

  defp overloaded?(_state, _status, _code), do: false

  defp compact_turn?(turn),
    do:
      Map.get(turn, :attachments, []) == [] and
        String.downcase(String.trim(turn[:text] || "")) == "/compact"

  # The wait before retry `attempt`: 2s, doubling, at most 30s (upstream's).
  defp overload_delay(attempt), do: min(2_000 * Integer.pow(2, attempt - 1), 30_000)

  # Tests fix the wait with `:codex_overload_retry_ms`; the entry still shows the real one.
  defp overload_delay_ms(attempt),
    do: Application.get_env(:hal_c2, :codex_overload_retry_ms) || overload_delay(attempt)

  # Settles the overloaded turn as `end_turn/3` would a failed one, but for its retry
  # entry, and leaves its run running for the retry (`retry_overloaded/1`).
  defp hold_for_overload(state, failure) do
    %{ids: ids} = state.turn

    # The attempts count over the run. The entry an earlier attempt wrote (or Codex's
    # own, `retry_item/2`) goes on, unless a retried turn since recovered and closed it
    # (`TurnWriter`'s `recovered/3`): this attempt then starts a new one.
    {attempt, native} =
      case state.overload do
        %{attempt: attempt, native: native} when is_map_key(state.items, native) ->
          {attempt + 1, native}

        %{attempt: attempt} ->
          {attempt + 1, "terminal-failure:#{ids.provider_turn}"}

        nil ->
          {1, "terminal-failure:#{ids.provider_turn}"}
      end

    state = state |> flush() |> cancel_requests()

    for {_native, process} <- state.running, do: terminate_terminal(state, process)

    {entry, items} = Map.pop(state.items, native)

    state =
      %{
        state
        | items: items,
          running: %{},
          persistent: Map.drop(Map.get(state, :persistent, %{}), Map.keys(items))
      }
      |> close_open_items("failed")
      |> usage_ended("failed")

    message = if is_map(failure), do: failure["message"], else: failure

    state =
      %{state | items: if(entry, do: %{native => entry}, else: %{})}
      |> ensure_item(native, :error, %{"title" => "Provider retry"})

    %{id: item_id, node: node_id} = state.items[native]
    at = Entities.now()

    commit(state, fn stream ->
      retrying = %{
        "title" => "Provider retry",
        "status" => "running",
        "completedAt" => nil,
        "updatedAt" => at,
        "failure" => %{
          "class" => "provider_error",
          "message" => message,
          "code" => "serverOverloaded",
          "retryable" => true
        },
        "retry" => %{
          "attempt" => attempt,
          "maxAttempts" => @overload_retries,
          "retryDelayMs" => overload_delay(attempt)
        }
      }

      [
        Orchestration.upsert(stream, "turn-item", item_id, &Map.merge(&1, retrying)),
        Orchestration.upsert(
          stream,
          "node",
          node_id,
          &Map.merge(&1, %{"status" => "running", "completedAt" => nil})
        ),
        HalC2.StreamState.get(stream, "provider-turn")[ids.provider_turn] &&
          Orchestration.upsert(
            stream,
            "provider-turn",
            ids.provider_turn,
            &Map.merge(&1, %{"status" => "failed", "completedAt" => at})
          )
      ]
    end)

    state = retrying(state, native)
    hold = System.unique_integer([:positive])
    Process.send_after(self(), {:overload_retry, hold}, overload_delay_ms(attempt))

    # The overloaded turn drops the steers Codex accepted and never took in (hal-c2#3402):
    # they go out with the retry, ahead of any the user sends during the wait.
    unread = unread_messages(state.turn)

    turn =
      %{state.turn | ids: Map.delete(ids, :provider_turn), native_turn_id: nil}
      |> Map.put(:unread_steers, [])

    %{
      state
      | turn: turn,
        requests: %{},
        overload: %{
          attempt: attempt,
          hold: hold,
          native: native,
          failure: failure,
          steers: unread
        }
    }
    |> unrecorded_provider_turn(ids.run, "failed")
  end

  # The retry: a turn in the same conversation, its input only the steers Codex never
  # took in, those the overloaded turn accepted and those sent during the wait. A retry
  # Codex does not start fails the run, as overloaded, and says which steers it dropped.
  defp retry_overloaded(%{overload: overload} = state) do
    input = Enum.flat_map(overload.steers, &codex_input/1)

    case start_native_turn(state, state.turn, input) do
      {:ok, native, state} ->
        case adopt_retry(state, native) do
          {:ok, state} ->
            %{state | overload: %{overload | hold: nil, steers: []}}

          # The run ended meanwhile (its thread was deleted): nothing watches the turn.
          :ended ->
            interrupt_unwaited(state, state.native_thread_id, native)
            %{state | turn: nil, items: %{}, overload: nil}
        end

      {:error, reason, state} ->
        Logger.warning("codex overloaded turn not retried: #{inspect(reason)}")
        state = %{state | overload: %{overload | hold: nil}}

        # The exit of an app-server that ended is handled next, and ends the turn with it.
        if ended?(reason), do: state, else: end_turn(state, "failed", overload.failure)
    end
  end

  # Codex has started the retry when the store refuses to record it: replayed dry
  # (`Unrecorded`), the retry would start another. The runtime stops instead, as
  # `begin_held/2` does, Codex's turn with its app-server, and TurnWatch fails the run.
  defp adopt_retry(state, native) do
    next_provider_turn(state, native)
  rescue
    error in HalC2.Streams.Unrecorded ->
      Logger.error("the store refused run #{state.turn.ids.run}'s retry: #{error.message}")

      TurnWatch.unrecorded(state.thread_id, state.turn.ids.run, %{
        at: Entities.now(),
        failure: UserFacingErrors.turn_failure(:database),
        provider_turn: nil
      })

      exit({:unrecorded_start, error.message})
  end

  # Pauses an active goal, so Codex starts no more turns for it; one it starts
  # before it hears of the pause is stopped (`goal_stop`).
  defp pause_goal(state) do
    {state, goal} = ask_goal_paused(state)
    put_goal(state, goal)
  end

  # Has Codex pause an active goal, and returns the goal as it then is, for `put_goal/2`.
  defp ask_goal_paused(%{goal: %{"status" => "active"}, conn: conn} = state) when conn != nil do
    state = %{state | goal_stop: true}
    params = %{"threadId" => state.native_thread_id, "status" => "paused"}

    case safe_call(conn, "thread/goal/set", params) do
      {:ok, %{"goal" => goal}} ->
        {state, Goals.from_codex(goal)}

      other ->
        Logger.warning("codex goal not paused: #{inspect(other)}")
        {state, state.goal}
    end
  end

  defp ask_goal_paused(state), do: {state, state.goal}

  defp safe_call(conn, method, params) do
    Connection.call(conn, method, params, 10_000)
  catch
    :exit, reason -> {:error, reason}
  end

  # The app-server went, and what earlier turns left running in it: its terminals, and
  # subagents whose threads it held, which nothing else will report ended.
  defp work_gone(state) do
    left? =
      state.background != %{} or
        Enum.any?(Map.get(state, :subagents, %{}), fn {_, entry} -> not entry.done end)

    state = state |> finish_subagents("failed") |> end_background("failed")
    if left?, do: Orchestration.Delegation.work_ended(state.thread_id)
    state
  end

  # Ends every subagent still running, each in its own thread, cut off with its turn or
  # its app-server; ones that had already ended keep how they ended.
  defp finish_subagents(state, status) do
    subagents =
      for {thread, entry} <- Map.get(state, :subagents, %{}), into: %{} do
        if entry.done do
          {thread, entry}
        else
          sub =
            HalC2.Orchestration.NativeSubagent.finish(entry.sub, status, entry[:final],
              cut_off: true
            )

          {thread, Map.merge(entry, %{sub: sub, done: true, mcp_calls: %{}})}
        end
      end

    Map.put(state, :subagents, subagents)
  end

  # Tool calls Codex marked persistent outlive a completed turn: they leave its
  # items, so its end does not close them, and their own end finishes them later.
  defp to_persistent(state) do
    persistent = Map.get(state, :persistent, %{})
    %{state | items: Map.drop(state.items, Map.keys(persistent))}
  end

  # The model options the user picked: reasoning effort and service tier. Codex keeps
  # what `turn/start` sets for the thread's later turns, so an option an earlier turn
  # set that this one leaves unpicked is set back: the tier to none (Standard, which
  # "default" also names), the effort to the model's default. Unpicked from the start,
  # neither is named, and Codex runs on its own config.
  defp selected_options(state, turn) do
    options = Map.get(turn, :options, %{})
    tier = service_tier(turn)
    sent = Map.get(state, :sent_options, %{})

    picked =
      %{}
      |> then(
        &if is_binary(options["reasoningEffort"]),
          do: Map.put(&1, "effort", options["reasoningEffort"]),
          else: &1
      )
      |> then(
        &if is_binary(tier),
          do: Map.put(&1, "serviceTier", if(tier != "default", do: tier)),
          else: &1
      )

    reset =
      %{}
      |> then(
        &if Map.has_key?(sent, "serviceTier"), do: Map.put(&1, "serviceTier", nil), else: &1
      )
      |> then(fn reset ->
        default =
          Map.has_key?(sent, "effort") &&
            HalC2.Codex.Provider.default_option(
              Entities.instance(turn.ids),
              turn.model,
              "reasoningEffort"
            )

        if is_binary(default), do: Map.put(reset, "effort", default), else: reset
      end)

    options = Map.merge(reset, picked)
    state = Map.put(state, :sent_options, Map.merge(sent, options))

    # Every turn on a model with a Cyber Access choice names its program: Codex does not
    # take leaving it out as Standard.
    program =
      HalC2.Codex.Provider.cyber_access_program(
        Entities.instance(turn.ids),
        turn.model,
        Map.get(turn, :options, %{})["cyberAccessProgram"]
      )

    {if(program, do: Map.put(options, "cyberAccessProgram", program), else: options), state}
  end

  # The service tier the user picked for `turn`, if any.
  defp service_tier(turn) do
    options = Map.get(turn, :options, %{})
    options["serviceTier"] || if(options["fastMode"] == true, do: "fast")
  end

  defp error_code(code) when is_binary(code), do: code
  defp error_code(%{} = info) when map_size(info) > 0, do: info |> Map.keys() |> hd()
  defp error_code(_), do: nil

  # What a turn Codex gave up on for `error` failed with, as `{state, failure}`.
  defp gave_up(state, error) do
    code = error_code(error["codexErrorInfo"])

    cond do
      # A used-up ChatGPT sharing allowance arrives as a disconnect: it is a
      # usage limit with no reset of its own, not a failed turn.
      sharing_limit?(error) ->
        {Map.put(state, :sharing_limit, true), sharing_failure(error)}

      # A structured `usage_limit` failure, as Claude's: the thread reads its error class
      # and reset from it, and its queue waits (`TurnWriter.finish/3`).
      usage_limit_error?(error) ->
        snapshot = Map.get(state, :rate_limits)
        at = DateTime.utc_now()

        {state,
         %{
           "class" => "usage_limit",
           "message" => usage_limit_message(snapshot, at),
           "code" => code,
           "retryable" => nil,
           "resetAt" => usage_limit_reset(snapshot, at) || text_reset(error["message"], at, state)
         }}

      # A connection Codex could not make or keep, whether or not a server answered with a
      # status (upstream #30639).
      transport_error?(code) ->
        {state,
         %{
           "class" => "transport_error",
           "message" => error_text(error),
           "code" => code,
           "retryable" => nil
         }}

      true ->
        {state, error_text(error)}
    end
  end

  defp transport_error?(code), do: String.starts_with?(code || "", ["http", "responseStream"])

  # A usage limit by its code, or by Codex giving up after repeated 429s.
  defp usage_limit_error?(error) do
    error_code(error["codexErrorInfo"]) in ["usageLimitExceeded", "rateLimitExceeded"] or
      http_429?(error)
  end

  # Only the structured status counts: a message that merely contains the
  # characters "429" ("context exceeds 14290 tokens") is an ordinary failure,
  # and calling it a usage limit would hold the queue for a reset that never
  # comes.
  defp http_429?(error) do
    case error["codexErrorInfo"] do
      %{} = info ->
        info["httpStatusCode"] == 429 or
          Enum.any?(Map.values(info), &match?(%{"httpStatusCode" => 429}, &1))

      _ ->
        false
    end
  end

  defp sharing_limit?(error), do: HalC2.Codex.SharingLimit.code(error) != nil

  defp sharing_failure(error),
    do: error |> HalC2.Codex.SharingLimit.code() |> HalC2.Codex.SharingLimit.failure()

  # Instead of Codex's own sentence (which on a workspace blames credits for a window
  # that simply ran out): the used-up window resetting last, and what to do next.
  defp usage_limit_message(snapshot, at) do
    reset =
      case used_up_window(snapshot, at) do
        {wait, kind, _resets} -> " The #{kind} limit resets in #{wait_text(wait)}."
        nil -> ""
      end

    next =
      case (snapshot || %{})["rateLimitReachedType"] do
        type
        when type in ["workspace_owner_credits_depleted", "workspace_member_credits_depleted"] ->
          " The workspace has no credits to continue sooner: ask your workspace owner to add " <>
            "credits, or send the message again once the limit resets."

        type
        when type in [
               "workspace_owner_usage_limit_reached",
               "workspace_member_usage_limit_reached"
             ] ->
          " The workspace spend limit is reached: ask your workspace owner to raise it, or " <>
            "send the message again once the limit resets."

        _ ->
          " Send the message again once the limit resets."
      end

    "Codex usage limit reached." <> reset <> next
  end

  # When the used-up window resetting last resets (ISO), or nil when Codex did not say.
  defp usage_limit_reset(snapshot, at) do
    case used_up_window(snapshot, at) do
      {_wait, _kind, resets} -> resets
      nil -> nil
    end
  end

  # The reset Codex wrote into its failure, read in Codex's own zone: all that is left
  # when a proxy (CLIProxyAPI) strips the snapshot's (upstream #32188).
  defp text_reset(message, at, state) do
    instance = Map.get(state, :instance) || "codex"
    zone = HalC2.ProviderUsageLimits.Codex.zone(HalC2.Codex.Home.instance_env(instance))
    HalC2.ProviderUsageLimits.Codex.message_reset(message, at, zone)
  end

  # The used-up window that resets last: `{ms to wait, kind, resetsAt}`. A seat's credit
  # cap (`individual`), which a workspace may set to zero, is no window that ran out while
  # the plan has windows of its own (upstream #34243).
  defp used_up_window(snapshot, at) do
    windows = HalC2.ProviderUsageLimits.Codex.windows(snapshot || %{})
    plan = Enum.reject(windows, &(&1["id"] == "individual"))

    if(plan == [], do: windows, else: plan)
    |> Enum.flat_map(fn window ->
      with true <- window["usedPercent"] >= 100,
           {:ok, resets, _} <- DateTime.from_iso8601(window["resetsAt"] || ""),
           wait when wait > 0 <- DateTime.diff(resets, at, :millisecond),
           do: [{wait, window["kind"], window["resetsAt"]}],
           else: (_ -> [])
    end)
    |> Enum.max_by(&elem(&1, 0), fn -> nil end)
  end

  # Coarse remaining wait, as the usage rows read: `5d 5h`, `3h 20m`, `12m`.
  defp wait_text(ms) do
    total = div(ms + 59_999, 60_000)
    {days, hours, minutes} = {div(total, 1440), div(rem(total, 1440), 60), rem(total, 60)}

    cond do
      days > 0 and hours == 0 -> "#{days}d"
      days > 0 -> "#{days}d #{hours}h"
      hours == 0 -> "#{total}m"
      minutes == 0 -> "#{hours}h"
      true -> "#{hours}h #{minutes}m"
    end
  end

  defp command_status(%{"status" => "failed"}), do: "failed"
  defp command_status(%{"status" => "declined"}), do: "cancelled"
  defp command_status(_item), do: "completed"

  defp command_result(entity, item) do
    entity
    |> Map.put("output", item["aggregatedOutput"] || entity["output"] || "")
    |> then(
      &if(is_integer(item["exitCode"]), do: Map.put(&1, "exitCode", item["exitCode"]), else: &1)
    )
  end

  # --- background commands ---------------------------------------------------------

  # The completed turn's commands still running move out of its items, so the turn's
  # end does not close them.
  defp to_background(state) do
    origin_run_id = (state.turn && state.turn.ids.run) || Map.get(state, :last_run)

    background =
      for {native, process} <- state.running,
          item = state.items[native],
          into: state.background,
          do: {native, %{item: item, process: process, origin_run_id: origin_run_id}}

    %{
      state
      | background: background,
        items: Map.drop(state.items, Map.keys(state.running)),
        running: %{}
    }
  end

  defp background_done(state, native, item) do
    {%{item: %{id: item_id, node: node_id}} = entry, background} =
      Map.pop(state.background, native)

    end_item(state, item_id, node_id, command_status(item), &command_result(&1, item))
    {stopped_at, stopped} = Map.pop(Map.get(state, :stopped_commands, %{}), native)
    state = Map.put(%{state | background: background}, :stopped_commands, stopped)

    # Codex does not hear of it by itself: the thread tells it, after any running turn. Not
    # of one the user stopped, which would read as a crash to repair. The signal may have
    # reached one process of a command that went on, so it explains only an end soon after.
    if stopped_at && System.system_time(:millisecond) - stopped_at < @command_stop_ms,
      do: state,
      else: goal_wake(state, item, entry[:origin_run_id])
  end

  # Between a goal's turns there is no turn to steer a result into, and queued it would
  # wait for the whole goal: it waits for the goal's next turn instead, and is steered
  # into it as it starts (`adopt_goal_turn/2`). A run that ends first, or a runtime
  # that stops, delivers it as it would have been, after the run
  # (`release_goal_wakes/1`).
  defp goal_wake(%{turn: %{}, goal_hold: hold} = state, item, origin_run_id) when hold != nil,
    do: %{state | goal_wakes: state.goal_wakes ++ [{item, origin_run_id}]}

  defp goal_wake(state, item, origin_run_id) do
    wake(state, item, origin_run_id)
    state
  end

  # Each held result once, in the order they came in.
  defp release_goal_wakes(%{goal_wakes: []} = state), do: state

  defp release_goal_wakes(state) do
    for {item, origin_run_id} <- state.goal_wakes, do: wake(state, item, origin_run_id)
    %{state | goal_wakes: []}
  end

  # A turn telling Codex that a command it left in the background ended
  # (apps/server CodexAdapterV2.ts). It waits for the running turn to end, but a goal's
  # run ends only with the goal, so while Codex works toward one it is steered into the
  # run (upstream #33268); the engine queues it still when the run cannot take it.
  defp wake(state, item, origin_run_id) do
    code = item["exitCode"]

    HalC2.Orchestration.Wake.deliver(
      state.thread_id,
      %{
        "dispatchMode" =>
          case goal_run(state) do
            nil -> %{"type" => "queue_after_active"}
            run -> %{"type" => "steer_active", "targetRunId" => run}
          end,
        "text" => background_detail(item),
        "notification" => %{
          "source" => %{"kind" => "background_command"},
          "outcome" =>
            case code do
              0 -> "completed"
              nil -> "unknown"
              _ -> "failed"
            end,
          "summary" =>
            if(code in [nil, 0],
              do: "Background command finished",
              else: "Background command exited with code #{code}"
            ),
          "detail" => item["command"] || ""
        }
      },
      instance: state.conn_instance,
      origin_run_id:
        origin_run_id || (state.turn && state.turn.ids.run) || Map.get(state, :last_run)
    )
  end

  @doc false
  # What Codex is told: the command, cut at 200 characters, how it exited, and the
  # last 1,000 characters of its output.
  def background_detail(item) do
    command = item["command"] || ""

    command =
      if String.length(command) > 200, do: String.slice(command, 0, 200) <> "...", else: command

    exit = if is_integer(item["exitCode"]), do: " (exit #{item["exitCode"]})", else: ""
    output = String.trim_trailing(item["aggregatedOutput"] || "")

    tail =
      if String.length(output) > 1_000,
        do: "..." <> String.slice(output, -1_000, 1_000),
        else: output

    header = "Background command completed#{exit}: #{command}"
    if tail == "", do: header, else: "#{header}\n\nOutput tail:\n#{tail}"
  end

  # Stops every background command, and ends its item as `status`, cut off. One whose
  # terminal Codex keeps running stays, and `end_background/3` returns why.
  defp end_background(state, status), do: elem(end_background(state, status, :errors), 0)

  defp end_background(state, status, :errors) do
    {left, errors} =
      Enum.reduce(state.background, {%{}, []}, fn {native,
                                                   %{item: item, process: process} = entry},
                                                  {left, errors} ->
        case terminate_terminal(state, process) do
          {:error, reason} ->
            {Map.put(left, native, entry), [reason | errors]}

          :ok ->
            end_item(state, item.id, item.node, status, &Orchestration.Recovery.cut_off/1)
            {left, errors}
        end
      end)

    {%{state | background: left}, Enum.reverse(errors)}
  end

  # Codex keeps a unified exec process running when its turn is interrupted; this
  # stops it. Without the app-server there is nothing to ask (its terminals went with
  # it), and a command outside unified exec has no process to name. Codex saying it
  # did not terminate one still listed is an error (apps/server CodexAdapterV2.ts).
  defp terminate_terminal(%{conn: conn} = state, process)
       when conn != nil and process != nil do
    params = %{"threadId" => state.native_thread_id, "processId" => process}

    case Connection.call(conn, "thread/backgroundTerminals/terminate", params, 10_000) do
      {:ok, %{"terminated" => false}} ->
        still_listed(state, process, nil)

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("codex terminal #{process} not terminated: #{rpc_message(reason)}")
    end
  catch
    :exit, reason ->
      Logger.warning("codex terminal #{process} not terminated: #{inspect(reason)}")
      :ok
  end

  defp terminate_terminal(_state, _process), do: :ok

  defp still_listed(state, process, cursor) do
    params =
      %{"threadId" => state.native_thread_id}
      |> then(&if(cursor, do: Map.put(&1, "cursor", cursor), else: &1))

    case Connection.call(state.conn, "thread/backgroundTerminals/list", params, 10_000) do
      {:ok, %{"data" => terminals} = page} ->
        cond do
          Enum.any?(terminals, &(&1["processId"] == process)) ->
            {:error, "Codex background terminal #{process} remained active after termination."}

          page["nextCursor"] != nil ->
            still_listed(state, process, page["nextCursor"])

          true ->
            :ok
        end

      _ ->
        :ok
    end
  end

  defp complete_item(state, %{"type" => "agentMessage", "id" => native} = item) do
    text = item["text"] || ""
    final? = Map.get(state, :finals, %{})[native] == true

    cond do
      # A held-back final answer that repeats an earlier one, or says nothing,
      # adds nothing to the thread; a different one is shown now that it is whole.
      state.suppressed[native] ->
        state = Map.put(state, :suppressed, Map.delete(state.suppressed, native))

        if text == "" or state.final_texts[text] do
          state
        else
          state
          |> Map.put(:final_texts, Map.put(state.final_texts, text, true))
          |> ensure_item(native, :assistant)
          |> finish_item(native, "completed", fn entity ->
            Map.merge(entity, %{"text" => text, "streaming" => false})
          end)
        end

      true ->
        state =
          if final?,
            do: Map.put(state, :final_texts, Map.put(state.final_texts, text, true)),
            else: state

        finish_item(state, native, "completed", fn entity ->
          Map.merge(entity, %{"text" => item["text"] || entity["text"], "streaming" => false})
        end)
    end
  end

  # The completed plan item is authoritative over its streamed deltas.
  defp complete_item(state, %{"type" => "plan", "id" => native} = item) do
    text = if is_binary(item["text"]) and item["text"] != "", do: item["text"]
    state |> ensure_item(native, :plan) |> finish_plan(native, text)
  end

  defp complete_item(state, %{"type" => "reasoning", "id" => native}) do
    if Map.has_key?(state.items, native),
      do: finish_item(state, native, "completed", &Map.put(&1, "streaming", false)),
      else: state
  end

  defp complete_item(state, %{"type" => "commandExecution", "id" => native} = item) do
    %{state | running: Map.delete(state.running, native)}
    |> ensure_item(native, :command, %{"input" => item["command"] || "", "output" => ""})
    |> finish_item(native, command_status(item), &command_result(&1, item))
  end

  defp complete_item(state, %{"type" => "contextCompaction", "id" => native}) do
    if Map.has_key?(state.items, native),
      do: finish_item(state, native, "completed", &Map.put(&1, "title", "Context compacted")),
      else: state
  end

  # A change ends on the item it started (`notification/3`), or one written now when
  # its start was not seen.
  defp complete_item(state, %{"type" => "fileChange", "id" => native} = item) do
    fields = file_fields(item["changes"] || [])

    state =
      if fields == %{} and not Map.has_key?(state.items, native),
        do: state,
        else:
          state
          |> ensure_item(native, :file, fields)
          |> finish_item(native, command_status(item), &FileDiff.put(&1, fields))

    Map.put(
      state,
      :file_changes,
      Map.delete(Map.get(state, :file_changes, %{}), native)
    )
  end

  defp complete_item(state, %{"type" => "webSearch", "id" => native} = item) do
    fields = %{"patterns" => web_patterns(item)}

    state
    |> ensure_item(native, :web, fields)
    |> finish_item(native, "completed", &Map.merge(&1, fields))
  end

  defp complete_item(state, %{"type" => type, "id" => native} = item)
       when type in ["mcpToolCall", "dynamicToolCall"] do
    state = Map.put(state, :mcp_calls, Map.delete(Map.get(state, :mcp_calls, %{}), native))

    fields =
      item
      |> tool_fields()
      |> store_images(item, state.thread_id)

    status = if item["status"] == "failed", do: "failed", else: "completed"

    state
    |> ensure_item(native, :tool, fields)
    |> finish_item(native, status, &Map.merge(&1, fields))
    |> capture_app(native, item)
  end

  defp complete_item(state, %{"type" => type} = item) when is_map_key(@unshown, type) do
    heard = unshown_item(state.turn.ids, item)
    observe_item(state, heard["status"], heard)
    state
  end

  defp complete_item(state, _item), do: state

  # The images a tool call returned, saved with the thread that shows the call.
  defp store_images(fields, item, thread_id) do
    blocks = item["contentItems"] || get_in(item, ["result", "content"])
    HalC2.Orchestration.ToolImages.store(fields, blocks, thread_id)
  end

  defp image_started(
         %{turn: %{native_turn_id: turn_id}} = state,
         turn_id,
         %{"id" => native} = item
       ) do
    {_status, fields} = GeneratedImages.call(state, item)
    ensure_item(state, native, :image, Map.put_new(fields, "input", %{}))
  end

  defp image_started(state, _turn_id, _item), do: state

  # Plugins hear a generated image in the turn that made it; one finished after its turn
  # ended is heard by none, as the turn's other late reports are: they heard it as the
  # turn ended (`hear_unfinished_images/1`).
  defp image_completed(
         %{turn: %{native_turn_id: turn_id}} = state,
         turn_id,
         %{"id" => native} = item
       ) do
    {status, fields} = GeneratedImages.call(state, item)

    state
    |> image_started(turn_id, item)
    |> finish_item(native, status, &Map.merge(&1, fields))
  end

  # The turn ended and its call was cancelled: the image that came after all is shown.
  defp image_completed(state, turn_id, %{"id" => native} = item) do
    with %{} = ids <- GeneratedImages.awaited(state, turn_id, native),
         item_id = item_id(ids, native),
         %{"nodeId" => node_id} <-
           HalC2.StreamState.get(HalC2.Streams.state(state.thread_id), "turn-item")[item_id] do
      {status, fields} = GeneratedImages.call(state, item)
      end_item(state, item_id, node_id, status, &Map.merge(&1, fields))
    else
      _ -> state
    end
  end

  # Codex's turn ends, its run with it or not (a goal's goes on): its images join its
  # reply.
  defp end_images(state, status, stream),
    do: state |> hear_unfinished_images() |> GeneratedImages.turn_ended(status, stream)

  # The images the turn ends still generating: plugins hear each as the turn's, still
  # `inProgress`, before the turn ends, for it used Codex's image tool whether or not
  # the image ever arrives.
  defp hear_unfinished_images(state) do
    for native <- GeneratedImages.generating(state) do
      heard = %{"id" => item_id(state.turn.ids, native), "toolName" => "image_generation"}
      observe_item(state, "inProgress", heard)
    end

    state
  end

  # An item of `@unshown` as plugins hear it, under the id its turn item would have.
  defp unshown_item(ids, %{"type" => type, "id" => native} = item) do
    {item_type, tool} = @unshown[type]

    %{
      "id" => "turn-item:#{Entities.driver(ids)}:#{native}",
      "type" => item_type,
      "toolName" => tool,
      "status" => if(item["status"] == "failed", do: "failed", else: "completed")
    }
  end

  # The goal's use (a `/goal` command, or the agent setting or updating it), as plugins
  # that hear turns hear it: no thread shows it as a call.
  defp goal_item(run),
    do: %{
      "id" => "turn-item:codex:goal:#{run}",
      "type" => "goal",
      "toolName" => "update_goal",
      "status" => "completed"
    }

  # The MCP app a tool item names is read from its server off the runtime: a slow
  # server must not hold a Stop, an approval or the turn's streamed text behind
  # it. The app lands on the finished item when the read returns.
  defp capture_app(state, native, item) do
    if HalC2.Codex.McpApps.resource_uri(item) do
      %{conn: conn, native_thread_id: native_thread, thread_id: thread_id} = state
      item_id = state.items[native].id

      Task.start(fn ->
        HalC2.Codex.McpApps.attach(conn, native_thread, thread_id, item_id, item)
      end)
    end

    state
  end

  # A change's fields: every file it touches is listed on the item (a rename under its
  # new path, with where it came from), not only the first, and `diffStr` carries every
  # file's diff, as the clients render that one string, counted when it reads as a patch.
  # None for a change with no files.
  defp file_fields([]), do: %{}

  defp file_fields(changes) do
    details =
      for change <- changes do
        kind = change["kind"] || %{}
        move = if kind["type"] == "update", do: kind["move_path"]

        %{"operation" => kind["type"] || "update", "path" => move || change["path"] || "file"}
        |> then(&if(move, do: Map.put(&1, "oldPath", change["path"]), else: &1))
      end

    diff =
      changes
      |> Enum.zip(details)
      |> Enum.map(fn {change, detail} -> file_diff(change, detail) end)
      |> Enum.join()

    fields = %{"fileName" => hd(details)["path"], "diffStr" => diff, "changes" => details}

    case FileDiff.patch(diff, nil) do
      {_diff, added, removed} ->
        Map.merge(fields, %{"additions" => added, "deletions" => removed})

      nil ->
        fields
    end
  end

  # Codex sends each change's `diff` without file headers: bare `@@` hunks for
  # an update, the file's content for an add or delete. The clients split a
  # multi-file diff on its `diff --git` lines and read each file's paths from
  # `---`/`+++`, so every change gets those headers (`/dev/null` for the side
  # an add or delete has none of) and its content becomes a `+`/`-` hunk.
  defp file_diff(change, detail) do
    raw = if is_binary(change["diff"]), do: change["diff"], else: ""
    # Quoted as git quotes one, so that no path can start a header of its own.
    new_path = GitHub.quote_path("b/" <> detail["path"])
    old_path = GitHub.quote_path("a/" <> (detail["oldPath"] || detail["path"]))

    body =
      case detail["operation"] do
        "add" -> content_hunk(raw, "+")
        "delete" -> content_hunk(raw, "-")
        _ -> raw
      end

    if String.trim(body) == "" do
      ""
    else
      """
      diff --git #{old_path} #{new_path}
      --- #{if detail["operation"] == "add", do: "/dev/null", else: old_path}
      +++ #{if detail["operation"] == "delete", do: "/dev/null", else: new_path}
      """ <> if(String.ends_with?(body, "\n"), do: body, else: body <> "\n")
    end
  end

  # An add's or delete's content as one hunk; a change already sent as hunks
  # keeps them.
  defp content_hunk(raw, sign) do
    lines =
      case String.replace_suffix(raw, "\n", "") do
        "" -> []
        text -> String.split(text, "\n")
      end

    cond do
      raw |> String.trim_leading() |> String.starts_with?("@@") -> raw
      lines == [] -> ""
      sign == "+" -> "@@ -0,0 +1,#{length(lines)} @@\n" <> prefix_lines(lines, sign)
      true -> "@@ -1,#{length(lines)} +0,0 @@\n" <> prefix_lines(lines, sign)
    end
  end

  defp prefix_lines(lines, sign),
    do: Enum.map_join(lines, "", &(sign <> &1 <> "\n"))

  # What a sandboxed review spends counts against its budget (#1412): each native
  # thread's running total, under that thread, so the main thread's and each
  # subagent's add up. It counts whichever turn Codex tells it in, also once its
  # turn ended, so nothing a notification is dropped for below hides it. An
  # AgentSandbox review's lease outlives the turn too (a finished turn can leave its
  # subagents running), so its count goes by the lease alone: `ReviewSandbox.spent/3`
  # does nothing for a thread without one.
  defp spent(state, params) do
    with %{"total" => %{"totalTokens" => total}} when is_integer(total) <-
           params["tokenUsage"] do
      key = params["threadId"] || "main"

      if Map.get(state, :sandboxed) || match?(%{sandbox: true}, state.turn),
        do: HalC2.OpenShell.Review.spent(state.thread_id, key, total)

      HalC2.ReviewSandbox.spent(state.thread_id, key, total)
    else
      _ -> :ok
    end
  end

  defp spawned(state, %{"tool" => "spawnAgent", "id" => id} = item) do
    model = spawn_model(item)
    known = Map.get(state, :subagents, %{})

    subagents =
      for thread <- spawn_receivers(item), not is_map_key(known, thread), into: known do
        sub =
          HalC2.Orchestration.NativeSubagent.start(state.turn.ids, "#{id}:#{thread}", %{
            "id" => thread,
            "prompt" => item["prompt"] || "",
            "title" => nil,
            "model" => model,
            # Codex names each subagent's own effort; none named is none, not the parent's.
            "reasoningEffort" =>
              if(item["reasoningEffort"] in [nil, ""], do: nil, else: item["reasoningEffort"])
          })

        {thread,
         %{
           sub: sub,
           done: false,
           origin_run_id: state.turn.ids.run,
           mcp_calls: %{},
           model_unknown: model == nil
         }}
      end

    Map.put(state, :subagents, subagents)
  end

  defp spawned(state, _item), do: Map.put_new(state, :subagents, %{})

  defp spawn_model(item), do: if(item["model"] in [nil, ""], do: nil, else: item["model"])
  defp spawn_receivers(item), do: Enum.filter(item["receiverThreadIds"] || [], &is_binary/1)

  # Codex can start a subagent before it says which model runs it: the spawn's later
  # report names it, also once the turn that spawned it ended. A report without one leaves
  # what is known. An entry of an MC from before `model_unknown` does not say, and its
  # record is asked (`name_model/2`).
  defp named_models(state, %{"tool" => "spawnAgent"} = item) do
    model = spawn_model(item)
    known = Map.get(state, :subagents, %{})

    named =
      for thread <- spawn_receivers(item),
          model != nil,
          %{} = entry <- [known[thread]],
          Map.get(entry, :model_unknown, true),
          into: known do
        HalC2.Orchestration.NativeSubagent.name_model(entry.sub, model)
        {thread, Map.put(entry, :model_unknown, false)}
      end

    Map.put(state, :subagents, named)
  end

  defp named_models(state, _item), do: state

  @agent_status %{
    "pendingInit" => "pending",
    "running" => "running",
    "interrupted" => "interrupted",
    "completed" => "completed",
    "errored" => "failed",
    "shutdown" => "cancelled",
    "notFound" => "failed"
  }

  # Where each agent of a collab tool call stands; one that ended ends its subagent
  # with what it said last, and a late older report does not reopen it.
  defp subagent_states(state, item) do
    {subagents, finished, ended} =
      for {thread, agent} <- item["agentsStates"] || %{}, reduce: {state.subagents, [], false} do
        {subagents, finished, ended} ->
          with %{done: false, sub: sub} = entry <- subagents[thread],
               status when is_binary(status) <- @agent_status[agent["status"]] do
            if status in ["pending", "running"] do
              sub = HalC2.Orchestration.NativeSubagent.show(sub, status)
              {Map.put(subagents, thread, %{entry | sub: sub}), finished, ended}
            else
              sub =
                HalC2.Orchestration.NativeSubagent.finish(
                  sub,
                  status,
                  agent["message"] || entry[:final]
                )

              finished =
                if status == "completed",
                  do: [
                    {agent["message"] || entry[:final], subagent_origin_run_id(entry)} | finished
                  ],
                  else: finished

              ended_entry =
                entry
                |> Map.merge(%{sub: sub, done: true, mcp_calls: %{}})

              {Map.put(subagents, thread, ended_entry), finished, true}
            end
          else
            _ -> {subagents, finished, ended}
          end
      end

    state = %{state | subagents: subagents}
    if ended, do: settle_finished_subagents(state, finished), else: state
  end

  # A subagent that ended between turns was work this thread left running: unless it
  # wakes the thread, a run of which reports its own end, it may have been the last
  # thing a delegated task of this thread waited on (hal-c2#2988), as Grok's
  # background work is (`HalC2.Acp.ThreadRuntime`).
  defp settle_finished_subagents(%{turn: nil} = state, finished) do
    if finished != [] and wakes?(state) do
      wake_finished_subagents(state, finished)
    else
      Orchestration.Delegation.work_ended(state.thread_id)
      state
    end
  end

  defp settle_finished_subagents(state, _finished), do: state

  # What a running subagent does now, on its row: the command or tool it started last.
  defp shows_command(%{done: false} = entry, text) when is_binary(text) and text != "",
    do: %{entry | sub: HalC2.Orchestration.NativeSubagent.progress(entry.sub, text)}

  defp shows_command(entry, _text), do: entry

  # A tool call Codex started, as `claim_mcp_call/3` matches requests to it.
  defp mcp_call(item),
    do: %{
      tool: item["tool"],
      arguments: item["arguments"],
      seq: System.unique_integer([:monotonic])
    }

  defp subagent_origin_run_id(entry) do
    get_in(entry, [:sub, :run]) || entry[:origin_run_id]
  end

  # With no started call left to claim (`claim_mcp_call/3`), the runs the request may
  # be for, from the calls running now.
  defp mcp_origin_guess(state, tool_name, arguments) do
    active_subagents =
      state
      |> Map.get(:subagents, %{})
      |> Map.values()
      |> Enum.reject(& &1[:done])

    resolve_subagent_mcp_origin(
      active_subagents,
      state.turn,
      Map.get(state, :mcp_calls, %{}),
      tool_name,
      arguments
    )
  end

  # Codex names no call in its MCP requests, so a request is matched to a tool call
  # Codex said it started with the same tool and arguments, of the parent's turn or a
  # running subagent, that no request has claimed yet. When every such call is of one
  # run, the request is that run's. When they are of different runs, the request could
  # be any of theirs, since requests need not arrive in the order the calls started:
  # it is `{:ambiguous, runs}` (in start order), and the page tools then take it for
  # a run that is not a flow's, as missing a person's write would lose it silently,
  # while a flow hearing its own write once is bounded by its trigger rules.
  #
  # Either way the earliest started call is marked claimed, so each call answers one
  # request. That keeps the next request exact when requests do come in start order,
  # the usual case: the call left is the one it made. An ambiguity holds for its whole
  # group, though: the request may have been the one a later call made, so the calls
  # still waiting with it keep its runs (`:ambiguous`) and the requests that take them
  # are ambiguous too. Calls started after it are not of its group.
  defp claim_mcp_call(_state, tool_name, _arguments) when not is_binary(tool_name), do: nil

  defp claim_mcp_call(state, tool_name, arguments) do
    parent_run = get_in(state, [:turn, :ids, :run])

    parent =
      for {native, call} <- Map.get(state, :mcp_calls, %{}),
          is_binary(parent_run),
          do: {call, parent_run, [:mcp_calls, native]}

    subagents =
      for {key, entry} <- Map.get(state, :subagents, %{}),
          not entry[:done],
          origin <- [subagent_origin_run_id(entry)],
          is_binary(origin),
          {native, call} <- Map.get(entry, :mcp_calls, %{}),
          do: {call, origin, [:subagents, key, :mcp_calls, native]}

    (parent ++ subagents)
    |> Enum.filter(fn {call, _origin, _path} ->
      call[:tool] == tool_name and call[:arguments] == arguments and call[:claimed] != true
    end)
    |> Enum.sort_by(fn {call, _origin, _path} -> call[:seq] || 0 end)
    |> case do
      [] ->
        nil

      [{call, origin, path} | rest] = matching ->
        origins = Enum.uniq(Map.get(call, :ambiguous, []) ++ Enum.map(matching, &elem(&1, 1)))
        state = put_in(state, mcp_call_path(path), Map.put(call, :claimed, true))

        case origins do
          [^origin] ->
            {{:ok, origin}, state}

          origins ->
            {{:ambiguous, origins},
             Enum.reduce(rest, state, fn {_call, _origin, path}, state ->
               update_in(state, mcp_call_path(path), fn call ->
                 Map.update(call, :ambiguous, origins, &Enum.uniq(&1 ++ origins))
               end)
             end)}
        end
    end
  end

  defp mcp_call_path(path), do: Enum.map(path, &Access.key(&1))

  defp resolve_subagent_mcp_origin(
         active_subagents,
         turn,
         parent_mcp_calls,
         tool_name,
         arguments
       ) do
    case find_subagent_mcp_origin(active_subagents, tool_name, arguments, true) do
      :none when turn == nil ->
        case find_subagent_mcp_origin(active_subagents, tool_name, arguments, false) do
          :none -> active_subagent_candidates(active_subagents)
          matched -> matched
        end

      :none ->
        :none

      matched ->
        maybe_include_parent_origin(matched, turn, parent_mcp_calls, tool_name, arguments)
    end
  end

  defp maybe_include_parent_origin(matched, nil, _parent_mcp_calls, _tool_name, _arguments),
    do: matched

  defp maybe_include_parent_origin(matched, turn, parent_mcp_calls, tool_name, arguments) do
    parent_run = get_in(turn, [:ids, :run])

    if is_binary(parent_run) and
         subagent_has_mcp_call?(%{mcp_calls: parent_mcp_calls}, tool_name, arguments, true) do
      origins =
        case matched do
          {:ok, origin} -> [origin]
          {:candidates, list} -> list
        end

      case Enum.uniq([parent_run | origins]) do
        [single] -> {:ok, single}
        many -> {:candidates, many}
      end
    else
      matched
    end
  end

  defp active_subagent_candidates(active_subagents) do
    origins =
      active_subagents
      |> Enum.map(&subagent_origin_run_id/1)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    if origins == [], do: :none, else: {:candidates, origins}
  end

  defp find_subagent_mcp_origin(_subagents, tool_name, _arguments, _match_args?)
       when not is_binary(tool_name),
       do: :none

  defp find_subagent_mcp_origin(subagents, tool_name, arguments, match_args?) do
    origins =
      subagents
      |> Enum.filter(&subagent_has_mcp_call?(&1, tool_name, arguments, match_args?))
      |> Enum.map(&subagent_origin_run_id/1)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    case origins do
      [] -> :none
      [origin] -> {:ok, origin}
      many -> {:candidates, many}
    end
  end

  defp subagent_has_mcp_call?(entry, tool_name, arguments, match_args?) do
    entry
    |> Map.get(:mcp_calls, %{})
    |> Map.values()
    |> Enum.any?(fn call ->
      call[:tool] == tool_name and (not match_args? or call[:arguments] == arguments)
    end)
  end

  # A subagent finishing after its parent's turn completed wakes the parent
  # with its result, as a finished background command does: the result would
  # otherwise sit unseen. Not after a stop or a failure, not while a turn is
  # already running (the result is that turn's), and not into a thread that is
  # itself a subagent (its own parent is told through its states).
  defp wake_finished_subagents(state, finished) do
    for {result, origin_run_id} <- finished do
      text =
        if result in [nil, ""],
          do: "A subagent finished.",
          else: "A subagent finished. Its result:\n\n#{result}"

      HalC2.Orchestration.Wake.deliver(state.thread_id, %{"text" => text},
        instance: state.conn_instance,
        origin_run_id: origin_run_id || Map.get(state, :last_run)
      )
    end

    state
  end

  defp wakes?(state),
    do:
      Map.get(state, :last_turn_status) == "completed" and not Map.get(state, :stopped) and
        not subagent_thread?(state)

  defp subagent_thread?(state) do
    thread =
      state.thread_id
      |> HalC2.Streams.state()
      |> HalC2.StreamState.get("thread")
      |> Map.get(state.thread_id, %{})

    get_in(thread, ["lineage", "relationshipToParent"]) == "subagent"
  end

  # What a web search looked for.
  defp web_patterns(item) do
    action = item["action"] || %{}

    candidates =
      case action["type"] do
        "search" -> (action["queries"] || []) ++ [action["query"], item["query"]]
        "openPage" -> [action["url"], item["query"]]
        "findInPage" -> [action["pattern"], action["url"], item["query"]]
        _ -> [item["query"]]
      end

    candidates
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
  end

  # An MCP or dynamic tool call's name, arguments, and result.
  defp tool_fields(%{"type" => "mcpToolCall"} = item) do
    result = item["result"] || %{}
    output = result["structuredContent"] || result["content"]

    output =
      case item["error"] do
        %{"message" => message} when output == nil -> %{"error" => message}
        %{"message" => message} -> %{"error" => message, "result" => output}
        _ -> output
      end

    # One name for HAL-C2's tools whichever of its two servers has them, the one clients
    # know them by.
    server = if item["server"] == @direct_server, do: "hal-c2", else: item["server"]

    tool_fields("#{server}.#{item["tool"]}", item["arguments"], output)
    |> Map.merge(HalC2.Codex.ToolPresentation.fields(item))
  end

  defp tool_fields(item) do
    name = Enum.filter([item["namespace"], item["tool"]], &(is_binary(&1) and &1 != ""))

    output =
      cond do
        item["contentItems"] != nil -> item["contentItems"]
        item["success"] == false -> %{"success" => false}
        true -> nil
      end

    tool_fields(Enum.join(name, "."), item["arguments"], output)
  end

  defp tool_fields(name, input, nil), do: %{"toolName" => name, "input" => input}

  defp tool_fields(name, input, output),
    do: %{"toolName" => name, "input" => input, "output" => output}
end
