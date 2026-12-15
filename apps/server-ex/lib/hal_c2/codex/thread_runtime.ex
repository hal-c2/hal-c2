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

  alias HalC2.Codex.{GeneratedImages, Goals}
  alias HalC2.Orchestration
  alias HalC2.Orchestration.{AppliedModel, Entities, TurnWatch, Unrecorded}
  alias HalC2.JsonRpc.Connection
  alias HalC2.Subprocess.Durable

  @state_version 3

  # The steer's two budgets, one source so their ordering cannot drift: the
  # handler's nested `turn/steer` call (`steer_call_timeout/0`, passed
  # explicitly rather than left to `Connection.call`'s default) and the outer
  # steer call's default above it. See `steer_call/3`.
  @steer_call_timeout_ms 30_000
  @steer_timeout_ms @steer_call_timeout_ms + 5_000
  # The largest message Codex may send; a larger one ends the session (upstream #19733).
  @max_message 134_217_728

  # runtimeMode -> {approvalPolicy, approvalsReviewer, sandboxPolicy type}. Auto lets Codex's own reviewer answer what it would ask the user.
  @runtime_policies %{
    "approval-required" => {"untrusted", "user", "readOnly"},
    "auto-accept-edits" => {"on-request", "user", "workspaceWrite"},
    "auto" => {"on-request", "auto_review", "workspaceWrite"},
    "full-access" => {"never", "user", "dangerFullAccess"}
  }

  def driver, do: "codex"

  @spec start_turn(String.t(), map) :: :ok
  def start_turn(thread_id, turn),
    do: thread_id |> ensure() |> GenServer.call({:start_turn, turn}, 60_000)

  @queued_stop "Codex did not start the queued turn within 10 seconds; Stop could not be delivered."
  @leftover_running "The previous turn is still running. Wait for it to finish."

  @doc """
  The user's Force stop of the thread's turn (`run.force-stop`): the thread's own
  app-server is killed, with the commands it ran, without waiting on Codex, and the
  turn ends as interrupted. The runtime goes with it, so the next message starts a
  fresh session that resumes the conversation. `:ok`, or `:gone` when the thread has no
  runtime.
  """
  @spec force_stop(String.t()) :: :ok | :gone
  def force_stop(thread_id) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] -> Orchestration.session_call(fn -> GenServer.call(pid, :force_stop) end, :gone)
      _ -> :gone
    end
  end

  @spec interrupt(String.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def interrupt(thread_id, run_id) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] ->
        # A turn Codex has not started yet keeps this call queued in the runtime
        # behind its start: it is delivered as soon as the turn starts, and a turn
        # that never starts fails the stop rather than holding it forever. The
        # queued call carries an id the runtime checks, so a timed-out stop is
        # not delivered late after all.
        id = System.unique_integer([:positive])
        budget = Application.get_env(:hal_c2, :codex_interrupt_timeout_ms, 10_000)

        try do
          GenServer.call(pid, {:interrupt, run_id, id}, budget)
        catch
          :exit, {:timeout, _} ->
            now = System.monotonic_time(:millisecond)

            cancelled =
              :persistent_term.get({__MODULE__, :cancelled_stops}, %{})
              |> Enum.filter(fn {_id, at} -> is_integer(at) and now - at < 60_000 end)
              |> Map.new()
              |> Map.put(id, now)

            :persistent_term.put({__MODULE__, :cancelled_stops}, cancelled)
            {:error, @queued_stop}

          :exit, _ ->
            {:error, "no active Codex turn in this thread"}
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
  Answers a prompt: an approval's `%{"decision" => ProviderApprovalDecision}`,
  questions' `%{"answers" => answers}`, or `%{"dismissed" => true}`.
  """
  @spec respond(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def respond(thread_id, request_id, response) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] -> HalC2.RuntimeRespond.call(pid, request_id, response)
      [] -> {:error, "no pending request"}
    end
  end

  @doc """
  HAL-C2 is about to stop the command `item` (Codex's `CODEX_TOOL_CALL_ID`) the thread
  left running: its end is then not a crash to wake Codex about. Call it before the
  signal, so the mark is in place when Codex reports the command's end.
  """
  @spec stopping(String.t(), String.t()) :: :ok
  def stopping(thread_id, item) do
    case Registry.lookup(HalC2.Codex.Registry, thread_id) do
      [{pid, _}] ->
        Orchestration.session_call(fn -> GenServer.call(pid, {:stopping, item}, 5_000) end, :ok)

      [] ->
        :ok
    end
  catch
    :exit, _ -> :ok
  end

  @doc "Drops the last `drop` turns of the thread's Codex conversation (`thread/rollback`)."
  @spec rollback(String.t(), map) :: {:ok, map} | {:error, String.t()}
  def rollback(thread_id, plan),
    do: thread_id |> ensure() |> GenServer.call({:rollback, plan}, 60_000)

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

  def start_link(thread_id),
    do:
      GenServer.start_link(__MODULE__, thread_id,
        name: {:via, Registry, {HalC2.Codex.Registry, thread_id}}
      )

  defp ensure(thread_id) do
    # Under its provider plugin, so a crash there stays with this provider.
    case DynamicSupervisor.start_child(HalC2.Plugins.sessions("codex"), {__MODULE__, thread_id}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @doc "Goes on with the program an earlier MC left running (`HalC2.Subprocess.Durable`)."
  def adopt(thread_id, survivor),
    do: GenServer.call(ensure(thread_id), {:adopt, survivor}, 30_000)

  # --- server ------------------------------------------------------------------

  @impl true
  def init(thread_id) do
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
       # Which Codex the app-server was started from (`HalC2.Codex.Installation.fingerprint/1`).
       conn_binary: nil,
       # The ChatGPT account HAL-C2 had signed the instance in to when the app-server
       # started (`HalC2.Codex.ChatGpt.account/1`), nil when it signs in none.
       conn_account: nil,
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
       turn: nil,
       # The instance the latest turn runs as: a turn's quota belongs to it.
       instance: nil,
       items: %{},
       buffer: %{},
       flush_timer: nil,
       failure: nil,
       # Open approval prompts: request id -> the app-server request to answer.
       requests: %{},
       # The turn's commands still running: native item id -> Codex's process id (nil
       # outside unified exec).
       running: %{},
       # Commands an earlier turn left running in the background: native item id ->
       # `%{item: turn item, process: process id | nil}`.
       background: %{},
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
       # A turn Codex did not end when asked to stop (`{:interrupt_deadline, _}`), so may
       # still be running: `%{turn:, thread:, provider_turn:}`, and `hold:` while the next
       # turn waits for it to end (`stop_leftover/1`). The next turn stops it first.
       leftover: nil,
       # A usage-limit failure whose reset Codex had not named when the turn
       # stopped: `%{item: failure item id}` while its reset is still unknown.
       usage_failure: nil,
       # Codex's goal for the native thread (`HalC2.Codex.Goals.from_codex/1`), the
       # provider thread it is shown on, the follow-up turn a goal's run waits for
       # (`hold_for_goal/1`), and whether a turn Codex starts for the goal now is
       # stopped (its run ended or was stopped while the goal was active), and
       # whether the goal was paused to wait for a delegated task's wake, which the
       # next turn resumes (`wait_for_wake/1`).
       goal: nil,
       goal_thread: nil,
       goal_hold: nil,
       goal_stop: false,
       goal_wake: false,
       # An overloaded turn being retried (`overloaded/2`): `%{attempt:, delay:, item:}`,
       # and `hold:` while the retry waits; `error_code` is the code of Codex's last
       # error of the turn.
       overload: nil,
       error_code: nil,
       # A retry Codex announced, failed if Codex says nothing more (`retry_stall/3`).
       retry_stall: nil,
       # Images Codex generates, per native turn, until they join its reply
       # (`HalC2.Codex.GeneratedImages`); kept past the turn for late ones.
       images: %{}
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
             stderr_tail: true,
             max_line: @max_message
           ),
         {:ok, restored} <- code_change(nil, snapshot.state, nil) do
      # A stop that was out when the MC went keeps its deadline, and settles the turn
      # at it: no one is there to be offered Force stop for it.
      if restored.interrupting do
        deadline = Application.get_env(:hal_c2, :codex_interrupt_deadline_ms, 10_000)

        Process.send_after(
          self(),
          {:interrupt_deadline, restored.interrupting, :restored},
          deadline
        )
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

      # An overloaded turn waiting to be retried waits again.
      with %{overload: %{hold: hold, delay: delay}} when hold != nil <- restored,
           do: arm_overload_retry(hold, delay)

      # As a goal's run waiting on Codex's next turn does its grace.
      if restored.goal_hold,
        do: Process.send_after(self(), {:goal_grace, restored.goal_hold}, goal_grace_ms())

      {:reply, :ok, Durable.restored(restored, :conn, conn, snapshot)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:start_turn, turn}, _from, state) do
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

    state = %{
      state
      | turn: turn,
        instance: resolved_instance(instance),
        items: %{},
        failure: nil,
        running: %{},
        last_run: turn[:ids][:run]
    }

    # The threads this turn's subagents run in (`spawnAgent`): native thread id ->
    # `%{sub: NativeSubagent handle, done: bool}`.
    state =
      Map.merge(state, %{
        # Subagents an earlier turn left running carry on in their own threads:
        # their reports still land, and a later finish can still wake this one.
        # Ended ones stay too, so a late report of one does not start it again.
        subagents: Map.get(state, :subagents, %{}),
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
        goal_hold: nil,
        goal_stop: false,
        overload: nil,
        error_code: nil,
        retry_stall: nil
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
    archive_delivered_child(state)
    {:stop, {:shutdown, :released}, :ok, state}
  end

  def handle_call(:release, _from, state), do: {:reply, :busy, state}

  # `force_stop/1`: the app-server is killed first, so nothing Codex sends after counts,
  # then what it ran ends as interrupted, as when it exits, and the runtime leaves.
  def handle_call(:force_stop, _from, state) do
    Registry.unregister(HalC2.Codex.Registry, state.thread_id)

    if state.conn do
      Process.unlink(state.conn)
      Connection.kill(state.conn)
    end

    state = %{state | conn: nil, native_thread_id: nil} |> leftover_ended("interrupted")

    state =
      if state.turn,
        do: end_turn(state, "interrupted", nil, :ended),
        else: finish_subagents(state, "interrupted")

    state = end_background(state, "interrupted")
    {:stop, {:shutdown, :released}, :ok, GeneratedImages.forget(state)}
  end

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
      :persistent_term.put({__MODULE__, :cancelled_stops}, Map.delete(cancelled, id))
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

  # An overloaded turn waiting to be retried (`overloaded/2`) stops at once: no retry starts.
  def handle_call(:interrupt, _from, %{turn: %{}, overload: %{hold: hold}} = state)
      when hold != nil do
    state = %{state | overload: nil, stopped: true}
    {:reply, :ok, end_turn(state, "interrupted", nil)}
  end

  # A turn held for a left-over one to end (`stop_leftover/1`) has not started: it ends.
  def handle_call(:interrupt, _from, %{turn: %{}, leftover: %{hold: _} = leftover} = state) do
    finish(state, "interrupted", nil)
    {:reply, :ok, %{state | turn: nil, leftover: Map.delete(leftover, :hold)}}
  end

  def handle_call(:interrupt, _from, %{turn: %{native_turn_id: turn_id}} = state)
      when is_binary(turn_id) do
    # Stopping a goal's turn pauses the goal first: Codex would start the next one.
    state = pause_goal(state)

    Connection.call(state.conn, "turn/interrupt", %{
      "threadId" => state.native_thread_id,
      "turnId" => turn_id
    })

    # The turn's subagents stop with it, each on its own native thread.
    for {thread, entry} <- Map.get(state, :subagents, %{}),
        not entry.done and entry[:turn_id] != nil do
      Connection.call(state.conn, "turn/interrupt", %{
        "threadId" => thread,
        "turnId" => entry.turn_id
      })
    end

    # A turn Codex does not end within the deadline is settled as interrupted
    # here; what it sends for the turn afterwards is not the thread's.
    deadline = Application.get_env(:hal_c2, :codex_interrupt_deadline_ms, 10_000)
    Process.send_after(self(), {:interrupt_deadline, turn_id}, deadline)
    {:reply, :ok, %{state | interrupting: turn_id, stopped: true}}
  end

  def handle_call({:stopping, native}, _from, state) when is_map_key(state.background, native),
    do: {:reply, :ok, put_in(state.background[native][:stopped], true)}

  def handle_call({:stopping, _native}, _from, state), do: {:reply, :ok, state}

  # Between turns, stopping the thread stops the commands it left running.
  def handle_call(:interrupt, _from, %{turn: nil} = state) when state.background != %{} do
    case end_background(state, "interrupted", :errors) do
      {state, []} -> {:reply, :ok, state}
      {state, [reason | _]} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:interrupt, _from, state), do: {:reply, {:error, "no running turn"}, state}

  # A steer while an overloaded turn waits to be retried goes with the retry.
  def handle_call(
        {:steer, run_id, message},
        _from,
        %{turn: %{ids: %{run: run_id}, native_turn_id: nil}, overload: %{hold: hold} = overload} =
          state
      )
      when hold != nil do
    overload = Map.update(overload, :steers, [message], &(&1 ++ [message]))
    {:reply, :ok, %{state | overload: overload}}
  end

  # Codex refuses the steer if its turn has moved on, so a late steer fails cleanly.
  def handle_call(
        {:steer, run_id, message},
        _from,
        %{turn: %{ids: %{run: run_id}, native_turn_id: turn_id}} = state
      ) do
    params = %{
      "threadId" => state.native_thread_id,
      "expectedTurnId" => turn_id,
      "input" => codex_input(message)
    }

    case Connection.call(state.conn, "turn/steer", params, steer_call_timeout()) do
      {:ok, _} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, rpc_message(reason)}, state}
    end
  end

  def handle_call({:rollback, _plan}, _from, %{turn: turn} = state) when turn != nil,
    do: {:reply, {:error, "Interrupt the current turn before rewinding."}, state}

  def handle_call({:rollback, plan}, _from, state) do
    state = end_background(state, "interrupted")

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
         state = Map.delete(state, :fresh_start),
         {:ok, %{"thread" => %{"id" => id}}} <- rewind(state, plan) do
      {:reply, {:ok, %{"nativeThreadRef" => Entities.provider_ref(id)}},
       %{state | native_thread_id: id}}
    else
      {:error, reason, state} -> {:reply, {:error, rpc_message(reason)}, state}
      {:error, reason} -> {:reply, {:error, rpc_message(reason)}, state}
    end
  end

  # The live connection and native thread an MCP app's requests go through.
  def handle_call(:mcp_session, _from, state),
    do: {:reply, {state.conn, state.native_thread_id, state.conn_instance}, state}

  # Codex unloads a thread it has had idle a while, and an MCP app's request on it
  # then fails "thread not found" until it is opened again (Upstream #29498).
  def handle_call(:mcp_resume, _from, %{conn: conn, native_thread_id: native} = state)
      when conn != nil and is_binary(native) do
    params =
      Map.merge(Map.get(state, :resume_params) || %{}, %{
        "threadId" => native,
        "excludeTurns" => true
      })

    case Connection.call(conn, "thread/resume", params) do
      {:ok, _} -> {:reply, :ok, state}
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
           {:ok, %{"threadId" => id}} <- Connection.call(conn, "feedback/upload", params) do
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
        answers = if response["dismissed"], do: %{}, else: response["answers"] || %{}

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
        answer = HalC2.Codex.Elicitation.response(params, decision)
        Connection.respond(state.conn, rpc_id, {:ok, answer})
        state = resolve_request(%{state | requests: requests}, request_id, decision)
        {:reply, :ok, state}

      {{:legacy, rpc_id}, requests} ->
        decision = response["decision"] || "decline"

        legacy =
          case decision do
            "accept" -> "approved"
            "acceptForSession" -> "approved_for_session"
            "acceptAlways" -> "approved_for_session"
            "cancel" -> "abort"
            _ -> "denied"
          end

        Connection.respond(state.conn, rpc_id, {:ok, %{"decision" => legacy}})
        state = resolve_request(%{state | requests: requests}, request_id, decision)
        {:reply, :ok, state}

      {rpc_id, requests} ->
        decision = response["decision"] || "decline"
        # Codex has no "always"; the closest is for the rest of the session.
        codex_decision = if decision == "acceptAlways", do: "acceptForSession", else: decision
        Connection.respond(state.conn, rpc_id, {:ok, %{"decision" => codex_decision}})
        state = resolve_request(%{state | requests: requests}, request_id, decision)
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:json_rpc, _conn, {:checkpoint, checkpoint}}, state),
    do: {:noreply, Durable.checkpoint(checkpoint, __MODULE__, state, &flush(&1, :timer))}

  def handle_info(:durable_save, state),
    do: {:noreply, Durable.save_due(state, &flush(&1, :timer))}

  # What an app-server stopped for another instance's (`connect/2`) had already sent
  # belongs to no turn of this one.
  @impl true
  def handle_info({:json_rpc, conn, _message}, %{conn: current} = state) when conn != current,
    do: {:noreply, state}

  # A retry Codex announced and went silent after (`retry_stall/3`) fails its turn.
  def handle_info({:retry_stall, token}, %{turn: %{}, retry_stall: %{token: token}} = state),
    do: {:noreply, stalled_retry(state)}

  def handle_info({:retry_stall, _token}, state), do: {:noreply, state}

  # Codex traffic, handled by `codex_message/2`. A failure handling a request answers
  # Codex with an error and the session goes on; a failure handling anything else ends
  # the session with that error, so the turn and every request waiting on Codex fail
  # instead of waiting on a runtime that stopped reading.
  def handle_info({:json_rpc, conn, message} = traffic, %{conn: conn} = state) do
    codex_message(traffic, state)
  catch
    kind, reason -> {:noreply, codex_failed(message, kind, reason, __STACKTRACE__, state)}
  end

  def handle_info({:EXIT, conn, reason}, %{conn: conn} = state) do
    state = %{state | conn: nil}

    # A turn left running went with the app-server.
    state =
      if HalC2.Orchestration.Recovery.stopping?(),
        do: state,
        else: leftover_ended(state, "interrupted")

    # A connection that could no longer write to the app-server says why.
    message =
      case reason do
        {:shutdown, {kind, %{"message" => message}}} when kind in [:write_failed, :too_long] ->
          message

        # The connection itself failed reading or writing.
        {%{__exception__: true} = error, _stack} ->
          "The Codex connection failed: #{Exception.message(error)}"

        _ ->
          "Codex exited unexpectedly"
      end

    # A stream the MC itself ends while shutting down is not the provider failing the
    # turn: the run stays as it is for the next boot's recovery to settle. With no
    # turn active, subagents an earlier turn left running still end with the stream:
    # the app-server that held their threads is gone, so nothing will report them.
    state =
      cond do
        HalC2.Orchestration.Recovery.stopping?() ->
          state

        state.turn ->
          end_turn(state, "failed", message, :ended)

        true ->
          finish_subagents(state, "failed")
      end

    # Its terminals went with it (and, when stopping, are left marked for the next boot).
    state =
      if HalC2.Orchestration.Recovery.stopping?(),
        do: state,
        else: end_background(state, "failed")

    # The native thread was loaded in that app-server; the next one resumes it.
    {:noreply, %{GeneratedImages.forget(state) | conn: nil, native_thread_id: nil}}
  end

  # A stop Codex acknowledged without ending the turn (upstream #36331): the turn is
  # not reported stopped while Codex may still run it. It stays open, still being
  # stopped (`interrupting`), and its run says the stop went unanswered
  # (`stopUnansweredAt`), which offers the user Force stop (`force_stop/1`). Codex
  # ending it later still ends it as interrupted.
  def handle_info({:interrupt_deadline, turn_id}, %{turn: %{native_turn_id: turn_id}} = state)
      when not is_map_key(state, :unrecorded) do
    run = state.turn.ids.run
    at = Entities.now()

    commit_active(state, run, fn stream ->
      [Orchestration.upsert(stream, "run", run, &Map.put_new(&1, "stopUnansweredAt", at))]
    end)

    {:noreply, state}
  end

  # The MC's own stop of a turn the store failed, and a stop that was out across an MC
  # restart (`:restored`): the turn ends here, interrupted. Codex may go on running it:
  # the next one stops it first (`stop_leftover/1`), and its provider turn reads as
  # running until then. TurnWatch watches it until its end records, so a crash here
  # still ends it.
  def handle_info({:interrupt_deadline, turn_id}, %{turn: %{native_turn_id: turn_id}} = state),
    do: {:noreply, settle_unanswered(state, turn_id)}

  def handle_info(
        {:interrupt_deadline, turn_id, :restored},
        %{turn: %{native_turn_id: turn_id}} = state
      ),
      do: {:noreply, settle_unanswered(state, turn_id)}

  def handle_info({:interrupt_deadline, _turn_id}, state), do: {:noreply, state}
  def handle_info({:interrupt_deadline, _turn_id, :restored}, state), do: {:noreply, state}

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

  # An overloaded turn's retry is due (`overloaded/2`); a stale one (the run was stopped
  # or ended meanwhile) has nothing to retry.
  def handle_info({:overload_retry, hold}, %{turn: %{}, overload: %{hold: hold}} = state)
      when hold != nil,
      do: {:noreply, retry_overloaded(state)}

  def handle_info({:overload_retry, _hold}, state), do: {:noreply, state}

  # A grace whose run already ended (Stop, or the app-server exited) has nothing
  # left to end.
  def handle_info({:goal_grace, hold}, %{turn: %{}, goal_hold: hold} = state) when hold != nil,
    do: {:noreply, goal_grace_over(state)}

  def handle_info({:goal_grace, _hold}, state), do: {:noreply, state}

  def handle_info(:flush, state),
    do: {:noreply, Durable.flushed(state, flush(%{state | flush_timer: nil}, :timer))}

  def handle_info(_other, state), do: {:noreply, state}

  defp codex_failed({:request, id, method, _params}, kind, reason, stack, state) do
    Logger.error("codex #{method} failed: " <> Exception.format(kind, reason, stack))
    message = "HAL-C2 failed to handle #{method}."
    Connection.respond(state.conn, id, {:error, %{"code" => -32603, "message" => message}})
    state
  end

  defp codex_failed(message, kind, reason, stack, state) do
    Logger.error("codex message failed: " <> Exception.format(kind, reason, stack))
    what = with {:notification, method, _} <- message, do: method
    what = if is_binary(what), do: " (#{what})", else: ""
    end_session(state, "HAL-C2 failed to handle a Codex message#{what}.")
  end

  # The app-server is stopped (its waiting requests fail) and the turn fails with `error`.
  defp end_session(state, error) do
    Process.unlink(state.conn)
    stop_conn(state.conn)
    state = %{state | conn: nil, native_thread_id: nil}

    # As when the app-server exits, subagents an earlier turn left running end
    # with the stream even when no turn is active.
    state =
      if state.turn,
        do: end_turn(state, "failed", error, :ended),
        else: finish_subagents(state, "failed")

    state |> end_background("failed") |> GeneratedImages.forget()
  end

  defp codex_message({:json_rpc, _conn, {:notification, method, params}}, state) do
    params = params || %{}
    if method == "thread/tokenUsage/updated", do: spent(state, params)
    {:noreply, notification(method, params, unstalled(state, method))}
  end

  # A turn held for a left-over one (`stop_leftover/1`) has not started: what Codex asks
  # meanwhile is the left-over turn's, and is answered as between turns.
  defp codex_message(
         {:json_rpc, conn, {:request, id, method, params}},
         %{turn: %{} = turn, leftover: %{hold: _}} = state
       ) do
    message = {:json_rpc, conn, {:request, id, method, params}}
    {:noreply, state} = codex_message(message, %{state | turn: nil})
    {:noreply, %{state | turn: turn}}
  end

  # Codex may not pile up requests on the user: with 32 already waiting, another
  # is refused at once and the waiting ones are unaffected.
  defp codex_message({:json_rpc, conn, {:request, id, method, _params}}, state)
       when method in [
              "item/commandExecution/requestApproval",
              "item/fileChange/requestApproval",
              "item/permissions/requestApproval",
              "execCommandApproval",
              "applyPatchApproval",
              "item/tool/requestUserInput",
              "mcpServer/elicitation/request"
            ] and map_size(state.requests) >= 32 do
    Connection.respond(
      conn,
      id,
      {:error, %{"code" => -32001, "message" => "Too many Codex requests are already active."}}
    )

    {:noreply, state}
  end

  defp codex_message({:json_rpc, _conn, {:request, id, method, params}}, %{turn: turn} = state)
       when turn != nil and
              method in [
                "item/commandExecution/requestApproval",
                "item/fileChange/requestApproval",
                "item/permissions/requestApproval",
                "execCommandApproval",
                "applyPatchApproval"
              ] do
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

        _ ->
          {permissions_kind(params["permissions"]), params["reason"]}
      end

    native =
      params["approvalId"] || params["itemId"] || params["callId"] || "request-#{id}"

    {state, request_id} = open_request(flush(state), native, kind, prompt)

    answer =
      if method in ["execCommandApproval", "applyPatchApproval"], do: {:legacy, id}, else: id

    {:noreply, %{state | requests: Map.put(state.requests, request_id, answer)}}
  end

  defp codex_message(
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

    # The thread shows each question under a trimmed id; Codex takes its answer under
    # its own id exactly, spaces and all (upstream #35886).
    ids =
      for {question, raw} <- Enum.zip(questions, params["questions"] || []) do
        {question["id"], if(is_binary(raw["id"]), do: raw["id"], else: question["id"])}
      end

    {:noreply, %{state | requests: Map.put(state.requests, request_id, {:question, id, ids})}}
  end

  # A tool asking for access to another app: an approval naming the app, with the
  # scopes the request offers. One the user's decision could not answer is declined.
  defp codex_message(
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
  defp codex_message({:json_rpc, conn, {:request, id, method, _params}}, state) do
    Connection.respond(
      conn,
      id,
      {:error, %{"code" => -32601, "message" => "Method not found: #{method}"}}
    )

    {:noreply, state}
  end

  # Output that is not a protocol message at all ends the session: the turn fails
  # rather than waits on a connection HAL-C2 can no longer read. A message that
  # decodes but is not one HAL-C2 knows is `{:invalid, decoded}` and is skipped.
  defp codex_message({:json_rpc, _conn, {:invalid, line}}, state) when is_binary(line),
    do: {:noreply, end_session(state, "Codex sent output that is not a protocol message")}

  # Replies the connection hands the handler belong to no clause above.
  defp codex_message(_message, state), do: {:noreply, state}

  # A turn the store fails to record fails, and stops (`HalC2.Orchestration.Unrecorded`).
  defoverridable handle_info: 2, handle_call: 3

  @impl true
  def handle_info(message, state),
    do: Unrecorded.handle_info(__MODULE__, message, state, fn m, s -> super(m, s) end)

  @impl true
  def handle_call(request, from, state),
    do: Unrecorded.handle_call(request, from, state, fn r, f, s -> super(r, f, s) end)

  # The app-server, and the terminals it runs, stop with this process: released when
  # idle, or stopped with its thread. Its writes may fail when the MC itself is
  # stopping; the next boot ends what is left (`HalC2.Orchestration.Recovery`).
  @impl true
  def terminate(_reason, state) do
    Durable.leaving(state, &flush(&1, :timer))

    # A turn left running goes with the app-server, as do its terminals.
    unless HalC2.Orchestration.Recovery.stopping?(),
      do:
        state
        |> leftover_ended("interrupted")
        |> Map.put(:conn, nil)
        |> end_background("interrupted")

    :ok
  catch
    _, _ -> :ok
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
     |> Map.put_new(:running, %{})
     |> Map.put_new(:background, %{})
     |> Map.put_new(:last_run, nil)
     |> Map.put_new(:workers_only, false)
     # A thread opened before workspace trust was opened trusted.
     |> Map.put_new(:trusted, true)
     |> Map.put_new(:context, nil)
     |> Map.put_new(:memory_threads, %{})
     |> Map.put_new(:final_first, nil)
     |> Map.put_new(:finals, %{})
     |> Map.put_new(:final_texts, %{})
     |> Map.put_new(:suppressed, %{})
     |> Map.put_new(:commentary, %{})
     |> Map.put_new(:persistent, %{})
     |> Map.put_new(:last_turn, nil)
     |> Map.put_new(:file_changes, %{})
     |> Map.put_new(:interrupting, nil)
     |> Map.put_new(:stopped, false)
     |> Map.put_new(:usage_failure, nil)
     |> Map.put_new(:leftover, nil)
     |> Map.put_new(:goal, nil)
     |> Map.put_new(:goal_thread, nil)
     |> Map.put_new(:goal_hold, nil)
     |> Map.put_new(:goal_stop, false)
     |> Map.put_new(:goal_wake, false)
     |> Map.put_new(:overload, nil)
     |> Map.put_new(:error_code, nil)
     |> Map.put_new(:retry_stall, nil)
     |> Map.put_new(:images, %{})
     |> Map.put(:instance, instance)
     |> Map.put_new(:conn_instance, :unknown)
     |> Map.put_new(:conn_binary, :unknown)
     |> Map.put(:v, @state_version)}
  end

  # The message, with where its files are, and its images inline.
  defp codex_input(turn) do
    attachments = Map.get(turn, :attachments, [])
    text = HalC2.Attachments.prompt_text(turn.text, attachments)

    if(text == "", do: [], else: [%{"type" => "text", "text" => text}]) ++
      for {mime, data} <- HalC2.Attachments.native_images(attachments),
          do: %{"type" => "image", "url" => "data:#{mime};base64,#{data}"}
  end

  # A permissions request: file writes are a file change,
  # file reads a file read; anything else stays a plain permission. Paths may
  # come as read/write lists or as entries naming a glob or special path: only
  # the access they ask for decides the kind.
  defp permissions_kind(%{"fileSystem" => %{} = fs}) do
    entries = fs["entries"] || []

    cond do
      (fs["write"] || []) != [] or Enum.any?(entries, &(&1["access"] == "write")) ->
        "file-change"

      (fs["read"] || []) != [] or Enum.any?(entries, &(&1["access"] == "read")) ->
        "file-read"

      true ->
        "permission"
    end
  end

  defp permissions_kind(_permissions), do: "permission"

  defp non_empty(value, default) when is_binary(value),
    do: if(String.trim(value) == "", do: default, else: String.trim(value))

  defp non_empty(_value, default), do: default

  # Codex takes each answered question's choices as strings; what is not text is left
  # out rather than failing the answer.
  defp codex_answers(answers, question_ids) when is_map(answers) do
    native_ids =
      Map.new(question_ids, fn
        {shown, native} -> {shown, native}
        id -> {id, id}
      end)

    for {id, value} <- answers,
        Map.has_key?(native_ids, id),
        into: %{},
        do: {native_ids[id], %{"answers" => choices(value)}}
  end

  defp codex_answers(_answers, _question_ids), do: %{}

  defp choices(%{"answers" => values}), do: choices(values)
  defp choices(values) when is_list(values), do: Enum.flat_map(values, &choices/1)
  defp choices(value) when is_binary(value), do: [value]
  defp choices(value) when is_number(value), do: [to_string(value)]
  defp choices(_value), do: []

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
    case result do
      {:ok, state} ->
        state

      {:error, {:leftover, message}, state} ->
        finish(state, "failed", message)
        %{state | turn: nil}

      {:error, :stopped, state} ->
        finish(state, "interrupted", nil)
        %{state | turn: nil}

      {:error, %{"message" => "Codex App Server process exited" <> _} = exit, state} ->
        Logger.warning("codex turn failed to start: the app-server exited\n#{exit["stderr"]}")
        finish(state, "failed", stopped_while_starting(exit))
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

  # Codex may have started the held turn when the store refuses its start: replayed dry
  # (`Unrecorded`), it would start another. The runtime stops instead, Codex's turn with
  # it, as a `start_turn` call the store refuses does, and TurnWatch, which holds the
  # run's claim (`hold_for_leftover/1`), fails the run, and records the left-over turn's
  # end the store refused with it.
  defp begin_held(state, leftover) do
    turn_begun(begin_turn(state, state.turn))
  rescue
    error in HalC2.Streams.Unrecorded ->
      TurnWatch.unrecorded(state.thread_id, state.turn.ids.run, %{
        at: Entities.now(),
        failure: "The turn could not be saved: #{error.message}",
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
    state = state |> Map.delete(:opened_model) |> goal_thread(turn)

    HalC2.ProjectEnvironment.once(fn ->
      case Goals.command(turn) do
        nil -> begin_native_turn(state, turn)
        command -> begin_goal_turn(state, turn, command)
      end
    end)
  end

  defp begin_native_turn(state, turn) do
    with {:ok, state} <- version_gate(state, turn),
         {:ok, state} <- connect(state, turn),
         {:ok, state, turn} <- open_thread(state, turn),
         :ok <- unstopped(state, turn),
         {:ok, native_turn, state, turn} <- send_turn(state, turn),
         {:ok, state} <- native_turn_started(state, turn, native_turn) do
      {:ok, resume_after_wake(state)}
    end
  end

  # A stop that came while the thread opened keeps the prompt from Codex (#1737).
  defp unstopped(state, turn) do
    if stop_requested?(%{state | turn: turn}), do: {:error, :stopped, state}, else: :ok
  end

  # The run is Codex's turn `native_turn` from here.
  defp native_turn_started(state, turn, native_turn) do
    at = Entities.now()
    ids = Map.put(turn.ids, :provider_turn, "provider-turn:codex:#{native_turn}")
    turn = %{turn | ids: ids} |> Map.put(:native_turn_id, native_turn)
    # As `started/1` does, with Codex's native turn and thread.
    TurnWatch.claim(state.thread_id, ids.run)

    commit_active(state, ids.run, fn stream ->
      [
        Orchestration.create(
          "provider-turn",
          ids.provider_turn,
          Entities.provider_turn(ids, native_turn, turn.run_ordinal, at)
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
          &Map.merge(&1, %{"status" => "running", "startedAt" => at})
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
          &Map.merge(&1, %{
            "status" => "active",
            "nativeThreadRef" => Entities.provider_ref(state.native_thread_id),
            "updatedAt" => at
          })
        ),
        Orchestration.upsert(
          stream,
          "thread",
          ids.thread,
          &Map.put(&1, "activeProviderThreadId", ids.provider_thread)
        ),
        # Codex answering `turn/start` took the prompt.
        confirmed(stream, ids)
      ] ++ Orchestration.run_taken(stream, ids.run)
    end)
    |> case do
      :ok ->
        state =
          state |> Map.put(:last_turn, native_turn) |> Map.put(:turn, turn) |> mcp_notices()

        observe_started(state)
        {opened, state} = Map.pop(state, :opened_model)
        {:ok, AppliedModel.record(state, opened)}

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
            )
          ] ++ Orchestration.run_taken(stream, ids.run)
        end)

        Connection.call(state.conn, "turn/interrupt", %{
          "threadId" => state.native_thread_id,
          "turnId" => native_turn
        })

        # A conversation the turn opened holds its prompt under an id the MC never
        # learnt, which no handoff counts: the next turn opens its own instead.
        native = if state.native_thread_id == turn.native_thread_id, do: turn.native_thread_id

        {:ok, %{state | turn: nil, native_thread_id: native}}
    end
  end

  # Paginated threads (current Codex) cut history before a turn; legacy threads
  # only take a count of turns to drop.
  defp rewind(state, plan) do
    thread = state.native_thread_id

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
        if revert_unavailable?(reason),
          do:
            Connection.call(state.conn, "thread/rollback", %{
              "threadId" => thread,
              "numTurns" => plan.drop
            }),
          else: {:error, reason}
    end
  end

  # An app-server without `thread/revert` (older Codex) says the method does
  # not exist, and dropping by count is then the only way. It says so two
  # ways: -32601, or -32600 naming `thread/revert` as an unknown variant,
  # since a method it cannot deserialize into its request type never
  # reaches dispatch. A refusal of the revert itself — a legacy-history
  # thread on a Codex that has no `thread/rollback` either — is Codex's
  # answer, not a cue to fall back.
  defp revert_unavailable?(:no_turn_id), do: true
  defp revert_unavailable?(%{"code" => -32601}), do: true

  defp revert_unavailable?(%{"code" => -32600, "message" => message})
       when is_binary(message) do
    message = String.downcase(message)

    String.contains?(message, "thread/revert") and
      (String.contains?(message, "unknown variant") or
         String.contains?(message, "unknown method"))
  end

  defp revert_unavailable?(_reason), do: false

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
  defp rpc_message(reason), do: inspect(reason)

  # The app-server request id a pending request is waiting to answer.
  defp request_rpc_id({:question, id, _question_ids}), do: id
  defp request_rpc_id({:elicitation, id, _params}), do: id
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
             stderr_tail: true,
             eof_grace: 250,
             max_line: @max_message
           ),
         {:ok, _} <- initialize(conn) do
      Connection.notify(conn, "initialized", nil)

      {:ok,
       state
       |> Map.put(:last_turn, nil)
       |> Map.merge(%{conn: conn, conn_instance: Entities.instance(ids), sandboxed: true})}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp connect(%{conn: nil} = state, %{ids: ids} = turn) do
    instance = Entities.instance(ids)

    cmd = HalC2.Codex.Installation.command(instance)

    # The instance's variables in settings (such as CODEX_HOME) reach Codex, over the
    # home its settings name (`HalC2.Codex.Home`), and both over the project's
    # environment when the project loads it. A managed instance's shadow home wins.
    env = HalC2.Codex.Home.instance_env(instance)

    with {:ok, args} <- launch_args(instance),
         {:ok, home} <- home_env(instance),
         env =
           HalC2.ProjectEnvironment.for_turn(
             turn,
             HalC2.Codex.Provider.app_server_env(home ++ env),
             cmd ++ args
           ),
         {:ok, conn} <-
           Connection.start_link(
             cmd: cmd ++ args,
             handler: self(),
             cd: turn.cwd,
             env: env,
             log: turn.ids.thread,
             durable: turn.ids.thread,
             # The agent sandbox the project asks for (`HalC2.AgentSandbox`), or nil.
             contain: Map.get(turn, :contain),
             program: "Codex App Server",
             stderr_tail: true,
             # One that closes its output and runs on fails its calls now (upstream #24600).
             eof_grace: 250,
             max_line: @max_message
           ),
         {:ok, _} <- initialize(conn) do
      Connection.notify(conn, "initialized", nil)
      # A new app-server's turns are its own: an id an earlier connection used
      # is not an earlier run's turn here.
      {:ok,
       state
       |> Map.put(:last_turn, nil)
       |> Map.merge(%{
         conn: conn,
         conn_instance: instance,
         conn_binary: HalC2.Codex.Installation.fingerprint(cmd),
         conn_account: HalC2.Codex.ChatGpt.account(instance)
       })}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  # The app-server runs with its instance's command, variables and home, so a turn on
  # another instance of Codex needs its own: the open one, and the commands it left
  # running, stop, and the turn opens the thread it has there. One whose instance is
  # not known (started before a hot update) may run as another account, so it is
  # replaced too. So is one started from a Codex that is no longer the one the
  # instance runs (upgraded, or another earlier on the PATH): Codex's backend serves
  # each client version its own models, so an old app-server refuses models the
  # picker, read from the new Codex, offers. So is one whose instance HAL-C2 has
  # since signed in to another ChatGPT account (`HalC2.Codex.ChatGpt.login/4`): a
  # running turn keeps the account it started with, and the next one takes the new.
  defp connect(state, %{ids: ids} = turn) do
    if state.conn_instance == Entities.instance(ids) and current_binary?(state) and
         current_account?(state) do
      {:ok, state}
    else
      # Pending requests are a turn's: every request handler needs a running
      # turn and `end_turn/3` cancels and clears them, so none is live here.
      # Settle any that somehow remain anyway — their rpc ids belong to the
      # app-server being stopped, never to the new instance's.
      state =
        Enum.reduce(Map.keys(state.requests), state, &resolve_request(&2, &1, nil, "cancelled"))

      # Subagents an earlier turn left running end with the app-server that held
      # their threads: nothing will report them again.
      state =
        %{state | requests: %{}}
        |> end_background("interrupted")
        |> finish_subagents("interrupted")

      Process.unlink(state.conn)
      stop_conn(state.conn)
      connect(%{state | conn: nil, native_thread_id: nil}, turn)
    end
  end

  # A sandboxed review's app-server runs the sandbox's Codex, never this machine's.
  # One adopted from an earlier MC (`:unknown`) is checked like any other.
  defp current_binary?(%{sandboxed: true}), do: true

  defp current_binary?(state) do
    current =
      HalC2.Codex.Installation.fingerprint(HalC2.Codex.Installation.command(state.conn_instance))

    case Map.get(state, :conn_binary, :unknown) do
      ^current ->
        true

      _ when current == nil ->
        true

      started ->
        Logger.info(
          "codex app-server restarts: started from #{inspect(started)}, now #{inspect(current)}"
        )

        false
    end
  end

  # One started before the field existed, or in a sandbox, is taken as current.
  defp current_account?(%{sandboxed: true}), do: true

  defp current_account?(state) do
    case Map.fetch(state, :conn_account) do
      {:ok, started} -> started == HalC2.Codex.ChatGpt.account(state.conn_instance)
      :error -> true
    end
  end

  # An app-server that dies at once can stop its connection before this call reaches
  # it; the call then fails with its exit and what it printed (`Connection.gone/2`).
  # An app-server that does not answer initialize in time is stopped, and the turn
  # waiting on it fails; the next starts a fresh one (upstream #26555).
  defp initialize(conn) do
    timeout = Application.get_env(:hal_c2, :codex_initialize_timeout_ms, 30_000)

    Connection.call(
      conn,
      "initialize",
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
      },
      timeout
    )
  catch
    :exit, {:timeout, {GenServer, :call, _}} ->
      stop_conn(conn)
      {:error, "the app-server did not answer within #{initialize_wait()}."}

    :exit, reason ->
      Connection.gone(conn, reason)
  end

  defp initialize_wait do
    case Application.get_env(:hal_c2, :codex_initialize_timeout_ms, 30_000) do
      ms when rem(ms, 1000) == 0 -> "#{div(ms, 1000)} seconds"
      ms -> "#{ms} ms"
    end
  end

  # An app-server that has just exited (its `:EXIT` not handled yet) is already stopped.
  defp stop_conn(conn) do
    Connection.stop(conn)
  catch
    :exit, _ -> :ok
  end

  # The instance's launch arguments follow `app-server`.
  defp launch_args(instance), do: HalC2.Codex.Provider.launch_args(instance)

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
  defp open_thread(state, %{fork: %{carried: true} = fork} = turn) do
    case ensure_native_thread(state, turn) do
      {:ok, state} ->
        {:ok, state, turn}

      {:error, reason, state} ->
        turn = HalC2.Orchestration.Handoff.ahead(%{turn | fork: nil}, fork[:fallback])

        with {:ok, state} <- ensure_native_thread(state, turn) do
          not_carried(state, turn, rpc_message(reason))
          {:ok, state, turn}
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
    turn = shape.(turn)

    case start_native_turn(state, turn) do
      {:ok, native_turn, state} -> {:ok, native_turn, state, turn}
      {:error, reason, state} -> {:error, managed_refusal(reason), unsent_fresh(state, turn)}
    end
  end

  # Codex refuses a turn whose access mode a managed requirements policy forbids
  # (codex_config's ConstraintError::InvalidValue, upstream #34871). Retrying cannot
  # help, and the policy's file path and allowed values are the admin's: the failure
  # names the setting and value and points at another access mode.
  @managed_refusal ~r/invalid value for `(approval_policy|sandbox_mode)`: `([A-Za-z]{1,32})` is not in the allowed set /

  defp managed_refusal(%{"message" => message} = reason) when is_binary(message) do
    case Regex.run(@managed_refusal, message) do
      [_, setting, value] ->
        "Codex's managed requirements do not allow `#{setting}` `#{value}`, which this " <>
          "thread's access mode uses. Switch the thread to an access mode the policy allows."

      nil ->
        reason
    end
  end

  defp managed_refusal(reason), do: reason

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
  # and the fork tried once more; any other failure is the fork's own.
  defp fork_call(state, params, source) do
    case Connection.call(state.conn, "thread/fork", params) do
      {:error, reason} = error ->
        if archived_error?(reason) and unarchive(state, source) == :ok,
          do: Connection.call(state.conn, "thread/fork", params),
          else: error

      result ->
        result
    end
  end

  defp archived_error?(reason),
    do: reason |> rpc_message() |> String.downcase() |> String.contains?("archived")

  defp unarchive(state, thread_id) do
    case Connection.call(state.conn, "thread/unarchive", %{"threadId" => thread_id}) do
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
         state.trusted == HalC2.Projects.trusted?(turn.project_id, state.trusted) do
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
  # keeps every turn.
  defp ensure_native_thread(state, %{fork: %{thread: source, turn: last} = fork} = turn) do
    state = state |> workers_only(turn) |> trusted(turn)

    params =
      thread_params(state, turn)
      |> Map.put("threadId", source)
      # The copy's history is never read here, and a long one would not fit in one line.
      |> Map.put("excludeTurns", true)
      |> then(&if(last, do: Map.put(&1, "lastTurnId", last), else: &1))
      |> then(&if(fork[:path], do: Map.put(&1, "path", fork[:path]), else: &1))

    case fork_call(state, params, source) do
      {:ok, %{"thread" => %{"id" => id}}} -> trim_fork(state, fork, source, id)
      {:error, reason} -> {:error, reason, state}
    end
    |> opened_with(thread_params(state, turn))
  end

  defp ensure_native_thread(state, turn) do
    state = state |> workers_only(turn) |> trusted(turn)
    params = thread_params(state, turn)

    resume = fn ->
      Connection.call(
        state.conn,
        "thread/resume",
        Map.merge(params, %{"threadId" => turn.native_thread_id, "excludeTurns" => true})
      )
    end

    result =
      if turn.native_thread_id,
        do: resume.(),
        else: Connection.call(state.conn, "thread/start", params)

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
        # Subagents a runtime gone since left showing live progress show none now.
        if turn.native_thread_id,
          do: HalC2.Orchestration.NativeSubagent.clear_progress(state.thread_id, "codex")

        {:ok, opened(state, id, reply)}

      {:error, reason} when turn.native_thread_id != nil ->
        resume_failed(state, params, reason)

      {:error, reason} ->
        {:error, reason, state}
    end
    |> opened_with(params)
  end

  defp opened_with({:ok, state}, params), do: {:ok, Map.put(state, :resume_params, params)}
  defp opened_with(failed, _params), do: failed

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
      active_writer?(reason) ->
        {:error, @thread_in_use, state}

      recoverable_resume?(reason) ->
        case Connection.call(state.conn, "thread/start", params) do
          {:ok, %{"thread" => %{"id" => id}} = reply} ->
            {:ok, Map.put(opened(state, id, reply), :fresh_start, true)}

          {:error, reason} ->
            {:error, reason, state}
        end

      true ->
        {:error, reason, state}
    end
  end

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
        Connection.call(state.conn, "thread/revert", %{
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
          {Connection.call(state.conn, "thread/rollback", %{
             "threadId" => id,
             "numTurns" => count
           }), reason}

        {:ok, _unconfirmed} ->
          {Connection.call(state.conn, "thread/rollback", %{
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

  # The thread's settings, with HAL-C2's own MCP server for the agent when allowed.
  defp thread_params(state, turn) do
    params = %{"cwd" => turn.cwd, "model" => turn.model}

    case config(state, turn) do
      config when config == %{} -> params
      config -> Map.put(params, "config", config)
    end
  end

  @mcp_startup_grace_ms 10_000

  # The waiting tools a model runs as tools of their own: inside Code Mode or a deferred
  # tool search it would poll a script around a call that blocks for an hour.
  @direct_tools ["hal_c2_thread_wait", "delegate_task"]

  # Codex's own config for the thread: HAL-C2's MCP server when allowed, the
  # user's own connectors (`HalC2.Mcp.Connectors`) beside it, and its subagent
  # tools off when the user keeps agents to HAL-C2's workers (`nativeSubagents`).
  #
  # Codex applies each key as a `-c` override over its config files and launch
  # arguments: a nested table replaces the one before it, a dotted key merges into
  # it. So servers and the shell environment go in as dotted keys, and the servers
  # and shell variables the user gave Codex stay.
  defp config(state, turn) do
    servers =
      mcp_connectors(state, turn)
      |> HalC2.Mcp.Connectors.codex()
      |> Map.merge(hal_c2_servers(mcp(state, turn)))
      |> Map.new(fn {name, server} -> {"mcp_servers." <> name, server} end)

    # A new thread's first turn waits this long for MCP servers still starting, the
    # user's own config's included, rather than going ahead without their tools.
    servers = Map.put(servers, "mcp_optional_startup_grace_ms", @mcp_startup_grace_ms)

    # Tool calls stop waiting on the detailed reasoning summary, whose sections then come
    # whole (upstream #31149); Codex applies it on its built-in OpenAI provider only.
    features = %{"concurrent_reasoning_summaries" => true}

    features =
      if state.workers_only,
        do: Map.merge(features, %{"multi_agent" => false, "multi_agent_v2" => false}),
        else: features

    {features, toggles} = capabilities_off(features, Map.get(turn, :denied_tools, []))

    trust =
      if state.trusted,
        do: %{},
        else: %{"projects" => %{turn.cwd => %{"trust_level" => "untrusted"}}}

    config =
      servers
      |> Map.merge(toggles)
      |> Map.merge(trust)
      |> Map.put("shell_environment_policy.set.HAL_C2_THREAD_ID", state.thread_id)

    if features == %{}, do: config, else: Map.put(config, "features", features)
  end

  # HAL-C2's MCP server, as two: the waiting tools on `hal-c2-direct`, kept out of Code
  # Mode and tool search, and every other tool on `hal-c2`. A sandboxed review's report
  # broker has no waiting tools and stays one server.
  defp hal_c2_servers(nil), do: %{}

  defp hal_c2_servers(mcp) do
    server = %{
      "url" => mcp.url,
      "tool_timeout_sec" => div(HalC2.Mcp.tool_timeout_ms(), 1000),
      "http_headers" => %{"Authorization" => mcp.authorization}
    }

    if Map.get(mcp, :report) do
      %{"hal-c2" => server}
    else
      %{
        "hal-c2" => Map.put(server, "disabled_tools", @direct_tools),
        "hal-c2-direct" =>
          Map.merge(server, %{
            "enabled_tools" => @direct_tools,
            "omit_tools_from" => ["code_mode", "deferred"]
          })
      }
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
  defp trusted(state, turn), do: %{state | trusted: HalC2.Projects.trusted?(turn.project_id)}

  # A sandboxed review's agent gets the report broker, never HAL-C2's MCP server.
  defp mcp(_state, %{sandbox: true} = turn), do: HalC2.OpenShell.Review.mcp(turn)
  defp mcp(state, turn), do: HalC2.Mcp.for_agent(state.thread_id, Entities.instance(turn.ids))

  # Nor the user's own connectors (`HalC2.Mcp.Connectors`): a sandboxed review's
  # agent reaches nothing but its broker.
  defp mcp_connectors(_state, %{sandbox: true}), do: []
  defp mcp_connectors(state, _turn), do: HalC2.Mcp.Connectors.for_thread(state.thread_id)

  defp start_native_turn(state, turn) do
    {approval, reviewer, sandbox} =
      Map.get(@runtime_policies, turn.runtime_mode, @runtime_policies["full-access"])

    plan? = Map.get(turn, :interaction_mode) == "plan"
    context = with_app_context(if(not plan?, do: context(state, turn)), state.thread_id)

    params = %{
      "threadId" => state.native_thread_id,
      "input" => codex_input(turn),
      "cwd" => turn.cwd,
      "model" => turn.model,
      "approvalPolicy" => approval,
      "approvalsReviewer" => reviewer,
      "sandboxPolicy" => %{"type" => sandbox},
      "summary" => reasoning_summary(state, turn.cwd),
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

    case Connection.call(state.conn, "turn/start", params) do
      # Codex answering a new run's start with an earlier run's turn has not
      # started this run's turn: taking that turn as its own would leave the
      # run running on a turn that already ended.
      {:ok, %{"turn" => %{"id" => id}}} ->
        if id != nil and id == Map.get(state, :last_turn) do
          {:error, "Codex answered the new turn with an earlier run's turn", state}
        else
          {:ok, id, remember_context(state, plan?, context)}
        end

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # The reasoning summaries a turn asks for: the workspace's `model_reasoning_summary`,
  # else "auto". `turn/start` overrides Codex's config, and some providers (Amazon
  # Bedrock) reject "detailed", so the user's choice is passed through.
  defp reasoning_summary(state, cwd) do
    case Connection.call(
           state.conn,
           "config/read",
           %{"cwd" => cwd, "includeLayers" => false},
           3_000
         ) do
      {:ok, %{"config" => %{"model_reasoning_summary" => summary}}}
      when is_binary(summary) and summary != "" ->
        summary

      _ ->
        "auto"
    end
  catch
    :exit, _ -> "auto"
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
  # messages. Awaited, so they are back before the turn goes on.
  defp restore_context(%{context: context} = state) when is_map(context) do
    items =
      for {key, entry} <- Enum.sort(context), do: context_item(key, entry)

    params = %{"threadId" => state.native_thread_id, "items" => items}

    case Connection.call(state.conn, "thread/inject_items", params, 10_000) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("codex context not restored after compaction: #{inspect(reason)}")
    end
  catch
    :exit, reason ->
      Logger.warning("codex context not restored after compaction: #{inspect(reason)}")
  end

  defp restore_context(_state), do: :ok

  defp restore_now(state) do
    restore_context(state)
    Map.delete(state, :context_lost)
  end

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
    do: %{
      "type" => "message",
      "role" => "user",
      "content" => [
        %{"type" => "input_text", "text" => "<external_#{key}>#{value}</external_#{key}>"}
      ]
    }

  defp context_item(key, %{"value" => value}),
    do: %{
      "type" => "message",
      "role" => "developer",
      "content" => [%{"type" => "input_text", "text" => "<#{key}>#{value}</#{key}>"}]
    }

  # --- notifications ----------------------------------------------------------

  # Quota comes alongside token usage, mostly unchanged; it merges onto the turn's own
  # instance entry, so one account never overwrites another's quota.
  # The merged snapshot is kept to name the used-up window when a turn stops on it.
  defp notification("account/rateLimits/updated", %{"rateLimits" => snapshot}, state) do
    state = with_instance(state)

    # A sandboxed review's quota is its sandbox key's (#1412), not this machine's account.
    if not (Map.get(state, :sandboxed) || match?(%{sandbox: true}, state.turn)),
      do:
        HalC2.ProviderUsageLimits.update(
          state.instance,
          HalC2.ProviderUsageLimits.Codex.windows(snapshot)
        )

    state =
      if snapshot["limitId"] in [nil, "codex"],
        do:
          Map.put(state, :rate_limits, Map.merge(Map.get(state, :rate_limits) || %{}, snapshot)),
        else: state

    # A turn that stopped on a limit before Codex named its reset learns it from
    # this report; a reset already named does not move.
    case Map.get(state, :usage_failure) do
      %{item: item_id} ->
        snapshot = Map.get(state, :rate_limits) || snapshot
        at = DateTime.utc_now()

        case usage_limit_reset(snapshot, at) do
          nil ->
            state

          reset ->
            message = usage_limit_message(snapshot, at)

            commit(state, fn stream ->
              [
                Orchestration.upsert(stream, "turn-item", item_id, fn item ->
                  failure =
                    Map.merge(item["failure"] || %{}, %{
                      "message" => message,
                      "resetAt" => reset
                    })

                  Map.put(item, "failure", failure)
                end)
              ]
            end)

            Map.put(state, :usage_failure, nil)
        end

      _ ->
        state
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
    state = state |> end_background("interrupted") |> GeneratedImages.forget()
    %{state | native_thread_id: nil}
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

    sub = finish_subagent(entry, "interrupted", entry[:final])
    entry = %{entry | sub: sub, done: true}

    %{state | subagents: Map.put(subagents, thread, entry)}
  end

  # Codex's own tools whose calls no thread shows as calls (an image it viewed, or one it
  # made, which joins the reply), as the item type and tool name plugins that hear turns
  # hear them under (`observe_item/3`).
  @unshown %{
    "imageView" => {"image_view", "view_image"},
    "imageGeneration" => {"image_generation", "image_generation"}
  }

  # A subagent's own thread reports under its thread id: its answer goes to its child
  # thread, and nothing it says (its `turn/completed` least of all) is this turn's.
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
            %{entry | sub: sub, done: false, final: nil}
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

        # The subagent's own work, in its child thread, as on the turn itself. Its row
        # shows the command or tool it is running now (upstream #34862).
        {"item/started", %{"item" => %{"type" => "commandExecution", "id" => native} = item}} ->
          entry = live_progress(entry, item["command"])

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

        {"item/started", %{"item" => %{"type" => type} = item}}
        when type in ["mcpToolCall", "dynamicToolCall"] ->
          live_progress(entry, item["title"] || item["tool"] || item["toolName"])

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
         %{"item" => %{"type" => "fileChange", "id" => native, "changes" => [change | _]}}} ->
          %{
            entry
            | sub:
                HalC2.Orchestration.NativeSubagent.item(
                  entry.sub,
                  native,
                  "file_change",
                  "completed",
                  %{"fileName" => change["path"] || "file", "diffStr" => change["diff"] || ""}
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

        {"item/completed", %{"item" => %{"type" => type, "id" => native} = item}}
        when type in ["mcpToolCall", "dynamicToolCall"] ->
          %{
            entry
            | sub:
                HalC2.Orchestration.NativeSubagent.item(
                  entry.sub,
                  native,
                  "dynamic_tool",
                  if(item["status"] == "failed", do: "failed", else: "completed"),
                  tool_fields(item)
                )
          }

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

    %{state | subagents: Map.put(subagents, thread, entry)}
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

    # Between turns only their states still land (a subagent finishing after
    # its parent's turn): nothing new is spawned for a turn that has ended.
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
    state = leftover_ended(state, status)

    # The turn held for it (`stop_leftover/1`) starts now.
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
  # aside) is neither its turn's nor the meter's (`record_usage/3`).
  defp notification(
         "thread/tokenUsage/updated",
         %{"turnId" => native, "tokenUsage" => %{"last" => %{"totalTokens" => used}}} = params,
         state
       )
       when is_binary(native) and is_integer(used),
       do: record_usage(state, params, "provider-turn:codex:#{native}")

  # An image Codex generates joins its turn's reply, also one it finishes after
  # the turn ended (`HalC2.Codex.GeneratedImages`), and shows as a tool call with its
  # prompt that ends with the image, its failure or its cancellation (upstream
  # 5be6bc99): the reply its images make is an item of its own, so it replaces no row.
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
          |> image_row(turn_id, item)
          |> GeneratedImages.started(turn_id, item["id"])

        "completed" ->
          state
          |> flush()
          |> image_row(turn_id, item)
          |> hear_image(turn_id, item)
          |> GeneratedImages.completed(turn_id, item)
      end
    else
      state
    end
  end

  # An MCP server that failed to start says so in the thread (upstream #34771), now
  # if a turn is under way, else when the next one starts; one that starts later
  # is forgotten, so failing again says so again.
  defp notification("mcpServer/startupStatus/updated", %{"name" => name} = params, state)
       when is_binary(name) do
    failures = Map.get(state, :mcp_failures, %{})

    failures =
      if params["status"] == "failed" do
        error = if is_binary(params["error"]), do: String.trim(params["error"]), else: ""
        error = if error == "", do: "MCP server #{name} failed to start.", else: error
        Map.put_new(failures, name, %{error: error, shown: false})
      else
        Map.delete(failures, name)
      end

    state |> Map.put(:mcp_failures, failures) |> mcp_notices()
  end

  # Between a goal's turns, Codex's reports of the turn that ended are not the next one's.
  defp notification(_method, _params, %{turn: %{native_turn_id: nil}, goal_hold: hold} = state)
       when hold != nil,
       do: state

  # Nor, while an overloaded turn waits to be retried, are the failed turn's.
  defp notification(
         _method,
         _params,
         %{turn: %{native_turn_id: nil}, overload: %{hold: hold}} = state
       )
       when hold != nil,
       do: state

  # Nor are the left-over turn's reports the turn held for it (`stop_leftover/1`), which
  # has not started: everything above (its end, background commands, subagents) lands.
  defp notification(_method, _params, %{turn: %{}, leftover: %{hold: _}} = state), do: state

  # Between turns, everything above (background commands, memory threads,
  # subagents and images) still lands; a turn's own notifications need its turn.
  defp notification(_method, _params, %{turn: nil} = state), do: state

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

  defp notification(
         "item/started",
         %{"item" => %{"type" => "webSearch", "id" => native} = item},
         state
       ),
       do: ensure_item(state, native, :web, %{"patterns" => web_patterns(item)})

  defp notification("item/started", %{"item" => %{"type" => type, "id" => native} = item}, state)
       when type in ["mcpToolCall", "dynamicToolCall"] do
    state = ensure_item(state, native, :tool, tool_fields(item))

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

  # A new summary section starts its own paragraph; with `concurrent_reasoning_summaries`
  # each section comes whole, one delta after its part (`config/2`).
  defp notification(
         "item/reasoning/summaryPartAdded",
         %{"itemId" => native, "summaryIndex" => index},
         state
       )
       when is_integer(index) and index > 0,
       do: state |> ensure_item(native, :reasoning) |> buffer(native, "text", "\n\n")

  defp notification("item/reasoning/" <> _, %{"itemId" => native, "delta" => delta}, state),
    do: state |> ensure_item(native, :reasoning) |> buffer(native, "text", delta)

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

  defp notification(
         "item/completed",
         %{"threadId" => thread, "item" => %{"type" => "contextCompaction"} = item},
         %{native_thread_id: thread} = state
       ) do
    # Context put back into the running turn fills it again, and Codex compacts again,
    # without end: it goes back once the turn has ended (`turn/completed`).
    state = if state.turn, do: Map.put(state, :context_lost, true), else: restore_now(state)
    complete_item(flush(state), item)
  end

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
       do: record_usage(state, params, Map.get(state.turn.ids, :provider_turn))

  defp notification("error", %{"error" => error} = params, state) do
    cond do
      params["willRetry"] == true ->
        retry_item(state, error)

      # A used-up ChatGPT sharing allowance arrives as a disconnect: it is a
      # usage limit with no reset of its own, not a failed turn.
      sharing_limit?(error) ->
        state
        |> Map.put(:sharing_limit, true)
        |> Map.put(:failure, sharing_failure(error))

      # A structured `usage_limit` failure, as Claude's: the thread reads its error class
      # and reset from it, and its queue waits (`TurnWriter.finish/3`).
      usage_limit_error?(error) ->
        %{state | failure: usage_limit_failure(state, error)}

      true ->
        state
        |> Map.put(:failure, terminal_failure(error))
        |> Map.put(:error_code, error_code(error["codexErrorInfo"]))
    end
  end

  defp notification(
         "turn/completed",
         %{"turn" => %{"id" => id}},
         %{turn: %{native_turn_id: own}} = state
       )
       when is_binary(own) and id != own,
       do: state

  # A hook that stopped the turn on purpose says why (upstream #27399): the turn, if
  # Codex then ends it as interrupted, reads as stopped with that reason rather than
  # "Stopped by the provider". Any event name counts, newer ones too (#35885).
  defp notification(
         "hook/completed",
         %{"turnId" => turn_id, "run" => %{"status" => "stopped"} = run},
         %{turn: %{native_turn_id: turn_id} = turn} = state
       )
       when is_binary(turn_id) do
    case hook_stop_reason(run) do
      nil -> state
      reason -> %{state | turn: Map.put(turn, :stop_reason, reason)}
    end
  end

  defp notification("turn/completed", %{"turn" => turn}, state) do
    state = if Map.get(state, :context_lost), do: restore_now(state), else: state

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

    if overload_retry?(state, status, turn) do
      overloaded(state, turn)
    else
      {state, failure} =
        cond do
          state.failure ->
            {state, state.failure}

          sharing_limit?(turn["error"] || %{}) ->
            {Map.put(state, :sharing_limit, true), sharing_failure(turn["error"])}

          is_map(turn["error"]) and usage_limit_error?(turn["error"]) ->
            {state, usage_limit_failure(state, turn["error"])}

          is_map(turn["error"]) ->
            {state, terminal_failure(turn["error"])}

          turn["error"] ->
            {state, error_text(turn["error"])}

          true ->
            {state, nil}
        end

      turn_ended(state, status, failure)
    end
  end

  defp notification(_method, _params, state), do: state

  # The reset comes from Codex's rate-limit snapshot, or, when a proxy strips that, from
  # the reset time Codex wrote into the error in its own zone (`HalC2.Codex.ResetText`).
  defp usage_limit_failure(state, error) do
    snapshot = Map.get(state, :rate_limits)
    at = DateTime.utc_now()
    message = usage_limit_message(snapshot, at)

    case usage_limit_reset(snapshot, at) do
      nil ->
        text = Enum.join([error["message"], error["additionalDetails"]], " ")
        reset = HalC2.Codex.ResetText.reset_at(text, at, HalC2.Codex.ResetText.zone())

        message =
          case reset && DateTime.from_iso8601(reset) do
            {:ok, resets, _} ->
              String.replace_prefix(
                message,
                "Codex usage limit reached.",
                "Codex usage limit reached. The limit resets in #{wait_text(DateTime.diff(resets, at, :millisecond))}."
              )

            _ ->
              message
          end

        usage_limit_map(error, message, reset)

      reset ->
        usage_limit_map(error, message, reset)
    end
  end

  defp usage_limit_map(error, message, reset) do
    %{
      "class" => "usage_limit",
      "message" => message,
      "code" => error_code(error["codexErrorInfo"]),
      "retryable" => nil,
      "resetAt" => reset
    }
  end

  # The MCP servers that failed to start and the thread has not been told of yet, each
  # a notice in the turn under way.
  defp mcp_notices(%{turn: %{native_turn_id: turn_id}} = state) when is_binary(turn_id) do
    Enum.reduce(Map.get(state, :mcp_failures, %{}), state, fn
      {name, %{shown: false, error: error} = failure}, state ->
        native = "mcp-startup-failed:#{turn_id}:#{name}"

        state
        |> ensure_item(native, :notice, %{
          "title" => "MCP server #{name} failed to start",
          "message" => error
        })
        |> finish_item(native, "completed", & &1)
        |> Map.update!(:mcp_failures, &Map.put(&1, name, %{failure | shown: true}))

      _, state ->
        state
    end)
  end

  defp mcp_notices(state), do: state

  defp hook_stop_reason(run) do
    stops =
      for %{"kind" => "stop", "text" => text} <- List.wrap(run["entries"]),
          is_binary(text),
          String.trim(text) != "",
          do: String.trim(text)

    event = if is_binary(run["eventName"]), do: run["eventName"], else: "unknown"
    source = if is_binary(run["source"]) and run["source"] != "", do: " (#{run["source"]})"

    if stops != [], do: "#{event} hook#{source}: #{Enum.join(stops, "\n")}"
  end

  # Whether a notification is of the turn under way, as the notification clauses that drop
  # the others have it: none is between turns or a goal's turns, nor another turn's item.
  defp this_turn?(_params, %{turn: nil}), do: false

  defp this_turn?(_params, %{turn: %{native_turn_id: nil}, goal_hold: hold}) when hold != nil,
    do: false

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
  # started it) says nothing of the provider thread's.
  defp record_usage(state, %{"tokenUsage" => %{"last" => last} = usage} = params, turn) do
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

    if params["threadId"] in [nil, state.native_thread_id],
      do: put_usage(state, turn, snapshot),
      else: state
  end

  defp put_usage(state, turn, snapshot) do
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
            &Map.put(&1, "tokenUsage", Map.put(snapshot, "updatedAt", Entities.now()))
          )
      ]
    end)

    state
  end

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
  defp retry_item(state, error) do
    native = "terminal-failure:#{state.turn.ids.provider_turn}"
    message = error["message"] || "Codex is retrying a failed request"
    code = error_code(error["codexErrorInfo"])

    failure = %{
      "class" =>
        cond do
          code in ["usageLimitExceeded", "rateLimitExceeded"] -> "usage_limit"
          String.starts_with?(code || "", ["http", "responseStream"]) -> "transport_error"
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

              nil ->
                # No count of its own ("waiting for network"): the earlier limit no
                # longer holds, so none is shown.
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

    retry_stall(state, error, failure)
  end

  # Codex can announce a retry and then send nothing more (upstream #33130); a retry
  # that recovers resumes within about 75 seconds. Ten minutes of silence after the
  # notice fails the turn as the retry would have: out of usage for a 429.
  defp retry_stall(state, error, failure) do
    token = System.unique_integer([:positive])

    Process.send_after(
      self(),
      {:retry_stall, token},
      Application.get_env(:hal_c2, :codex_retry_silence_ms, 600_000)
    )

    Map.put(state, :retry_stall, %{token: token, error: error, failure: failure})
  end

  defp stalled_retry(%{turn: %{native_turn_id: native}, retry_stall: stall} = state) do
    if is_binary(native), do: interrupt_unwaited(state, state.native_thread_id, native)

    failure =
      if usage_limit_error?(stall.error),
        do: usage_limit_failure(state, stall.error),
        else: Map.put(stall.failure, "retryable", false)

    end_turn(%{state | retry_stall: nil}, "failed", failure)
  end

  # A turn an earlier stop left running (`state.leftover`) is stopped before the
  # next one starts, so Codex never runs two turns of the thread at once. Codex's
  # answer to the stop is not its end: the next turn is held until Codex reports the
  # left-over one ended (`turn/completed`), and fails if it has not by the stop's
  # deadline (`{:leftover_deadline, _}`), the turn still left over for the one after.
  # One that cannot be stopped (the app-server does not answer) fails the next at once.
  defp stop_leftover(%{leftover: %{turn: turn_id, thread: thread}, conn: conn} = state)
       when conn != nil do
    reply =
      try do
        Connection.call(
          conn,
          "turn/interrupt",
          %{"threadId" => thread, "turnId" => turn_id},
          5_000
        )
      catch
        :exit, reason -> {:error, reason}
      end

    case reply do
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

  defp held?(state), do: match?(%{turn: %{}, leftover: %{hold: _}}, state)

  # The turn of a stop Codex left unanswered ends interrupted, left over
  # (`{:interrupt_deadline, _}`).
  defp settle_unanswered(state, turn_id) do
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

  # The held run is the runtime's from here, so its crash ends the run (TurnWatch).
  defp hold_for_leftover(state) do
    TurnWatch.claim(state.thread_id, state.turn.ids.run)
    hold = make_ref()
    deadline = Application.get_env(:hal_c2, :codex_interrupt_deadline_ms, 10_000)
    Process.send_after(self(), {:leftover_deadline, hold}, deadline)
    %{state | leftover: Map.put(state.leftover, :hold, hold)}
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
  defp end_turn(state, status, failure, stream \\ :open) do
    state = flush(state)

    state =
      Enum.reduce(Map.keys(state.requests), state, &resolve_request(&2, &1, nil, "cancelled"))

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
    # report (`notification("account/rateLimits/updated", ...)`).
    state =
      case failure do
        %{"class" => "usage_limit", "resetAt" => nil} ->
          # A sharing limit has no reset of its own: an ordinary usage
          # window's reset reported later is not taken as its.
          if Map.get(state, :sharing_limit) do
            state
          else
            item =
              HalC2.Orchestration.TurnWriter.item_id(
                state.turn.ids,
                "terminal-failure:#{Map.get(state.turn.ids, :provider_turn, state.turn.ids.run)}"
              )

            Map.put(state, :usage_failure, %{item: item})
          end

        _ ->
          state
      end

    state = hear_unfinished_images(state)
    state = GeneratedImages.turn_ended(state, status, stream)
    state = state |> settle_searches(status) |> close_open_items(status)
    finish(state, status, failure)

    state
    |> Map.merge(%{
      turn: nil,
      items: %{},
      requests: %{},
      interrupting: nil,
      goal_hold: nil,
      overload: nil,
      retry_stall: nil
    })
    |> Map.put(:last_turn_status, status)
  end

  # Anything more of the turn from Codex means its retry is not stalled.
  defp unstalled(%{retry_stall: %{}} = state, "item/" <> _), do: %{state | retry_stall: nil}
  defp unstalled(%{retry_stall: %{}} = state, "turn/" <> _), do: %{state | retry_stall: nil}
  defp unstalled(state, _method), do: state

  # A connection that failed with no HTTP status is a transport error (upstream
  # #30639); any other failure is Codex's text. A 429 is a usage limit before either.
  @transport_codes ~w(responseStreamDisconnected responseStreamConnectionFailed httpConnectionFailed)

  defp terminal_failure(%{"codexErrorInfo" => %{} = info} = error) do
    code = Enum.find(@transport_codes, &Map.has_key?(info, &1))

    if code != nil and transport_status(info[code]) == nil,
      do: %{
        "class" => "transport_error",
        "message" => error_text(error),
        "code" => code,
        "retryable" => true
      },
      else: error_text(error)
  end

  defp terminal_failure(error), do: error_text(error)

  defp transport_status(%{"httpStatusCode" => status}), do: status
  defp transport_status(_detail), do: nil

  # --- Codex overloaded ---------------------------------------------------------------
  #
  # Codex can end a turn with `serverOverloaded` without retrying it (upstream #25611).
  # The run stays running and the turn is retried in the same conversation with no
  # input, so the user's message is not sent twice: up to five times, waiting 2, 4, 8,
  # 16 and 30 seconds. Stop while it waits ends the run; a steer goes with the retry.
  # One item shows the retries, closed with the run.

  @overload_retries 5

  defp overload_retry?(state, "failed", turn) do
    code =
      case turn["error"] do
        %{"codexErrorInfo" => info} -> error_code(info)
        _ -> nil
      end || Map.get(state, :error_code)

    attempt =
      case Map.get(state, :overload) do
        %{attempt: attempt} -> attempt
        _ -> 0
      end

    code == "serverOverloaded" and attempt < @overload_retries and not state.stopped and
      Map.get(state, :interrupting) == nil and state.goal_hold == nil and
      Map.has_key?(state.turn.ids, :provider_turn) and
      String.downcase(String.trim(state.turn.text || "")) != "/compact"
  end

  defp overload_retry?(_state, _status, _turn), do: false

  defp overload_delay(attempt), do: min(2_000 * 2 ** (attempt - 1), 30_000)

  # Test runs drive the retry themselves (`{:overload_retry, hold}`).
  defp arm_overload_retry(hold, delay) do
    if Application.get_env(:hal_c2, :codex_overload_retry_timer, :timer) == :timer,
      do: Process.send_after(self(), {:overload_retry, hold}, delay)

    :ok
  end

  # Settles the overloaded provider turn as failed and holds the run for its retry.
  defp overloaded(state, failed) do
    previous = Map.get(state, :overload) || %{}
    attempt = Map.get(previous, :attempt, 0) + 1
    delay = overload_delay(attempt)
    hold = System.unique_integer([:positive])
    native = Map.get(previous, :item) || "overload-retry:#{state.turn.ids.provider_turn}"

    message =
      case state.failure do
        text when is_binary(text) -> text
        _ -> (is_map(failed["error"]) && error_text(failed["error"])) || "Codex is overloaded"
      end

    state = flush(state)

    state =
      Enum.reduce(Map.keys(state.requests), state, &resolve_request(&2, &1, nil, "cancelled"))

    # The failed turn's items end with it; the retry item goes on with the run.
    {retry, items} = Map.pop(state.items, native)

    state =
      %{state | items: items, requests: %{}}
      |> to_background()
      |> to_persistent()
      |> close_open_items("failed")
      |> Map.put(:items, if(retry, do: %{native => retry}, else: %{}))

    failure = %{
      "class" => "provider_error",
      "message" => message,
      "code" => "serverOverloaded",
      "retryable" => true
    }

    state =
      ensure_item(state, native, :error, %{"title" => "Provider retry", "failure" => failure})

    %{ids: ids} = turn = state.turn
    %{id: item_id} = state.items[native]
    at = Entities.now()

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "turn-item", item_id, fn item ->
          Map.merge(item, %{
            "failure" => failure,
            "retry" => %{
              "attempt" => attempt,
              "maxAttempts" => @overload_retries,
              "retryDelayMs" => delay
            },
            "updatedAt" => at
          })
        end),
        HalC2.StreamState.get(stream, "provider-turn")[ids.provider_turn] &&
          Orchestration.upsert(
            stream,
            "provider-turn",
            ids.provider_turn,
            &Map.merge(&1, %{"status" => "failed", "completedAt" => at})
          )
      ]
    end)

    arm_overload_retry(hold, delay)

    overload =
      %{attempt: attempt, delay: delay, item: native, hold: hold, steers: []}

    %{
      state
      | turn: %{turn | ids: Map.delete(ids, :provider_turn), native_turn_id: nil},
        overload: overload,
        failure: nil,
        error_code: nil
    }
  end

  # Starts the retry: the conversation goes on with no input, or with what the user
  # steered while it waited, as the run's next provider turn.
  defp retry_overloaded(%{turn: turn, overload: overload} = state) do
    steers = overload.steers

    retry =
      Map.merge(turn, %{
        text: Enum.map_join(steers, "\n\n", &(Map.get(&1, :text) || "")),
        attachments: Enum.flat_map(steers, &Map.get(&1, :attachments, []))
      })

    state = %{state | overload: Map.put(overload, :hold, nil)}

    case start_native_turn(state, retry) do
      {:ok, native, state} ->
        adopt_retry_turn(state, native)

      {:error, reason, state} ->
        end_turn(%{state | overload: nil}, "failed", rpc_message(reason))
    end
  end

  defp adopt_retry_turn(state, native) do
    %{ids: ids} = turn = state.turn
    ids = Map.put(ids, :provider_turn, "provider-turn:codex:#{native}")
    at = Entities.now()

    commit_active(state, ids.run, fn stream ->
      [
        Orchestration.create(
          "provider-turn",
          ids.provider_turn,
          Entities.provider_turn(ids, native, turn.run_ordinal, at)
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
        Map.merge(state, %{
          turn: %{turn | ids: ids, native_turn_id: native},
          last_turn: native,
          failure: nil,
          running: %{},
          file_changes: %{},
          final_first: nil,
          finals: %{},
          final_texts: %{},
          suppressed: %{},
          commentary: %{}
        })

      # The run ended meanwhile (its thread was deleted): nothing watches the retry.
      :ended ->
        interrupt_unwaited(state, state.native_thread_id, native)
        %{state | turn: nil, overload: nil, items: %{}}
    end
  end

  # A web search Codex never reported the outcome of did not fail a turn that
  # completed: it reads as cancelled (upstream #32177). A failed or interrupted
  # turn's share its status, as its other open items do.
  # A delegated child whose result its caller has is archived in Codex as it unloads, so
  # finished children do not pile up in Codex's own recent conversations (upstream
  # #34829). Resuming it later unarchives it (`fork_call/3`, `ensure_native_thread/2`).
  # One whose result has not reached its caller is only unloaded; a failed archive too.
  defp archive_delivered_child(%{native_thread_id: native, conn: conn} = state)
       when is_binary(native) and conn != nil do
    if HalC2.Orchestration.Delegation.delivered_child?(state.thread_id) do
      try do
        case Connection.call(conn, "thread/archive", %{"threadId" => native}, 5_000) do
          {:ok, _} -> :ok
          other -> Logger.warning("Codex did not archive #{native}: #{inspect(other)}")
        end
      catch
        :exit, reason -> Logger.warning("Codex did not archive #{native}: #{inspect(reason)}")
      end
    end
  end

  defp archive_delivered_child(_state), do: :ok

  defp settle_searches(state, "completed") do
    searches = for {native, %{kind: :web} = item} <- state.items, into: %{}, do: {native, item}
    if searches != %{}, do: close_open_items(%{state | items: searches}, "cancelled")
    settle_images(state)
  end

  defp settle_searches(state, _status), do: settle_images(state)

  # An image the turn ends still generating reads as cancelled with its prompt; plugins
  # heard it already (`hear_unfinished_images/1`). One that arrives later reopens it.
  defp settle_images(state) do
    for {native, %{image: true, id: id}} <- state.items,
        match?(%{"status" => "running"}, HalC2.Streams.get(state.thread_id, "turn-item", id)),
        reduce: state do
      state -> finish_item(state, native, "cancelled", & &1)
    end
  end

  # --- Codex goals ------------------------------------------------------------------
  #
  # `/goal` drives Codex's own goal (`HalC2.Codex.Goals`; upstream CodexAdapterV2's
  # runGoalCommand). While a goal is active Codex starts a turn of its own for it a
  # moment after each one ends: those turns are the same run, which stays Working
  # until the goal stops being active, or Codex does not go on within the grace.

  # The run Codex works toward an active goal in while one of its turns runs, unless
  # the user stopped it. Between the goal's turns there is no turn to steer into.
  defp goal_run(%{
         turn: %{ids: %{run: run}, native_turn_id: turn},
         stopped: false,
         goal_stop: false,
         goal: goal
       })
       when is_binary(turn) do
    if Goals.active?(goal), do: run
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
    # Looking at the goal leaves it to resume on the wake; any other command decides it.
    state = if command == :show, do: state, else: %{state | goal_wake: false}

    with {:ok, state} <- goal_allowed(state, command),
         {:ok, state} <- version_gate(state, turn),
         {:ok, state} <- connect(state, turn),
         {:ok, state, turn} <- open_thread(state, turn),
         :ok <- unstopped(state, turn),
         {:ok, got} <- goal_call(state, "thread/goal/get", %{}) do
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
        with {:ok, got} <- goal_call(state, "thread/goal/set", %{"status" => "active"}) do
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
      mark = goal_mark()

      case goal_call(state, "thread/goal/set", %{"status" => "active"}) do
        {:ok, got} ->
          {:ok, state |> drop_goal_reports(mark) |> put_goal(Goals.from_codex(got["goal"]))}

        {:error, reason, state} ->
          Logger.warning("codex goal not activated: #{inspect(reason)}")
          {:ok, state}
      end
    end
  end

  defp goal_call(state, method, params) do
    case Connection.call(state.conn, method, Map.put(params, "threadId", state.native_thread_id)) do
      {:ok, result} when is_map(result) -> {:ok, result}
      {:ok, _result} -> {:ok, %{}}
      {:error, :closed} -> {:error, :closed, state}
      {:error, reason} -> {:error, rpc_message(reason), state}
    end
  end

  # A goal command's run, which no Codex turn of its own carries: it has no provider
  # turn until Codex starts one for the goal (`adopt_goal_turn/2`).
  defp goal_run_started(state, %{ids: ids} = turn) do
    at = Entities.now()
    turn = Map.merge(turn, %{ids: Map.delete(ids, :provider_turn), native_turn_id: nil})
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
          &Map.merge(&1, %{"status" => "running", "startedAt" => at})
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
          &Map.merge(&1, %{
            "status" => "active",
            "nativeThreadRef" => Entities.provider_ref(state.native_thread_id),
            "updatedAt" => at
          })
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

    %{state | goal: goal}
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
    cond do
      status != "completed" or failure != nil or not Goals.active?(state.goal) or state.stopped ->
        end_turn(state, status, failure)

      HalC2.Orchestration.Delegation.wake_pending?(state.thread_id) ->
        wait_for_wake(state)

      true ->
        hold_for_goal(state)
    end
  end

  # A task this thread delegated will wake it with its result: until then Codex would
  # only go on to say the task still runs, turn after turn (upstream #34898). The goal
  # pauses and the run ends, so a turn Codex starts for it meanwhile is stopped, and
  # the next turn, the wake's, resumes it (`resume_after_wake/1`).
  defp wait_for_wake(state) do
    state = pause_goal(state)
    state = %{state | goal_wake: state.goal["status"] == "paused"}
    end_turn(state, "completed", nil)
  end

  # The turn after a goal paused for a delegated task's wake works toward it again.
  defp resume_after_wake(%{goal_wake: true, turn: %{}, goal: %{"status" => "paused"}} = state) do
    state = %{state | goal_wake: false}

    case goal_call(state, "thread/goal/set", %{"status" => "active"}) do
      {:ok, got} ->
        put_goal(state, Goals.from_codex(got["goal"]))

      {:error, reason, state} ->
        Logger.warning("codex goal not resumed after its wake: #{inspect(reason)}")
        state
    end
  end

  defp resume_after_wake(state), do: state

  # Settles the turn as `end_turn/3` would a completed one, but leaves its run
  # running for the next (`adopt_goal_turn/2`).
  defp hold_for_goal(state) do
    state = flush(state)

    state =
      Enum.reduce(Map.keys(state.requests), state, &resolve_request(&2, &1, nil, "cancelled"))

    state =
      state
      |> to_background()
      |> to_persistent()
      |> settle_searches("completed")
      |> close_open_items("completed")

    %{ids: ids} = turn = state.turn
    at = Entities.now()

    # As the run's end would leave it: the run may end before Codex starts another turn.
    commit(state, fn stream ->
      done = %{"status" => "completed", "completedAt" => at}

      [
        HalC2.StreamState.get(stream, "provider-turn")[ids.provider_turn] &&
          Orchestration.upsert(stream, "provider-turn", ids.provider_turn, &Map.merge(&1, done))
      ]
    end)

    turn = %{turn | ids: Map.delete(ids, :provider_turn), native_turn_id: nil}
    state = provider_turn_completed(%{state | turn: turn, items: %{}, requests: %{}}, ids.run)
    wait_for_goal_turn(state)
  end

  # A provider turn completed for a run the store failed (`HalC2.Orchestration.Unrecorded`)
  # reads as completed, however the run ends after.
  defp provider_turn_completed(%{unrecorded: %{run: run, provider_turn: :pending}} = state, run),
    do: put_in(state.unrecorded.provider_turn, "completed")

  defp provider_turn_completed(state, _run), do: state

  defp wait_for_goal_turn(state) do
    hold = System.unique_integer([:positive])
    Process.send_after(self(), {:goal_grace, hold}, goal_grace_ms())
    %{state | goal_hold: hold}
  end

  # Codex's next turn for the goal: the run's next provider turn.
  defp adopt_goal_turn(state, native) do
    %{ids: ids} = turn = state.turn
    ids = Map.put(ids, :provider_turn, "provider-turn:codex:#{native}")
    at = Entities.now()

    commit_active(state, ids.run, fn stream ->
      [
        Orchestration.create(
          "provider-turn",
          ids.provider_turn,
          Entities.provider_turn(ids, native, turn.run_ordinal, at)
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
        Map.merge(state, %{
          turn: %{turn | ids: ids, native_turn_id: native},
          goal_hold: nil,
          last_turn: native,
          failure: nil,
          running: %{},
          file_changes: %{},
          final_first: nil,
          finals: %{},
          final_texts: %{},
          suppressed: %{},
          commentary: %{}
        })

      # The run ended meanwhile (its thread was deleted): nothing watches the turn.
      :ended ->
        stop_goal_turn(%{state | turn: nil, goal_hold: nil}, native)
    end
  end

  # Codex did not go on with the goal within the grace: the run ends, and the goal
  # is paused so Codex does not go on later with nothing watching.
  defp goal_grace_over(state) do
    state = state |> pause_goal() |> Map.merge(%{goal_hold: nil, goal_stop: true})
    end_turn(state, "completed", nil)
  end

  # A turn Codex starts for a goal no run waits on is stopped, the goal paused.
  defp stop_goal_turn(state, native) do
    state = pause_goal(state)
    interrupt_unwaited(state, state.native_thread_id, native)
    state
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

  # Pauses an active goal, so Codex starts no more turns for it; one it starts
  # before it hears of the pause is stopped (`goal_stop`).
  defp pause_goal(%{goal: %{"status" => "active"}, conn: conn} = state) when conn != nil do
    state = %{state | goal_stop: true}
    params = %{"threadId" => state.native_thread_id, "status" => "paused"}

    case safe_call(conn, "thread/goal/set", params) do
      {:ok, %{"goal" => goal}} ->
        put_goal(state, Goals.from_codex(goal))

      other ->
        Logger.warning("codex goal not paused: #{inspect(other)}")
        state
    end
  end

  defp pause_goal(state), do: state

  defp safe_call(conn, method, params) do
    Connection.call(conn, method, params, 10_000)
  catch
    :exit, reason -> {:error, reason}
  end

  # What a native subagent is running now, on its row while it runs.
  defp live_progress(entry, text) when is_binary(text) and text != "" do
    sub = HalC2.Orchestration.NativeSubagent.progress(entry.sub, text)
    Map.put(%{entry | sub: sub}, :progress, text)
  end

  defp live_progress(entry, _text), do: entry

  # A subagent that ends no longer shows what it was running.
  defp finish_subagent(entry, status, result) do
    if entry[:progress], do: HalC2.Orchestration.NativeSubagent.progress(entry.sub, nil)
    HalC2.Orchestration.NativeSubagent.finish(entry.sub, status, result)
  end

  # Ends every subagent still running, each in its own thread; ones that had
  # already ended keep how they ended.
  defp finish_subagents(state, status) do
    subagents =
      for {thread, entry} <- Map.get(state, :subagents, %{}), into: %{} do
        if entry.done do
          {thread, entry}
        else
          sub = finish_subagent(entry, status, entry[:final])
          {thread, %{entry | sub: sub, done: true}}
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
  defp options_picked(turn), do: Map.get(turn, :options, %{})

  defp selected_options(state, turn) do
    options = options_picked(turn)
    tier = options["serviceTier"] || if(options["fastMode"] == true, do: "fast")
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

    # Every turn names its cyber access program: Codex does not take leaving it out
    # as Standard, and keeps none from turn to turn here (upstream #27928).
    program =
      HalC2.Codex.Provider.cyber_access_program(
        Entities.instance(turn.ids),
        turn.model,
        options_picked(turn)["cyberAccessProgram"]
      )

    options = if program, do: Map.put(options, "cyberAccessProgram", program), else: options
    {options, state}
  end

  defp error_code(code) when is_binary(code), do: code
  defp error_code(%{} = info) when map_size(info) > 0, do: info |> Map.keys() |> hd()
  defp error_code(_), do: nil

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

  # The used-up window that resets last: `{ms to wait, kind, resetsAt}`.
  defp used_up_window(snapshot, at) do
    (snapshot || %{})
    |> HalC2.ProviderUsageLimits.Codex.windows()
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
    background =
      for {native, process} <- state.running,
          item = state.items[native],
          into: state.background,
          do: {native, %{item: item, process: process}}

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
    # Codex does not hear of it by itself: the thread tells it, after any running turn.
    # One HAL-C2 stopped on purpose (`stopping/2`) did not crash, and is not news.
    unless entry[:stopped], do: wake(state, item)
    %{state | background: background}
  end

  # A turn telling Codex that a command it left in the background ended
  # (apps/server CodexAdapterV2.ts). It waits for the running turn to end, but a goal's
  # run ends only with the goal, so while Codex works toward one it is steered into the
  # run (upstream #33268); the engine queues it still when the run cannot take it.
  defp wake(state, item) do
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
      instance: state.conn_instance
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

  # Stops every background command, and ends its item as `status`. One whose terminal
  # Codex keeps running stays, and `end_background/3` returns why.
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
            end_item(state, item.id, item.node, status)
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
          |> finish_item(native, command_status(item), &Map.merge(&1, fields))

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
    fields =
      item
      |> tool_fields()
      |> HalC2.Codex.ToolImages.store(state.thread_id, item)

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

  # Plugins hear a generated image in the turn that made it; one finished after its turn
  # ended is heard by none, as the turn's other late reports are: they heard it as the
  # turn ended (`hear_unfinished_images/1`).
  defp hear_image(%{turn: %{native_turn_id: turn_id}} = state, turn_id, item),
    do: complete_item(state, item)

  defp hear_image(state, _turn_id, _item), do: state

  # An image's tool row: opened in the turn that generates it, and ended with how the
  # image ended, also once its turn has (a late image reopens the row it cancelled).
  defp image_row(state, turn_id, %{"id" => native} = item) do
    done? = item["status"] != "inProgress" and item["status"] != nil

    case state do
      %{turn: %{native_turn_id: ^turn_id}} when not done? ->
        if Map.has_key?(state.items, native) do
          state
        else
          state
          |> ensure_item(native, :tool, image_fields(item))
          |> then(&put_in(&1.items[native][:image], true))
        end

      %{turn: %{native_turn_id: ^turn_id}} ->
        state = ensure_item(state, native, :tool, image_fields(item))
        status = if image_failure(item), do: "failed", else: "completed"

        finish_item(state, native, status, &Map.merge(&1, image_fields(item, status)))

      _ ->
        late_image_row(state, turn_id, item)
    end
  end

  defp late_image_row(state, turn_id, %{"id" => native} = item) do
    case get_in(Map.get(state, :images, %{}), [turn_id, :ids]) do
      nil ->
        state

      ids ->
        status = if image_failure(item), do: "failed", else: "completed"
        id = HalC2.Orchestration.TurnWriter.item_id(ids, native)
        at = Entities.now()

        commit(state, fn stream ->
          [
            HalC2.StreamState.get(stream, "turn-item")[id] &&
              Orchestration.upsert(
                stream,
                "turn-item",
                id,
                &Map.merge(&1, Map.merge(image_fields(item, status), %{"updatedAt" => at}))
              )
          ]
        end)

        state
    end
  end

  defp image_fields(item) do
    input =
      %{
        "prompt" => item["revisedPrompt"],
        "transparent_background" => item["transparentBackground"]
      }
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    %{"title" => "Generate image", "toolName" => "image_gen.imagegen", "input" => input}
  end

  defp image_fields(item, status) do
    output =
      %{
        "status" => status,
        "savedPath" => item["savedPath"],
        "fileId" => item["fileId"],
        "failure" => image_failure(item)
      }
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    item |> image_fields() |> Map.merge(%{"status" => status, "output" => output})
  end

  defp image_failure(%{"failure" => %{"message" => message}}) when is_binary(message), do: message

  defp image_failure(%{"failure" => failure}) when is_binary(failure) and failure != "",
    do: failure

  defp image_failure(%{"status" => "failed"}), do: "Image generation failed."
  defp image_failure(_item), do: nil

  # The images the turn ends still generating: plugins hear each as the turn's, still
  # `inProgress`, before the turn ends, for it used Codex's image tool whether or not
  # the image ever arrives.
  defp hear_unfinished_images(state) do
    for native <- GeneratedImages.generating(state) do
      heard = unshown_item(state.turn.ids, %{"type" => "imageGeneration", "id" => native})
      observe_item(state, "inProgress", %{heard | "status" => "inProgress"})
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
  # file's diff, as the clients render that one string. None for a change with no files.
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

    %{"fileName" => hd(details)["path"], "diffStr" => diff, "changes" => details}
  end

  # Codex sends each change's `diff` without file headers: bare `@@` hunks for
  # an update, the file's content for an add or delete. The clients split a
  # multi-file diff on its `diff --git` lines and read each file's paths from
  # `---`/`+++`, so every change gets those headers (`/dev/null` for the side
  # an add or delete has none of) and its content becomes a `+`/`-` hunk.
  defp file_diff(change, detail) do
    raw = if is_binary(change["diff"]), do: change["diff"], else: ""
    path = detail["path"]
    old = detail["oldPath"] || path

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
      diff --git a/#{old} b/#{path}
      --- #{if detail["operation"] == "add", do: "/dev/null", else: "a/" <> old}
      +++ #{if detail["operation"] == "delete", do: "/dev/null", else: "b/" <> path}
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
  # turn ended, so nothing a notification is dropped for below hides it.
  defp spent(state, params) do
    with true <- Map.get(state, :sandboxed) || match?(%{sandbox: true}, state.turn),
         %{"total" => %{"totalTokens" => total}} when is_integer(total) <-
           params["tokenUsage"] do
      HalC2.OpenShell.Review.spent(state.thread_id, params["threadId"] || "main", total)
    else
      _ -> :ok
    end
  end

  defp spawned(state, %{"tool" => "spawnAgent", "id" => id} = item) do
    known = Map.get(state, :subagents, %{})

    subagents =
      for thread <- item["receiverThreadIds"] || [],
          is_binary(thread) and not is_map_key(known, thread),
          into: known do
        sub =
          HalC2.Orchestration.NativeSubagent.start(state.turn.ids, "#{id}:#{thread}", %{
            "prompt" => item["prompt"] || "",
            "title" => nil,
            "model" => if(item["model"] in [nil, ""], do: nil, else: item["model"]),
            # Codex names each subagent's own effort; none named is none, not the parent's.
            "reasoningEffort" =>
              if(item["reasoningEffort"] in [nil, ""], do: nil, else: item["reasoningEffort"])
          })

        {thread, %{sub: sub, done: false}}
      end

    Map.put(state, :subagents, subagents)
  end

  defp spawned(state, _item), do: Map.put_new(state, :subagents, %{})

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
    {subagents, finished} =
      for {thread, agent} <- item["agentsStates"] || %{}, reduce: {state.subagents, []} do
        {subagents, finished} ->
          with %{done: false, sub: sub} = entry <- subagents[thread],
               status when is_binary(status) <- @agent_status[agent["status"]] do
            if status in ["pending", "running"] do
              sub = HalC2.Orchestration.NativeSubagent.show(sub, status)
              {Map.put(subagents, thread, %{entry | sub: sub}), finished}
            else
              sub =
                finish_subagent(
                  %{entry | sub: sub},
                  status,
                  agent["message"] || entry[:final]
                )

              finished =
                if status == "completed",
                  do: [agent["message"] || entry[:final] | finished],
                  else: finished

              {Map.put(subagents, thread, %{entry | sub: sub, done: true}), finished}
            end
          else
            _ -> {subagents, finished}
          end
      end

    %{state | subagents: subagents} |> wake_finished_subagents(finished)
  end

  # A subagent finishing after its parent's turn completed wakes the parent
  # with its result, as a finished background command does: the result would
  # otherwise sit unseen. Not after a stop or a failure, not while a turn is
  # already running (the result is that turn's), and not into a thread that is
  # itself a subagent (its own parent is told through its states).
  defp wake_finished_subagents(state, []), do: state

  defp wake_finished_subagents(state, finished) do
    if state.turn == nil and Map.get(state, :last_turn_status) == "completed" and
         not Map.get(state, :stopped) and not native_subagent_thread?(state) do
      for result <- finished do
        text =
          if result in [nil, ""],
            do: "A subagent finished.",
            else: "A subagent finished. Its result:\n\n#{result}"

        HalC2.Orchestration.Wake.deliver(state.thread_id, %{"text" => text},
          instance: state.conn_instance
        )
      end
    end

    state
  end

  defp native_subagent_thread?(state) do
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

    tool_fields("#{tool_server(item["server"])}.#{item["tool"]}", item["arguments"], output)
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

  # The waiting tools come from HAL-C2's direct-only server (`hal_c2_servers/1`) but are
  # HAL-C2's tools all the same: clients show a wait by the `hal-c2` name.
  defp tool_server("hal-c2-direct"), do: "hal-c2"
  defp tool_server(server), do: server

  defp tool_fields(name, input, nil), do: %{"toolName" => name, "input" => input}

  defp tool_fields(name, input, output),
    do: %{"toolName" => name, "input" => input, "output" => output}
end
