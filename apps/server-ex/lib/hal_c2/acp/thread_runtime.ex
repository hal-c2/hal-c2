defmodule HalC2.Acp.ThreadRuntime do
  @moduledoc """
  Runs one thread's turns on an Agent Client Protocol agent (OpenCode's
  `opencode acp`, a registry agent, or any other instance in `HalC2.Acp.instances/0`) and writes them into
  the thread's log.

  One agent process serves the thread: `initialize`, then `session/new`, or
  `session/resume` (else `session/load`) on the recorded session id when the
  thread already has one. Each message is a `session/prompt`, run off the process
  since it lasts the whole turn; its `session/update` notifications stream thoughts,
  answers, and tool calls into items. Permission requests become approvals, which
  full-access threads grant at once. Interrupt is `session/cancel`.

  OpenCode also serves its HTTP API (`HalC2.Acp.OpenCode`): each turn records the
  OpenCode message it began with, where a rewind or a fork cuts the session.

  Grok's background work outlives its turn: subagents it spawns in the background,
  and shells and monitors it starts as tasks (`BackgroundTaskStarted` and `Monitor`
  tool results, or a running tool `x.ai/task_backgrounded` names). They stay running,
  so the thread lists them as background work and the idle reaper keeps the process
  that runs them, until any of Grok's reports says they ended (`HalC2.Acp.GrokWork`).
  One that ends between turns wakes the thread. Stopping the thread, an interrupted or
  failed turn, or a rewind ends them and the agent process with them, since only that
  stops them; its exit or release ends them too. The other ACP agents finish their tools
  and subagents inside the turn.
  """

  use GenServer, restart: :temporary

  require Logger

  import HalC2.Acp.ClientPolicy, only: [contained?: 1]
  import HalC2.Acp.Elicitation, only: [is_request: 1, is_end: 1]
  import HalC2.Orchestration.TurnWriter, except: [flush: 1, flush: 2]

  alias HalC2.JsonRpc.Connection
  alias HalC2.ProviderEnding
  alias HalC2.Subprocess.Durable
  alias HalC2.Orchestration

  alias HalC2.Orchestration.{
    AppliedModel,
    Compact,
    ContinuationRetry,
    Entities,
    Handoff,
    NativeSubagent
  }

  alias HalC2.Orchestration.{FileDiff, ToolImages, TurnWriter}
  alias HalC2.Acp.Antigravity.{ClientFiles, EditDiff, Reads, Silence, TurnRecord}
  alias HalC2.Acp.Antigravity.Session, as: Antigravity
  alias HalC2.Acp.{ClientAccess, ClientDisplay, ClientPolicy, Elicitation, UpdateShape, UrlAuth}
  alias HalC2.Acp.{Devin, FilePatch}
  alias HalC2.Acp.Form
  alias HalC2.Acp.{GrokSkills, GrokWork}
  alias HalC2.Acp.{Kimi, Kiro}
  alias HalC2.Acp.{ModeCap, ModelOptions}
  alias HalC2.Acp.OpenCode
  alias HalC2.Acp.{OwnTools, Progress, PromptErrors, PromptUsage, SessionOpening, SessionSignIn}
  alias HalC2.Projection.BackgroundWork

  @state_version 30

  # How many ended tasks of Grok's keep their turn item for a late result.
  @ended_tasks 128
  @registry HalC2.Acp.Registry

  # MCP over the ACP connection (`HalC2.Mcp.OverAcp`).
  @mcp_requests ~w(mcp/connect _mcp/connect mcp/message _mcp/message
                   mcp/disconnect _mcp/disconnect)

  # The field of a tool call's item that its title may name.
  @labels %{tool: "toolName", command: "input", file: "fileName"}

  # The turn's request in place of a prompt, for a Kiro told to compact (`HalC2.Acp.Kiro`).
  @kiro_compact Kiro.compact_method()

  # Grok's background task notifications.
  @xai_backgrounded ["x.ai/task_backgrounded", "_x.ai/task_backgrounded"]
  @xai_completed ["x.ai/task_completed", "_x.ai/task_completed"]

  # The conversation a `session/load` replays (Grok's turn ends, as `turn_completed`,
  # with it), history rather than the turn's; the commands, options and mode the agent
  # sends meanwhile are the session's state now.
  @replayed ~w(user_message_chunk agent_message_chunk agent_thought_chunk tool_call tool_call_update
                plan turn_completed)

  # The updates that say how a session stands, applied to it as it opens (`reported_early/3`).
  @reported ~w(current_mode_update config_option_update)

  # The updates that show the agent works on the prompt.
  @output ~w(agent_message_chunk agent_thought_chunk tool_call)

  # OpenCode 2's report of a child session (`opencode_child/2`).
  @opencode_child ["opencode/session/child_update", "_opencode/session/child_update"]

  # Copilot's own session events, sent to a client that names the ones it wants.
  @copilot_event "github.com/copilot/sessionEvent"
  @copilot_events ["assistant.turn_start", "assistant.idle"]

  # Grok's notices that a prompt finished, in either spelling: the direct
  # prompt-complete notice, and a session notice carrying a `turn_completed`
  # update. A prompt Grok never answers still ends by these.
  @xai_prompt_complete ["x.ai/session/prompt_complete", "_x.ai/session/prompt_complete"]
  @xai_session_notice [
    "x.ai/session_notification",
    "_x.ai/session_notification",
    "_x.ai/session/update"
  ]

  # Grok's own requests (`x.ai/...`), bare or wrapped in `{method, params}`.
  @xai_questions ["x.ai/ask_user_question", "_x.ai/ask_user_question"]
  @xai_plan ["x.ai/exit_plan_mode", "_x.ai/exit_plan_mode"]
  # A single text update is cut to this many characters.
  @max_chunk 65_536

  # ACP's client methods: this client answers each, or says it does not support it.
  @client_methods [
    "fs/read_text_file",
    "fs/write_text_file",
    "terminal/create",
    "terminal/output",
    "terminal/wait_for_exit",
    "terminal/kill",
    "terminal/release",
    "session/request_permission",
    "elicitation/create"
  ]

  # The ones a registry agent is offered (`HalC2.Acp.ClientAccess`).
  @client_access ClientAccess.methods()

  @terminal_requests [
    "terminal/output",
    "terminal/wait_for_exit",
    "terminal/kill",
    "terminal/release"
  ]
  @empty_plan "# No plan written yet\n\n(The agent exited plan mode without writing a plan.)"
  @plan_captured "The client captured your proposed plan. Stop here and wait for the user's feedback or implementation request in a later turn."

  # Agents that ask HAL-C2 about every tool: HAL-C2 applies the access mode for them.
  @gated ~w(opencode pi)

  @spec start_turn(String.t(), map) :: :ok | :provider_updating
  def start_turn(thread_id, turn),
    do: thread_id |> ensure(turn.ids.instance) |> GenServer.call({:start_turn, turn}, 120_000)

  @doc """
  The queued run of the message `message_id` was cancelled. When it was to show a reply of
  OpenCode's own, that reply waits no longer.
  """
  @spec queued_run_cancelled(String.t(), String.t()) :: :ok
  def queued_run_cancelled(thread_id, message_id) do
    pid = Process.whereis(@registry) && lookup(thread_id)
    if pid, do: send(pid, {:wake_refused, message_id})
    :ok
  end

  @spec interrupt(String.t(), String.t() | nil) :: :ok | :held | {:error, String.t()}
  def interrupt(thread_id, run_id) do
    case lookup(thread_id) do
      nil -> {:error, "no active ACP turn in this thread"}
      pid -> HalC2.RuntimeStop.call(pid, {:interrupt, run_id}, 15_000)
    end
  end

  @doc """
  Marks (`awaited`) or clears the mark on background commands of OpenCode 2, named by the
  shell ids it showed its agent: one it waits on holds the thread Working, and its end wakes
  the thread. Answers the ids that name running commands; `:unsupported` for another agent.
  """
  @spec await_background(String.t(), [String.t()], boolean) ::
          {:ok, [String.t()]} | :unsupported
  def await_background(thread_id, task_ids, awaited) do
    case lookup(thread_id) do
      nil -> {:ok, []}
      pid -> GenServer.call(pid, {:await_background, task_ids, awaited}, 15_000)
    end
  catch
    # A runtime that stopped runs no background work.
    :exit, _ -> {:ok, []}
  end

  @doc """
  ACP has no way to add to a running prompt, but OpenCode's running loop takes a
  second `session/prompt` (`%{text, attachments}`, built like a turn's) into the
  turn; both answer when the loop ends. One that arrives as the loop ends runs a loop
  of its own, so the turn ends when the last of its prompts has answered. `:held`
  when the runtime did not answer in time and may still take it. Non-timeout exits
  propagate and must be treated as a refusal; see `HalC2.RuntimeSteer`.
  """
  @spec steer(String.t(), String.t(), map) :: :ok | :held | {:error, String.t()}
  def steer(thread_id, run_id, message) do
    case lookup(thread_id) do
      nil -> {:error, "no active ACP turn in this thread"}
      pid -> steer_call(pid, run_id, message)
    end
  end

  # The handler only starts the prompt, so the explicit budget waits on mailbox
  # backlog alone; `HalC2.RuntimeSteer` owns which timeout means held.
  defp steer_call(pid, run_id, message) do
    timeout = Application.get_env(:hal_c2, :acp_steer_timeout_ms, 30_000)

    # The agent had ended, and the runtime hears so ahead of the second call: the turn has
    # ended with it, or its unsent prompt went to a new agent, which takes the steer too.
    with :agent_ended <- HalC2.RuntimeSteer.call(pid, run_id, message, timeout),
         :agent_ended <- HalC2.RuntimeSteer.call(pid, run_id, message, timeout),
         do: {:error, "the agent has exited"}
  end

  @spec respond(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def respond(thread_id, request_id, response) do
    case lookup(thread_id) do
      nil -> {:error, "no pending request"}
      pid -> HalC2.RuntimeRespond.call(pid, request_id, response)
    end
  end

  @doc """
  ACP has no conversation truncation: a rollback starts the next turn in a new
  session, without any of the old conversation, which gets what the thread keeps as its
  history. OpenCode 1 forks its session before the first dropped turn's message, and the
  thread continues in the fork; OpenCode 2 has no way to cut a session, and starts anew
  as the others do.
  """
  @spec rollback(String.t(), map) :: {:ok, map} | {:error, String.t()}
  def rollback(thread_id, %{native_thread_id: native, first_dropped: before} = plan)
      when is_binary(native) and is_binary(before) do
    if HalC2.Acp.driver(plan.instance) == "opencode",
      do: thread_id |> ensure(plan.instance) |> GenServer.call({:rollback, plan}, 120_000),
      else: rollback(thread_id, Map.delete(plan, :first_dropped))
  end

  def rollback(thread_id, _plan) do
    reply =
      case Registry.lookup(@registry, thread_id) do
        # One that stops as it is asked is as gone as one not found.
        [{pid, _}] -> Orchestration.session_call(fn -> GenServer.call(pid, :rollback) end, :ok)
        [] -> :ok
      end

    with :ok <- reply, do: {:ok, %{"nativeThreadRef" => nil}}
  end

  # A deleted thread gets no runtime, not even one asked for just before the delete
  # (#612): whatever asked for it gets `:noproc` (`ensure/2`).
  def start_link(thread_id) do
    if Orchestration.thread_deleted?(thread_id), do: :ignore, else: start_runtime(thread_id)
  end

  defp start_runtime(thread_id),
    do:
      GenServer.start_link(__MODULE__, thread_id, name: {:via, Registry, {@registry, thread_id}})

  defp lookup(thread_id) do
    case Registry.lookup(@registry, thread_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # Under the plugin of the instance's driver, so a crash there stays with that
  # provider and turning the plugin off ends its sessions.
  defp ensure(thread_id, instance) do
    sessions = HalC2.Plugins.sessions(HalC2.Acp.driver(instance))

    case DynamicSupervisor.start_child(sessions, {__MODULE__, thread_id}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
      :ignore -> exit({:noproc, {__MODULE__, :start_link, [thread_id]}})
    end
  end

  @doc "Goes on with the program an earlier MC left running (`HalC2.Subprocess.Durable`)."
  def adopt(thread_id, survivor),
    do:
      GenServer.call(ensure(thread_id, survivor.snapshot.state.agent), {:adopt, survivor}, 30_000)

  # --- server ------------------------------------------------------------------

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
       agent: nil,
       # The registry agent (`config.agentId`) the instance named at launch.
       agent_id: nil,
       # Whether the agent is Kimi Code, whose tool calls `Kimi.update/1` reshapes.
       kimi: false,
       # Kimi's session records while its subagents run (`read_wire/1`): %{session, dir,
       # offsets by agent, pending records, timer}.
       wire: nil,
       mode: nil,
       # Whether the agent was launched for a trusted project: its project switches
       # are set at launch (`launch/4`), so a change of trust means a new process.
       trusted: nil,
       # The folder the agent was launched in: a turn in another folder (the thread
       # moved into a worktree) relaunches it there and resumes its session.
       cwd: nil,
       capabilities: %{},
       session_id: nil,
       # Each session's `{base, last}` context counts for a review's budget (`review_spent/2`).
       review_spent: %{},
       model: nil,
       model_method: "session/set_config_option",
       # The models the session advertises, through configOptions or models.
       options: [],
       turn: nil,
       # The run the latest turn ran as, also one that failed to start: the run a
       # client names to stop the work left running between turns.
       last_run: nil,
       # That turn's ids: what OpenCode asks after it, woken by its own background work,
       # is shown with it (`ask_form/4`).
       last_ids: nil,
       # Whether the turn's prompt is out, or its answer waits for its steers'.
       prompt: nil,
       # The turn's prompts the agent has not answered (`Connection.request/5`): its own
       # (`:prompt`) and its steers (`:steer`), whose answers arrive in the order the
       # agent sent them; and the answer that ends the turn so far (`answer/3`).
       prompts: :gen_server.reqids_new(),
       answer: nil,
       items: %{},
       buffer: %{},
       flush_timer: nil,
       interrupted: false,
       agent_cancelled: false,
       # Updates `session/load` replays are history, not this turn.
       replaying: false,
       # Open prompts: request id -> {:permission, rpc id, options, {kind, prompt}} with
       # {:form, params} for the options of an approval asked as a form (`approve_form/5`),
       # or {:question, rpc id, params} ({rpc id, options} before v4), or
       # {:form, rpc id, params, the ids it is shown with}.
       requests: %{},
       # Tools the user allowed for the session: {request kind, prompt}.
       allowed: MapSet.new(),
       # ACP has no system prompt: a session given HAL-C2's tools hears about them in
       # its first prompt.
       announce: false,
       # The instruction state (`HalC2.Mcp.Instructions.acp_prompt/3`) the last
       # prompt announced, and the MCP-over-ACP bridge when the agent opened one.
       announced: nil,
       mcp_bridge: nil,
       # The ids of its open connections, which the agent uses on after a restart.
       mcp_connections: [],
       # Subagents the agent started this turn, or in the background before it (Grok's
       # `task` tool): tool call id -> %{sub: NativeSubagent handle, session: child
       # session id, done: bool, background: bool}.
       subagents: %{},
       # Grok's background tasks, and Antigravity's commands left running: task id ->
       # the tool call's id while its turn runs, then its turn item (`%{id, node}`); or
       # `{:roster, provider thread, what it runs}` for one no call of the thread's started.
       tasks: %{},
       # What Grok says of its background commands and monitors, and what holds the turn for
       # them; and what ended since the turn, `{description, status}`, still to be told.
       grok_work: GrokWork.new(),
       finished: [],
       # What was wrong with the updates this agent process had dropped: each is logged once.
       warned: [],
       # The turn items of the last of them that ended, `{task, item id}`, newest first:
       # Grok may send a task's result after its end.
       ended_tasks: [],
       # Grok's prompt completion: the id this turn's prompt carries, the next
       # one's number, and the ids of prompts already completed (newest last),
       # so a repeated notice cannot end a later turn.
       grok_prompt: nil,
       grok_seq: 0,
       grok_done: [],
       # Child-session updates that arrived before their subagent named its session.
       orphans: %{},
       # The session's config options (`configId` -> current value).
       config: %{},
       # The agent's own planning modes (`configId` -> the choice that plans), and what
       # those options held before HAL-C2's plan mode took them over.
       plan_modes: %{},
       build_modes: %{},
       # The session's older ACP modes (`modes`) while they are its "mode" option.
       legacy_modes: nil,
       # OpenCode's HTTP server (`HalC2.Acp.OpenCode`), and its session's newest
       # message when the turn began: `{:ok, id | nil}`, or `:unknown`.
       server: nil,
       leaf: :unknown,
       # The replies OpenCode 1 makes unasked, and the background subagents that ended
       # before the call that launched them did: session -> {status, answer}.
       replies: %OpenCode.Replies{},
       early_ends: %{},
       # The commands OpenCode 2 left running in the background, each a task of `tasks`.
       shells: %OpenCode.Shells{},
       # The OpenCode session and the thread title it was last given: `{session, title}`.
       titled: nil,
       # An Antigravity process's runtime temp directory, removed with it.
       temp_dir: nil
     }}
  end

  # A program an earlier MC left running: this runtime goes on from its checkpoint.
  @impl true
  def handle_call({:adopt, %{dir: dir, snapshot: snapshot}}, _from, state) do
    Process.flag(:trap_exit, true)

    with {:ok, conn} <-
           Connection.start_link(
             Keyword.merge(
               [
                 adopt: %{dir: dir, offset: snapshot.offset, channel: snapshot.channel},
                 handler: self(),
                 dialect: :v2,
                 log: HalC2.ProviderLog.for_agent(snapshot.state.thread_id, snapshot.state.agent),
                 program: HalC2.Acp.label(snapshot.state.agent),
                 stderr_tail: true,
                 stderr_prefix: Antigravity.stderr_prefix(snapshot.state.agent)
               ],
               exits(snapshot.state.agent)
             )
           ),
         {:ok, restored} <- code_change(nil, snapshot.state, nil) do
      # What the old VM's boot of this agent held in memory: a sign-out finds the thread
      # by this value, and a later launch's sweep spares only a live runtime dir.
      Registry.update_value(@registry, restored.thread_id, fn _ -> restored.agent end)
      if restored.temp_dir, do: HalC2.Acp.Antigravity.SessionFiles.keep(restored.temp_dir)

      # A stop that was out when the MC went keeps its agent's deadline, if it has one
      # (`arm_cancel_timeout/1`); OpenCode has none, and the MC watches the stop again
      # for every agent, marking it unanswered once its time is up
      # (`HalC2.Orchestration.rewatch_stops/1`, hal-c2#3374).
      if restored.interrupted and restored.turn != nil, do: arm_cancel_timeout(restored)
      for wait <- GrokWork.waits(restored.grok_work), do: grok_change(wait, restored)

      state =
        Durable.restored(
          %{
            restored
            | prompts: :gen_server.reqids_new(),
              mcp_bridge: nil,
              wire: restored.wire && %{restored.wire | timer: nil},
              shells: %{restored.shells | timer: nil}
          },
          :conn,
          conn,
          snapshot
        )
        |> look_again()

      answer_cut_off(state.conn, snapshot.channel)

      if busy?(state), do: retry_later(state)

      {:reply, :ok,
       state |> Silence.watch() |> ClientAccess.gone() |> answer_children() |> resend_stop()}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # A turn that needs a new agent process while an update replaces the agent's CLI is not
  # taken; the caller waits and sends it again (`HalC2.ProviderUpdates.running?/1`).
  @impl true
  def handle_call({:start_turn, turn}, from, state) do
    if HalC2.ProviderUpdates.running?(HalC2.Acp.driver(turn.ids.driver)) and
         not keeps_session?(state, turn),
       do: {:reply, :provider_updating, state},
       else: handle_call({:take_turn, turn}, from, state)
  end

  def handle_call({:take_turn, turn}, _from, state) do
    driver = turn.ids.driver
    ids = Map.put(turn.ids, :provider_turn, "provider-turn:#{driver}:#{turn.ids.run}")
    # Its messages start in segment 0; a tool starts the next (`next_segment/2`).
    turn = carried(%{turn | ids: ids}) |> Map.put(:segment, 0)
    # One that ended can have said more since, and is let go here.
    state = write_children(state)
    # Subagents still working in the background carry over; the rest were this turn's.
    subagents = Map.filter(state.subagents, fn {_, e} -> background?(e) and not e.done end)

    state = %{
      state
      | turn: turn,
        last_run: ids.run,
        items: %{},
        interrupted: false,
        subagents: subagents,
        orphans: %{},
        early_ends: %{},
        finished: [],
        grok_work: state.grok_work |> GrokWork.handle(:turn) |> elem(0)
    }

    state = Map.put(state, :unapplied, [])

    case ready_once_more(ready(state, turn), state, turn) do
      {:ok, ready, sent} ->
        # The agent it goes on with may have ended unheard of here: the turn as it came is
        # kept, to be sent to another (`resend/2`).
        kept? = state.conn != nil and ready.conn == state.conn
        {ready, sent} = handed(ready, sent)
        sent = if kept?, do: Map.put(sent, :resend, turn), else: sent
        ready = %{ready | turn: sent}

        # A run that ended while the session opened never reaches the agent, nor does
        # the thread it was to hand a new session.
        case started(ready) do
          :ok -> {:reply, :ok, begin_turn(ready, sent)}
          :ended -> {:reply, :ok, %{unsent_fresh(ready, sent) | turn: nil}}
        end

      {:stopped, state} ->
        :ended = started(state)
        {:reply, :ok, %{state | turn: nil}}

      refused ->
        {:reply, :ok, not_ready(state, refused)}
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
    Registry.unregister(@registry, state.thread_id)
    {:stop, {:shutdown, :released}, :ok, state}
  end

  def handle_call(:release, _from, state), do: {:reply, :busy, state}

  # Pinned to a run, the interrupt stops only that run's turn: a different
  # turn that began since the caller read the run is not the caller's to stop.
  def handle_call({:interrupt, run_id}, _from, %{turn: %{ids: %{run: other}}} = state)
      when is_binary(run_id) and run_id != other,
      do: {:reply, {:error, "no running turn"}, state}

  # Between turns a stop naming a run that started before the latest turn's (a
  # restart that read it as active) leaves the work that later run left, nor the agent
  # (#474); one naming that run or a later one, on another provider, ends it.
  def handle_call({:interrupt, run_id}, from, %{turn: nil, last_run: last} = state)
      when is_binary(run_id) and is_binary(last) and run_id != last do
    if HalC2.Orchestration.earlier_run?(state.thread_id, run_id, last),
      do: {:reply, {:error, "no running turn"}, state},
      else: handle_call(:interrupt, from, state)
  end

  def handle_call({:interrupt, _run_id}, from, state), do: handle_call(:interrupt, from, state)

  # The agent has not taken the turn's prompt (`busy_retry/2`), so there is no answer to
  # wait for; what it is still at is stopped too.
  def handle_call(:interrupt, _from, %{busy: true} = state) do
    Connection.notify(state.conn, "session/cancel", %{"sessionId" => state.session_id})
    {:reply, :ok, stopped_busy(state)}
  end

  def handle_call(:interrupt, _from, %{prompt: prompt} = state) when prompt != nil do
    # Grok treats a Ctrl+C cancel as a barrier against stale background-task
    # wake prompts until the next genuine user turn.
    params =
      if grok?(state),
        do: %{
          "sessionId" => state.session_id,
          "_meta" => %{"cancelTrigger" => "ctrl_c"}
        },
        else: %{"sessionId" => state.session_id}

    Connection.notify(state.conn, "session/cancel", params)

    state =
      ClientAccess.end_commands(record_early(%{cancel_requests(state) | interrupted: true}))

    # Every agent gets a bounded wait to answer its prompt after the cancel;
    # one that never answers must not hold the thread until its process exits
    # (#382, `arm_cancel_timeout/1`).
    if state.answer == nil, do: arm_cancel_timeout(state)

    # The turn's prompt already answered and only steers are still out: their
    # answers are discarded for an interrupted turn (`answered/2`), so end it
    # now instead of waiting on an agent that may never answer after a cancel.
    if state.answer != nil do
      {:noreply, state} = answered(state, state.answer)
      {:reply, :ok, state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:await_background, task_ids, awaited}, _from, state) do
    if opencode?(state) do
      # The agent may mark one that ended since: nothing would tell it so later.
      state = look_at_shells(state)
      {matched, shells} = OpenCode.Shells.await(state.shells, task_ids, awaited)
      # Cleared as false: a patch only sets fields.
      for id <- matched, do: task_item(state, id, &Map.put(&1, "awaited", awaited))
      {:reply, {:ok, matched}, %{state | shells: shells}}
    else
      {:reply, :unsupported, state}
    end
  end

  # Between turns, stopping the thread stops its background work; so it does while the
  # turn has its answer and waits for that work alone, with nothing to cancel.
  def handle_call(:interrupt, _from, state) do
    cond do
      GrokWork.held?(state.grok_work) ->
        {:reply, :ok, state |> end_turn("interrupted", nil) |> stop_work("interrupted")}

      work?(state) ->
        {:reply, :ok, stop_work(state, "interrupted")}

      true ->
        {:reply, {:error, "no running turn"}, state}
    end
  end

  def handle_call({:steer, run_id, message}, _from, %{prompt: p} = state)
      when p != nil and not state.interrupted and state.turn.ids.run == run_id do
    cond do
      not opencode?(state) or busy?(state) ->
        {:reply, {:error, "this agent cannot be steered now"}, state}

      not OpenCode.says?(message) ->
        {:reply, {:error, "OpenCode steering requires text or an attachment"}, state}

      # It ended, unheard of here: what came of its turn is handled before the steer is
      # asked for again (`steer_call/3`).
      not Process.alive?(state.conn) ->
        hear_end(state.conn)
        {:reply, :agent_ended, state}

      true ->
        {:reply, :ok, steer_sent(state, message)}
    end
  end

  # A turn that only waits for its background work ends for the message, which then
  # starts the next.
  def handle_call({:steer, _run_id, _message}, _from, state),
    do: {:reply, {:error, "this agent cannot be steered now"}, let_go(state)}

  # The instance's sessions stop (sign-out, a new sign-in method): a running turn
  # ends, and the thread's next message starts the agent again.
  def handle_call(:close, _from, state) do
    state = let_go(state)

    # An Antigravity turn cut off while its prompt is still out never had the
    # agent confirm it ended; its process stops with the session.
    state =
      cond do
        state.turn && busy?(state) ->
          end_turn(never_got(%{state | prompt: nil}), "interrupted", nil)

        state.turn && state.prompt && Antigravity.antigravity?(state.agent) ->
          end_turn(
            %{state | prompt: nil},
            "failed",
            "The ACP prompt stopped before the agent confirmed completion."
          )

        state.turn ->
          end_turn(%{state | prompt: nil}, "interrupted", nil)

        true ->
          state
      end

    state = work_gone(state, "interrupted")
    if state.conn, do: Connection.stop(state.conn)
    {:reply, :ok, released(%{state | conn: nil, session_id: nil, prompt: nil, server: nil})}
  end

  def handle_call(:rollback, _from, %{turn: nil} = state),
    do: {:reply, :ok, %{stop_work(state, "interrupted", &end_work/2) | session_id: nil}}

  def handle_call(:rollback, _from, state),
    do: {:reply, {:error, "Interrupt the current turn before rewinding."}, state}

  def handle_call({:rollback, _plan}, _from, %{turn: turn} = state) when turn != nil,
    do: {:reply, {:error, "Interrupt the current turn before rewinding."}, state}

  # The fork keeps the thread's earlier turns under new message ids, so their refs
  # move to the copies (`nativeTurnRefs`, which the rewind settles with the rest).
  # The next turn opens the fork.
  def handle_call({:rollback, plan}, from, state) do
    with {:ok, %{server: server} = state} when server != nil <- serve(state, plan),
         {:ok, fork, copies} <-
           OpenCode.fork(server, plan.native_thread_id, plan.first_dropped) do
      {:reply,
       {:ok,
        %{
          "nativeThreadRef" => Entities.provider_ref(fork, plan.driver),
          "nativeTurnRefs" => copies
        }}, %{state | session_id: nil}}
    else
      # An OpenCode with no server, so no way to cut the session.
      {:ok, state} ->
        with {:reply, :ok, state} <- handle_call(:rollback, from, state),
             do: {:reply, {:ok, %{"nativeThreadRef" => nil}}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason |> format() |> HalC2.ProviderSecrets.hide(state.agent)}, state}

      {:error, reason} ->
        {:reply, {:error, reason |> format() |> HalC2.ProviderSecrets.hide(state.agent)}, state}
    end
  end

  # A decision string is how a runtime before v4 was asked.
  def handle_call({:respond, request_id, decision}, from, state) when is_binary(decision),
    do: handle_call({:respond, request_id, %{"decision" => decision}}, from, state)

  def handle_call({:respond, request_id, response}, _from, state) do
    state = Silence.heard(state)

    case state.requests[request_id] do
      {:antigravity_question, rpc_id, params} ->
        antigravity_answer(state, request_id, rpc_id, params, response)

      _ ->
        respond_request(state, request_id, response)
    end
  end

  # An answer that matches no single Antigravity option leaves its question
  # open; only cancelling it tells the agent it was cancelled.
  defp antigravity_answer(state, request_id, rpc_id, params, response) do
    alias HalC2.Acp.Antigravity.Protocol

    cond do
      response["dismissed"] ->
        Connection.respond(state.conn, rpc_id, {:ok, %{"outcome" => %{"outcome" => "cancelled"}}})
        state = %{state | requests: Map.delete(state.requests, request_id)}
        {:reply, :ok, resolve_request(state, request_id, response, "cancelled")}

      answer = Protocol.answer(params, response["answers"]) ->
        Connection.respond(state.conn, rpc_id, {:ok, answer})
        state = %{state | requests: Map.delete(state.requests, request_id)}
        {:reply, :ok, resolve_request(state, request_id, response, "resolved")}

      true ->
        {:reply, {:error, "the answer does not match a single option"}, state}
    end
  end

  defp respond_request(state, request_id, response) do
    case Map.pop(state.requests, request_id) do
      {nil, _} ->
        {:reply, {:error, "no pending request #{request_id}"}, state}

      {{:question, rpc_id, params}, requests} ->
        {answer, status} =
          cond do
            # Grok's cancel says nothing: why goes as each question's own answer.
            reason = response["reason"] -> {xai_refusal(params, reason), "cancelled"}
            is_map(response["answers"]) -> {xai_answers(params, response["answers"]), "resolved"}
            true -> {%{"outcome" => "cancelled"}, "cancelled"}
          end

        Connection.respond(state.conn, rpc_id, {:ok, answer})

        {:reply, :ok,
         resolve_request(%{state | requests: requests}, request_id, response, status)}

      {{:form, rpc_id, params, ids}, requests} ->
        content =
          if response["dismissed"] || !is_map(response["answers"]),
            do: :dismissed,
            else: Form.content(params, response["answers"])

        if content == :no_option do
          {:reply, {:error, "the answer does not match the question's options"}, state}
        else
          # What does not fit the form is never sent as if it did.
          {answer, status} =
            case content do
              {:ok, content} -> {%{"action" => "accept", "content" => content}, "resolved"}
              _ -> {%{"action" => "cancel"}, "cancelled"}
            end

          Connection.respond(state.conn, rpc_id, {:ok, answer})
          state = %{state | requests: requests}

          {:reply, :ok,
           shown_with(state, ids, &resolve_request(&1, request_id, response, status))}
        end

      {{:permission, rpc_id, options, tool}, requests} ->
        decision = response["decision"] || "decline"

        answer = decided(state, options, decision)
        Connection.respond(state.conn, rpc_id, {:ok, answer})

        state =
          %{state | requests: requests}
          |> remember_allowed(tool, decision)
          |> ClientAccess.answered(request_id, decision)
          |> resolve_request(request_id, decision)

        {:reply, :ok, refuse_edit(state, rpc_id, decision, answer)}

      {{rpc_id, options}, requests} ->
        decision = response["decision"] || "decline"
        Connection.respond(state.conn, rpc_id, {:ok, %{"outcome" => outcome(options, decision)}})
        {:reply, :ok, resolve_request(%{state | requests: requests}, request_id, decision)}
    end
  end

  @impl true
  def handle_info({:json_rpc, _conn, {:checkpoint, checkpoint}}, state),
    do: {:noreply, Durable.checkpoint(checkpoint, __MODULE__, state, &flush(&1, :timer))}

  def handle_info(:durable_save, state),
    do: {:noreply, Durable.save_due(state, &flush(&1, :timer))}

  # The turn's prompt, sent by the MC before this one, answered: the turn is over.
  def handle_info(
        {:json_rpc, _conn, {:response_after_restart, method, reply}},
        %{turn: %{}, prompt: prompt} = state
      )
      when prompt != nil and method in ["session/prompt", @kiro_compact],
      do: prompt_answered(state, reply)

  def handle_info({:json_rpc, _conn, {:response_after_restart, _method, _reply}}, state),
    do: {:noreply, state}

  @impl true
  def handle_info(
        {:json_rpc, _conn, {:notification, "session/update", %{"update" => update} = params}},
        state
      )
      when is_map(update) do
    params = if state.agent_id == "devin", do: Devin.update(params), else: params
    update = params["update"]

    # Antigravity's tool data is bounded before anything of it is stored.
    {update, state} =
      if Antigravity.antigravity?(state.agent),
        do:
          {HalC2.Acp.Antigravity.Protocol.normalize_update(update), Silence.heard(state, update)},
        else: {update, state}

    flaw = UpdateShape.flaw(%{"update" => update})

    cond do
      flaw != nil ->
        {:noreply, dropped_update(state, flaw)}

      SessionOpening.replay?(params) or
          (state.replaying and update["sessionUpdate"] in @replayed) ->
        {:noreply, state}

      OpenCode.hidden?(update) and HalC2.Acp.driver(state.agent) == "opencode" ->
        {:noreply, state}

      child_session?(params["sessionId"], state) ->
        {:noreply, child_update(params, state)}

      # Grok also persists a root turn's end as a `turn_completed` update.
      grok?(state) && update["sessionUpdate"] == "turn_completed" ->
        prompt = update["prompt_id"] || update["promptId"]

        if is_binary(prompt) && String.starts_with?(prompt, "task-completed-") do
          {:noreply, state}
        else
          grok_prompt_completed(state, %{
            session: params["sessionId"],
            prompt: prompt,
            stop: update["stop_reason"] || update["stopReason"]
          })
        end

      foreign_session?(params["sessionId"], state) ->
        {:noreply, state}

      update["sessionUpdate"] == "user_message_chunk" ->
        {:noreply, reminded(state, update)}

      commands = available_commands(update) ->
        {:noreply, offer(state, commands)}

      update["sessionUpdate"] == "current_mode_update" ->
        {:noreply, state |> mode_changed(update) |> ask_within_cap()}

      antigravity_command_end?(update, state) ->
        # Its exit code is shown, not a failure by itself, as `finish_tool/3` reads it.
        {:noreply, end_task(state, update["toolCallId"], update["status"], ended_command(update))}

      OpenCode.Replies.repeat?(state.replies, update) ->
        {:noreply, state}

      goal = opencode?(state) && told_goal(update) ->
        {:noreply, put_goal(state, goal)}

      state.turn == nil ->
        state = if(compacted?(update), do: forgotten(state), else: state)
        {:noreply, keep_reply(state, {:update, update})}

      error = PromptErrors.idle(update) ->
        went_idle(state, error)

      state.kimi ->
        {:noreply, update(Kimi.update(update), state)}

      true ->
        replies = OpenCode.Replies.seen(state.replies, {:update, update})
        {:noreply, turn_update(update, %{state | replies: replies})}
    end
  end

  def handle_info({:json_rpc, _conn, {:notification, "session/update", params}}, state),
    do: {:noreply, dropped_update(state, UpdateShape.flaw(params))}

  # Grok's background tasks: one it moved to the background, one that ended.
  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state)
      when method in @xai_backgrounded do
    update = xai_params(params)["update"] || %{}
    tool = update["tool_call_id"]

    if is_binary(update["task_id"]) and is_map_key(state.items, tool) and
         startable?(state, tool, update["task_id"]),
       do: {:noreply, start_task(state, tool, {update["task_id"], %{}}, %{})},
       else: {:noreply, state}
  end

  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state)
      when method in @xai_completed do
    update = xai_params(params)["update"] || %{}
    snapshot = update["task_snapshot"] || %{}
    task = snapshot["task_id"] || update["task_id"]
    exit_code = GrokWork.exit_code(snapshot) || GrokWork.exit_code(update)
    status = GrokWork.status(snapshot["status"] || update["status"], exit_code)
    status = if status in [nil, "running"], do: "completed", else: status
    {:noreply, if(is_binary(task), do: grok(state, {:ended, task, status, %{}}), else: state)}
  end

  def handle_info({:json_rpc, _conn, {:reply, :within_cap, reply}}, state) do
    with {:error, reason} <- reply,
         do: Logger.warning("could not lower the agent's mode: #{redacted(state.agent, reason)}")

    {:noreply, state}
  end

  # A wait asked for before v27 did not say what it was for.
  def handle_info({:grok_wait, {:waited, task}}, state),
    do: handle_info({:grok_wait, {:waited, task, state.grok_work.owed[task]}}, state)

  def handle_info({:grok_wait, event}, state), do: {:noreply, grok(state, event)}

  def handle_info(:opencode_shells, state), do: {:noreply, look_at_shells(state)}

  def handle_info({:json_rpc, _conn, {:notification, @copilot_event, params}}, state),
    do: copilot_event(state, params || %{})

  # Mistral Vibe waits to send a failed model request again. It counts no attempts.
  def handle_info(
        {:json_rpc, _conn,
         {:notification, "_session/retrying",
          %{"sessionId" => session, "category" => category, "detail" => detail}}},
        %{agent_id: "mistral-vibe", session_id: session, turn: %{}} = state
      )
      when is_binary(session) and is_binary(detail) do
    attempt = (state.items[retry_native(state)][:attempt] || 0) + 1
    {:noreply, provider_retry(state, PromptErrors.vibe_retry(category, detail), attempt, nil)}
  end

  # Grok says the turn is complete although its prompt request may never be
  # answered: the notice ends the turn the prompt's answer would have.
  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state)
      when method in @xai_prompt_complete do
    params = xai_params(params)

    grok_prompt_completed(state, %{
      session: params["sessionId"],
      prompt: params["promptId"] || params["prompt_id"],
      stop: params["stopReason"] || params["stop_reason"]
    })
  end

  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state)
      when method in @xai_session_notice do
    params = xai_params(params)
    update = params["update"] || %{}
    prompt = update["prompt_id"] || update["promptId"]

    if update["sessionUpdate"] == "turn_completed" && is_binary(prompt) &&
         not String.starts_with?(prompt, "task-completed-") do
      grok_prompt_completed(state, %{
        session: params["sessionId"],
        prompt: prompt,
        stop: update["stop_reason"] || update["stopReason"]
      })
    else
      {:noreply, state}
    end
  end

  def handle_info({:json_rpc, conn, {:request, id, "session/request_permission", params}}, state) do
    {:noreply, permission(conn, id, params, state)}
  end

  def handle_info({:json_rpc, conn, {:request, id, method, params}}, state)
      when is_request(method) do
    cond do
      # The code under review could have its agent ask for a sign-in page, which would show
      # on every client as the provider's own: a sandboxed review is advertised none
      # (`launch/4`) and refused all.
      state[:review] == true ->
        Connection.respond(conn, id, Elicitation.unserved(method))
        {:noreply, state}

      not Elicitation.valid?(params) ->
        Connection.respond(conn, id, Elicitation.invalid(method))
        {:noreply, state}

      # Answered off this process: the user may take minutes to open the page.
      params["mode"] == "url" ->
        instance = state.agent

        Task.start(fn ->
          Connection.respond(conn, id, {:ok, UrlAuth.request(instance, params)})
        end)

        {:noreply, state}

      params["mode"] == "form" ->
        {:noreply, ask_form(conn, id, params, state)}

      # A mode `launch/4` did not advertise is invalid params.
      true ->
        Connection.respond(conn, id, UrlAuth.unadvertised(params))
        {:noreply, state}
    end
  end

  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state)
      when is_end(method) do
    if state[:review] != true, do: UrlAuth.complete(state.agent, params)
    {:noreply, state}
  end

  # Grok's questions for the user.
  def handle_info({:json_rpc, _conn, {:request, id, method, params}}, %{turn: turn} = state)
      when method in @xai_questions and turn != nil do
    params = xai_params(params)
    native = "xai-question:#{params["toolCallId"] || id}"
    {state, request_id} = open_question(flush(state), native, xai_questions(params))
    {:noreply, %{state | requests: Map.put(state.requests, request_id, {:question, id, params})}}
  end

  # Grok's plan becomes a proposed plan; its own approval gate is abandoned so the
  # turn ends, and the user implements the plan from HAL-C2 in a later turn.
  def handle_info({:json_rpc, conn, {:request, id, method, params}}, %{turn: turn} = state)
      when method in @xai_plan and turn != nil do
    params = xai_params(params)
    # The plan Grok wrote to its plan file is the one it presents, unless it sends text.
    file = plan_file_native(state)

    native =
      if Map.has_key?(state.items, file),
        do: file,
        else: "plan:#{params["toolCallId"] || id}"

    written = get_in(state.items, [file, :markdown])

    markdown =
      case String.trim(params["planContent"] || "") do
        "" -> written || @empty_plan
        text -> text
      end

    state = state |> flush() |> ensure_item(native, :plan) |> finish_plan(native, markdown)
    Connection.respond(conn, id, {:ok, %{"outcome" => "abandoned", "feedback" => @plan_captured}})
    {:noreply, state}
  end

  # The agent reads text files of the thread's workspace (and the files attached to
  # its messages) through HAL-C2. A turn waiting on an approval still answers.
  # Antigravity's reads and writes answer with its own messages
  # (`HalC2.Acp.Antigravity.ClientFiles`). An agent in a sandbox reads and writes for
  # itself (`contained?/1`), and is refused before its path is looked at.
  def handle_info(
        {:json_rpc, conn, {:request, id, "fs/read_text_file", params}},
        %{turn: turn} = state
      )
      when turn != nil do
    reply =
      cond do
        contained?(turn) -> unsupported("fs/read_text_file")
        Antigravity.antigravity?(state.agent) -> ClientFiles.read(turn.cwd, params || %{})
        true -> read_text_file(turn.cwd, params || %{})
      end

    Connection.respond(conn, id, reply)

    if Antigravity.antigravity?(state.agent) and match?({:ok, _}, reply),
      do: {:noreply, Reads.served(state, params["path"])},
      else: {:noreply, state}
  end

  # MCP over the ACP connection (`HalC2.Mcp.OverAcp`): the agent connects to
  # the `hal-c2` server through this client and sends it messages here.
  def handle_info({:json_rpc, conn, {:request, id, method, params}}, state)
      when method in @mcp_requests do
    params = params || %{}
    {bridge, state} = mcp_bridge(state)

    cond do
      bridge == nil ->
        respond_mcp(
          conn,
          id,
          {:error, "The hal-c2 MCP server is not available in this session."}
        )

        {:noreply, state}

      # Before "connect", which it ends with too.
      String.ends_with?(method, "disconnect") ->
        answer_mcp(conn, id, fn ->
          case HalC2.Mcp.OverAcp.disconnect(bridge, params["connectionId"]) do
            :ok -> {:ok, %{}}
            {:error, message} -> {:error, message}
          end
        end)

        open = List.delete(mcp_connections(state), params["connectionId"])
        {:noreply, Map.put(state, :mcp_connections, open)}

      String.ends_with?(method, "connect") ->
        # Local bookkeeping only; answering inline cannot stall the runtime.
        case HalC2.Mcp.OverAcp.connect(bridge, params["serverId"]) do
          {:ok, connection_id} ->
            state = Map.put(state, :mcp_connections, [connection_id | mcp_connections(state)])
            respond_mcp(conn, id, {:ok, %{"connectionId" => connection_id}})
            {:noreply, state}

          {:error, message} ->
            respond_mcp(conn, id, {:error, message})
            {:noreply, state}
        end

      true ->
        # A tool call over HTTP, up to the ACP wait: answered off this
        # process so interrupts, updates and orchestration calls keep
        # flowing, and a tool that calls back into this runtime cannot
        # deadlock it.
        answer_mcp(conn, id, fn ->
          HalC2.Mcp.OverAcp.message(
            bridge,
            params["connectionId"],
            params["method"],
            params["params"]
          )
        end)

        {:noreply, state}
    end
  end

  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state)
      when method in @opencode_child,
      do: {:noreply, opencode_child(params || %{}, state)}

  def handle_info({:json_rpc, _conn, {:notification, method, params}}, state)
      when method in ["mcp/message", "_mcp/message"] do
    params = params || %{}
    {bridge, state} = mcp_bridge(state)

    if bridge do
      spawn(fn ->
        try do
          HalC2.Mcp.OverAcp.notification(
            bridge,
            params["connectionId"],
            params["method"],
            params["params"]
          )
        catch
          :exit, _ -> :ok
        end
      end)
    end

    {:noreply, state}
  end

  def handle_info(
        {:json_rpc, conn, {:request, id, method, params}},
        %{client: %{}} = state
      )
      when method in @client_access,
      do: {:noreply, ClientAccess.request(state, conn, id, method, params || %{})}

  def handle_info({:client_terminals, pid, event}, %{client: %{}} = state),
    do: {:noreply, ClientAccess.event(state, pid, event)}

  def handle_info({:EXIT, pid, _reason}, %{client: %{terminals: pid}} = state),
    do: {:noreply, ClientAccess.gone(state)}

  def handle_info(
        {:json_rpc, conn, {:request, id, "fs/write_text_file", params}},
        %{turn: turn} = state
      )
      when turn != nil do
    reply =
      if Antigravity.antigravity?(state.agent) and not contained?(turn),
        do: ClientFiles.write(turn.cwd, params || %{}),
        else: unsupported("fs/write_text_file")

    Connection.respond(conn, id, reply)
    {:noreply, state}
  end

  # An agent offered no terminals has none, so every terminal it names is unknown.
  def handle_info(
        {:json_rpc, conn, {:request, id, method, %{"terminalId" => terminal}}},
        state
      )
      when method in @terminal_requests and is_binary(terminal) do
    Connection.respond(
      conn,
      id,
      {:error,
       %{
         "code" => -32602,
         "message" => "ACP #{method} received an unknown terminal ID '#{terminal}'."
       }}
    )

    {:noreply, state}
  end

  # A client method this agent is not offered; say so rather than hang. A request
  # outside ACP's client methods is answered as JSON-RPC's unknown method.
  def handle_info({:json_rpc, conn, {:request, id, method, _params}}, state) do
    message =
      if method in @client_methods,
        do: "#{method} is not supported",
        else: "Method not found: #{String.slice(method, 0, 256)}"

    Connection.respond(conn, id, {:error, %{"code" => -32601, "message" => message}})

    {:noreply, state}
  end

  # A turn's prompt sent before a code upgrade to state v10 answers through its task.
  def handle_info({ref, result}, %{prompt: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    answer(state, :prompt, result)
  end

  # The connection's exit can be ahead of what it says of the turn's prompt, which says
  # whether the agent can have it.
  def handle_info({:EXIT, conn, _reason} = exit, %{conn: conn, turn: %{}, prompt: true} = state) do
    met = prompt_met(state.prompts)
    state = %{state | prompts: :gen_server.reqids_new()}

    cond do
      busy?(state) -> handle_info(exit, never_got(%{state | prompt: nil}))
      not unsent?(met) -> handle_info(exit, %{state | prompt: nil})
      resends?(state) or stopping?(state) -> {:noreply, resend(state, met)}
      true -> handle_info(exit, never_got(%{state | prompt: nil}))
    end
  end

  def handle_info({:EXIT, conn, reason}, %{conn: conn} = state) do
    reason = HalC2.ProviderSecrets.hide(reason, state.agent)
    log_ending(state, reason)
    stopping? = HalC2.Orchestration.Recovery.stopping?()
    session_ended(state, :failed)
    state = if stopping?, do: state, else: let_go(state)

    # The MC ending the agent on the way down leaves the run and its work for the next
    # boot's recovery (`HalC2.Orchestration.Recovery.stopping?/0`).
    state =
      cond do
        stopping? ->
          state

        state.turn ->
          label = HalC2.Acp.label(state.agent)

          state
          |> end_turn(
            "failed",
            ProviderEnding.exited(label, reason) || "#{label} exited unexpectedly"
          )
          |> work_gone("failed")

        true ->
          work_gone(state, "failed")
      end

    {:noreply, released(%{state | conn: nil, session_id: nil, prompt: nil, server: nil})}
  end

  # Output that is not a protocol message ends the session, as Codex's does: the turn
  # fails rather than waits on an answer that may have been lost. A blank line never
  # gets here, and neither does JSON that is not a message HAL-C2 knows (a map).
  # Antigravity's sign-in link arrives this way too (`Connection`'s `:stderr_prefix`)
  # and ends nothing.
  def handle_info({:json_rpc, conn, {:invalid, line}}, %{conn: conn} = state)
      when is_binary(line) do
    if String.starts_with?(line, HalC2.Acp.Antigravity.auth_prefix()) do
      {:noreply, state}
    else
      # A registry agent's calls fail so too (`exits/1`).
      failure =
        if HalC2.Acp.driver(state.agent) == "acpRegistry",
          do: Connection.undecoded(HalC2.Acp.program(state.agent)),
          else: "#{HalC2.Acp.label(state.agent)} sent output that is not a protocol message"

      Process.unlink(conn)
      Connection.stop(conn)
      session_ended(state, :failed)
      state = let_go(state)
      state = if state.turn, do: end_turn(state, "failed", failure), else: state

      {:noreply,
       released(%{
         work_gone(state, "failed")
         | conn: nil,
           session_id: nil,
           prompt: nil,
           server: nil
       })}
    end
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

  # Antigravity, or an agent whose turn went unrecorded, never confirmed a stopped
  # turn: stop its process and say so.
  def handle_info({:antigravity_cancel_timeout, run}, state) do
    if state.turn && state.turn.ids.run == run && state.interrupted && state.conn do
      message = "The ACP agent did not finish cancellation. Its process was stopped."
      {:noreply, stopped_agent(state, message)}
    else
      {:noreply, state}
    end
  end

  # An Antigravity turn went silent (`HalC2.Acp.Antigravity.Silence`): its process is
  # stopped, so the next message starts another. An error it recorded says why.
  def handle_info({:antigravity_silence, run}, state) do
    case Silence.check(state, run) do
      :stalled ->
        recorded = TurnRecord.failure(state.turn[:record], nil)

        failure =
          recorded ||
            "Antigravity stopped responding, so HAL-C2 stopped it. Send a message to continue."

        {:noreply, state |> drop_lost_session(recorded) |> stopped_agent(failure)}

      state ->
        {:noreply, state}
    end
  end

  def handle_info({:cursor_cancel_timeout, run}, state), do: cancel_timed_out(state, run)

  # Any other agent that never answered its prompt after `session/cancel`:
  # the same end as Cursor's (#382). Its late answer, if one ever comes, lands
  # on no turn and is dropped with the stopped connection.
  def handle_info({:acp_cancel_timeout, run}, state), do: cancel_timed_out(state, run)

  # The agent that was busy gets the turn's prompt again, unless the turn was stopped.
  def handle_info({:acp_busy_retry, run}, %{busy: true, turn: %{ids: %{run: run}}} = state) do
    if stopping?(state) or run_ended?(state),
      do: {:noreply, stopped_busy(state)},
      else: {:noreply, prompt(state, state.turn)}
  end

  def handle_info({:acp_busy_retry, _run}, state), do: {:noreply, state}

  def handle_info({:opencode_asks, conn, event}, %{conn: conn} = state),
    do: {:noreply, child_ask(event, state)}

  def handle_info({:wake_refused, message_id}, state),
    do: {:noreply, drop_reply(state, message_id)}

  def handle_info(:kimi_wire, %{wire: %{} = wire} = state),
    do: {:noreply, read_wire(%{state | wire: %{wire | timer: nil}})}

  def handle_info(message, state) do
    case :gen_server.check_response(message, state.prompts, true) do
      {met, label, prompts} ->
        state = %{state | prompts: prompts}

        cond do
          label == :prompt and not unsent?(met) -> prompt_answered(state, met_with(met))
          label != :prompt -> answer(state, label, met_with(met))
          resends?(state) or stopping?(state) -> {:noreply, resend(state, met)}
          true -> answer(never_got(state), label, met_with(met))
        end

      _ ->
        {:noreply, state}
    end
  end

  # Stops the agent's process with the turn it would not end, which fails.
  defp stopped_agent(state, failure) do
    Connection.stop(state.conn)
    state = end_turn(%{state | prompt: nil}, "failed", failure)
    released(%{stop_work(state, "failed") | conn: nil, session_id: nil, prompt: nil})
  end

  # What the turn's prompt met on a connection that has ended: nil when it was answered
  # before. Steers sent after it got no further than it did.
  defp prompt_met(prompts) do
    # The end of a process that has gone is on its way: only a bound.
    case :gen_server.receive_response(prompts, 1_000, true) do
      {met, :prompt, _prompts} -> met
      {_met, _label, prompts} -> prompt_met(prompts)
      _none -> nil
    end
  end

  # Whether the agent certainly never got a prompt. Two things prove that: its connection
  # says that the prompt's line never got into the program (`"unsent"`), or it stopped
  # before it took the prompt up, as it answers all it has taken up before it stops
  # (`Connection.gone/2`). Any other end may have come after the agent read it.
  defp unsent?({:reply, {:error, %{"unsent" => true}}}), do: true
  defp unsent?({:error, {:noproc, _conn}}), do: true

  defp unsent?({:error, {{:shutdown, {kind, _error}}, _conn}})
       when kind in [:ended, :write_failed],
       do: true

  defp unsent?(_met), do: false

  defp met_with({:reply, result}), do: result
  defp met_with({:error, {{:shutdown, {_kind, %{} = error}}, _conn}}), do: {:error, error}
  # The connection went away before answering.
  defp met_with({:error, _reason}), do: {:error, :closed}

  # Whether the turn may go to a new agent: once, and only one that went on with an agent
  # that was there before it (`:resend`; a runtime upgraded in place kept none). An agent
  # started for the turn that ends at once would do so again.
  defp resends?(state), do: is_map_key(state.turn, :resend) and starts_again?(state)

  # No new agent as the MC goes down, which ends them all, nor in the middle of an update
  # of the agent's CLI.
  defp starts_again?(state) do
    not HalC2.Orchestration.Recovery.stopping?() and
      not HalC2.ProviderUpdates.running?(HalC2.Acp.driver(state.agent))
  end

  # A stop that was sent, or that is behind the agent's end in the mailbox.
  defp stopping?(state), do: state.interrupted or stop_requested?(state)

  # The agent ended without the turn's prompt, so the turn goes to a new one, with the
  # steers that followed it. A turn the user stopped meanwhile ends instead.
  defp resend(%{turn: %{resend: turn} = sent} = state, met) do
    {:error, reason} = met_with(met)

    if stopping?(state) or run_ended?(state) do
      {:noreply, state} =
        answered(%{never_got(state) | interrupted: true}, met_with(met))

      state
    else
      Logger.info("#{state.agent} ended before run #{turn.ids.run} was sent; starts another")
      {steers, turn} = Map.pop(turn, :steers, [])

      state =
        state
        |> unsent_fresh(sent)
        |> agent_gone(reason)
        |> Map.merge(%{turn: turn, answer: nil, unapplied: []})

      case ready(state, turn) do
        {:ok, state, turn} ->
          {state, turn} = handed(state, turn)
          state = %{state | turn: turn}

          # The start may have taken long enough for a stop, or for the thread's delete.
          if stopping?(state) or run_ended?(state) do
            end_turn(never_got(state), "interrupted", nil)
          else
            state = prompt(state, turn)
            if state.turn, do: Enum.reduce(steers, state, &steer_sent(&2, &1)), else: state
          end

        refused ->
          not_ready(state, refused)
      end
    end
  end

  # A stopped turn whose agent was started for it.
  defp resend(state, met) do
    {:noreply, state} = answered(%{never_got(state) | interrupted: true}, met_with(met))
    state
  end

  # The turn as one whose prompt the agent never got, which its run then records, nor the
  # thread that a new session was to be handed with it. A start that trying again cannot
  # help stays marked so (`ContinuationRetry.refused/1`).
  defp never_got(state),
    do: state |> unsent_fresh(state.turn) |> update_in([:turn, :unsent], &(&1 || true))

  # The agent ended between turns, unheard of here until this one: it is let go of as when
  # its exit is heard then.
  defp agent_gone(state, reason) do
    log_ending(state, HalC2.ProviderSecrets.hide(reason, state.agent))
    dropped(end_work(state, "failed"))
  end

  # Waits for the exit of a connection that has ended, and leaves it to be handled next.
  defp hear_end(conn) do
    receive do
      {:EXIT, ^conn, _reason} = message -> send(self(), message)
    after
      # The link's exit is on its way: only a bound.
      1_000 -> :ok
    end
  end

  # A second `session/prompt`, which OpenCode's running loop takes in. A turn that may yet
  # go to a new agent keeps it, to go there too (`resend/2`).
  defp steer_sent(state, message) do
    {:ok, prompt} =
      acp_prompt(Map.put(message, :ids, state.turn.ids), state.capabilities, nil, state.trusted)

    params = %{"sessionId" => state.session_id, "prompt" => prompt}
    prompts = Connection.request(state.conn, "session/prompt", params, :steer, state.prompts)

    turn =
      with %{resend: turn} <- state.turn do
        steers = Map.get(turn, :steers, []) ++ [message]
        %{state.turn | resend: Map.put(turn, :steers, steers)}
      end

    %{state | prompts: prompts, turn: turn}
  end

  defp cancel_timed_out(state, run) do
    if state.turn && state.turn.ids.run == run && state.interrupted && state.conn do
      Connection.stop(state.conn)
      turn = Map.put(state.turn, :stop_reason, :unacknowledged)
      state = end_turn(%{state | prompt: nil, turn: turn}, "interrupted", nil)

      {:noreply,
       released(%{stop_work(state, "interrupted") | conn: nil, session_id: nil, prompt: nil})}
    else
      {:noreply, state}
    end
  end

  # The deadline a stopped turn gets to answer its prompt with. Antigravity,
  # and any agent whose turn the store could not record (TurnWatch waits on
  # that turn's end), gets fifteen seconds and then fails with its process
  # stopped (`:antigravity_cancel_timeout`); Cursor ten, ending interrupted
  # (`:cursor_cancel_timeout`); every other agent ten, ending interrupted
  # (`:acp_cancel_timeout`, #382). OpenCode gets none (upstream #34840): its
  # turn keeps running, so the MC marks the stop unanswered and offers Force
  # stop (`HalC2.Orchestration.stop_unanswered/2`), and a late answer still
  # ends it interrupted (`answered/2`).
  defp arm_cancel_timeout(state) do
    deadline =
      cond do
        bounded_cancel?(state) ->
          {:antigravity_cancel_timeout, HalC2.Acp.Antigravity.cancel_timeout()}

        HalC2.Acp.driver(state.agent) == "cursor" ->
          {:cursor_cancel_timeout, HalC2.Acp.cursor_cancel_timeout()}

        opencode?(state) ->
          nil

        true ->
          {:acp_cancel_timeout, HalC2.Acp.cancel_timeout()}
      end

    with {message, timeout} <- deadline,
         do: Process.send_after(self(), {message, state.turn.ids.run}, timeout)
  end

  defp bounded_cancel?(%{turn: %{ids: %{run: run}}} = state),
    do: Antigravity.antigravity?(state.agent) or match?(%{unrecorded: %{run: ^run}}, state)

  # A Stop the thread recorded that the save does not hold as sent: the MC went between
  # the two, before this runtime sent the cancel or before it saved that it had. The
  # cancel goes out now, or the turn would run on (hal-c2#3375).
  defp resend_stop(%{turn: turn, prompt: prompt, interrupted: false} = state)
       when turn != nil and prompt != nil do
    if stop_requested?(state) do
      {:reply, _, state} = handle_call(:interrupt, nil, state)
      state
    else
      state
    end
  end

  defp resend_stop(state), do: state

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

  # One of the turn's prompts answered. A steer OpenCode took into the running loop
  # answers with it; one that landed as the loop ended runs a loop of its own, which
  # answers after the turn's prompt. So the last answer is the last loop's, success or
  # failure, and it is the turn's once every prompt has answered. A steer answering
  # before the turn's prompt ran in the prompt's loop, whose answer is the turn's.
  # Interrupted, the turn ends at the first answer once its prompt's is in. Steer
  # prompts still out then are dropped with the turn's request collection
  # (`end_turn/3`): `HalC2.JsonRpc.Connection` has no per-request cancel, so each
  # one's pending entry there (and the `send_request` monitor on it) is deliberately
  # abandoned to the connection's lifetime — it goes when the agent eventually
  # answers or its subprocess exits, and that late answer then matches no request
  # here and is ignored. One entry per abandoned steer, for as long as the session's
  # connection lives, is the whole cost. A late `session/update` from such a steer's
  # own loop is likewise session-scoped: dropped while no turn runs, taken into a
  # later turn on the same session if one started, as updates always are.
  # Taking the last answer as the loop's relies on every prompt OpenCode took into one
  # loop answering with that loop's one result. OpenCode 1.19 does: a prompt to a
  # running session awaits the running loop's own result (`Runner.ensureRunning`), and
  # each prompt's answer is built from it, so a joined steer answers as its loop did.
  defp answer(state, label, result) do
    answer = if label == :prompt or state.answer != nil, do: result

    if answer != nil and (state.interrupted or :gen_server.reqids_size(state.prompts) == 0),
      do: answered(state, answer),
      else: {:noreply, %{state | answer: answer}}
  end

  # The answer to the turn's prompt. An agent still busy with its last turn did not take
  # it, and gets it again unless the turn was stopped.
  defp prompt_answered(state, result) do
    result = if kiro_compacts?(state, state.turn), do: Kiro.answer(result), else: result

    if PromptErrors.busy?(result) and :gen_server.reqids_size(state.prompts) == 0 do
      # What the agent was told with the prompt it did not take goes with the next.
      state = %{state | announced: Map.get(state, :told_before)}

      if state.interrupted,
        do: answer(never_got(state), :prompt, result),
        else: {:noreply, busy_retry(state)}
    else
      answer(state, :prompt, result)
    end
  end

  defp busy_retry(state) do
    Logger.info("#{state.agent} is still busy; run #{state.turn.ids.run} waits for it")
    retry_later(state)

    # The agent answered this turn, so the turn ends with it, whichever is heard first of
    # its end and of a prompt it no longer got (`resends?/1`).
    state |> Map.update!(:turn, &Map.delete(&1, :resend)) |> Map.put(:busy, true)
  end

  defp retry_later(state),
    do:
      Process.send_after(
        self(),
        {:acp_busy_retry, state.turn.ids.run},
        PromptErrors.retry_pause()
      )

  defp busy?(state), do: Map.get(state, :busy, false)

  defp stopped_busy(state) do
    {:noreply, state} =
      answered(%{never_got(state) | interrupted: true}, {:ok, %{"stopReason" => "cancelled"}})

    state
  end

  # The agent took the turn's prompt and went idle on an error, which its answer does not
  # tell; that answer is not waited for. One still busy with the turn before means that one.
  defp went_idle(%{prompt: prompt} = state, error) when prompt not in [nil, false] do
    if busy?(state),
      do: {:noreply, state},
      else: answered(%{state | prompts: :gen_server.reqids_new()}, {:error, error})
  end

  defp went_idle(state, _error), do: {:noreply, state}

  # An idle error that came before the prompt goes out is of an earlier turn. One still on
  # its way then reads the same as this prompt's own, so it does fail the turn.
  defp drop_idle_errors(conn, session) do
    receive do
      {:json_rpc, ^conn,
       {:notification, "session/update",
        %{
          "sessionId" => ^session,
          "update" => %{
            "sessionUpdate" => "state_update",
            "state" => "idle",
            "stopReason" => "error"
          }
        }}} ->
        drop_idle_errors(conn, session)
    after
      0 -> :ok
    end
  end

  # A Grok completion notice settles the turn's prompt when it names that
  # prompt (or names none while exactly one prompt waits) on this session,
  # and the prompt did not already complete. A subagent session's notice, a
  # background task's, and a repeated one settle nothing. The prompt request
  # is abandoned like a steer's: its late answer matches no request here.
  defp grok_prompt_completed(state, notice) do
    waiting = state.turn != nil and state.prompt not in [nil, false]
    named = notice.prompt

    if waiting && grok?(state) && notice.session == state.session_id &&
         named not in state.grok_done &&
         (named == state.grok_prompt ||
            (named in [nil, ""] && :gen_server.reqids_size(state.prompts) == 1)) do
      result =
        if notice.stop == "rate_limit" do
          {:error, %{"code" => -32003, "message" => "Grok usage limit reached. Try again later."}}
        else
          {:ok, %{"stopReason" => grok_stop_reason(notice.stop)}}
        end

      answer(%{state | prompts: :gen_server.reqids_new()}, :prompt, result)
    else
      {:noreply, state}
    end
  end

  # Copilot answers a prompt only once its background shells exit, and says it is idle
  # when its reply is done (upstream #36122): that ends the turn, and the prompt request
  # is abandoned as Grok's is. Only an idle that follows Copilot starting on this prompt
  # counts, as one for the turn before may arrive late, and neither a subagent's
  # (`agentId`) nor a stopped turn's does.
  defp copilot_event(%{prompt: prompt} = state, %{"type" => type} = params)
       when prompt not in [nil, false] and not is_map_key(state, :busy) do
    data = if is_map(params["data"]), do: params["data"], else: %{}
    own? = params["sessionId"] == state.session_id and params["agentId"] in [nil, ""]

    cond do
      not own? or not HalC2.Acp.copilot?(state.agent) ->
        {:noreply, state}

      type == "assistant.turn_start" ->
        {:noreply, Map.put(state, :copilot_started, true)}

      type == "assistant.idle" and data["aborted"] != true and
          Map.get(state, :copilot_started, false) ->
        state = %{state | prompts: :gen_server.reqids_new()}
        answer(state, :prompt, {:ok, %{"stopReason" => "end_turn"}})

      true ->
        {:noreply, state}
    end
  end

  defp copilot_event(state, _params), do: {:noreply, state}

  defp grok_stop_reason(reason)
       when reason in ["cancelled", "end_turn", "max_tokens", "max_turn_requests", "refusal"],
       do: reason

  defp grok_stop_reason(_reason), do: "end_turn"

  # A Grok failure that is not its usage limit keeps Grok's own message and
  # code; only xAI's rate-limit code (-32003, above) reads as a usage limit,
  # never a message that merely mentions one.
  defp grok_failure(state, error, message) do
    if grok?(state) and is_integer(error["code"]),
      do: "#{message} (#{error["code"]})",
      else: message
  end

  # The stop reasons ACP ends an unfinished turn with, and what the thread says of each.
  @unfinished %{
    "refusal" =>
      "The agent refused this request. The agent's next turn won't include this message or its reply.",
    "max_tokens" => "The agent stopped because its reply reached the output token limit.",
    "max_turn_requests" => "The agent stopped because it reached its request limit for this turn."
  }

  defp unfinished(reason),
    do: %{
      "class" => "provider_error",
      "message" => @unfinished[reason],
      "code" => reason,
      "retryable" => nil
    }

  # An error can quote a secret the agent's instance gave it, which neither the log nor the
  # thread is told.
  defp answered(state, {:error, reason}),
    do: ended_with(state, {:error, HalC2.ProviderSecrets.hide(reason, state.agent)})

  defp answered(state, result), do: ended_with(state, result)

  defp ended_with(state, result) do
    {status, failure} =
      case result do
        _ when state.interrupted ->
          {"interrupted", nil}

        # Not the user's stop. A built-in agent's stays told as one.
        {:ok, %{"stopReason" => "cancelled"}} ->
          {if(registry?(state), do: "cancelled", else: "interrupted"), nil}

        # The agent ended without finishing (upstream #28797).
        {:ok, %{"stopReason" => reason}} when is_map_key(@unfinished, reason) ->
          {"failed", unfinished(reason)}

        {:ok, %{"stopReason" => _}} ->
          {"completed", nil}

        {:ok, _} ->
          {"failed", "#{HalC2.Acp.label(state.agent)} did not say how its turn ended"}

        # The agent ended before it answered, and its connection says how.
        {:error, %{"ended" => true} = error} ->
          {"failed", exit_failure(state, error)}

        {:error, %{"message" => message} = error} when is_binary(message) ->
          {"failed",
           usage_limit(state, error) || cursor_failure(state, error) ||
             prompt_failure(state, error)}

        {:error, %{} = error} ->
          {"failed", usage_limit(state, error) || prompt_failure(state, error)}

        # The agent's process went away before it answered.
        {:error, :closed} ->
          log_ending(state, :closed)
          {"failed", "#{HalC2.Acp.label(state.agent)} exited unexpectedly"}

        {:error, reason} ->
          {"failed", format(reason)}
      end

    # Antigravity answers a turn an error ended like any other, but records the error.
    recorded =
      if match?({:ok, _}, result) and status not in ["interrupted", "cancelled"],
        do: TurnRecord.failure(state.turn[:record], System.system_time(:millisecond))

    {status, failure} = if recorded, do: {"failed", recorded}, else: {status, failure}
    state = drop_lost_session(state, recorded)

    # A run the agent itself cancelled (not the user's stop) cancels its subagents.
    cancelled = not state.interrupted and match?({:ok, %{"stopReason" => "cancelled"}}, result)
    state = record_turn(%{state | prompt: nil, agent_cancelled: cancelled})
    state = state |> prompt_usage(result) |> turn_usage(result, status)
    state = compacted(state, status)

    # Grok may still owe the turn word of its background work.
    if status == "completed" and grok?(state) do
      {:noreply, grok(state, :answered)}
    else
      # Cancelling an Antigravity turn does not reach a command it left in the background.
      keeps_work? =
        status == "completed" or
          (status == "interrupted" and antigravity_turn?(state) and not ended?(result))

      state = if keeps_work?, do: keep_work(state), else: state
      state = end_turn(state, status, failure)
      # Any other turn that did not complete takes its background work, and earlier
      # turns', down.
      state = if keeps_work?, do: state, else: stop_work(state, status)

      cond do
        ended?(result) ->
          {:noreply, dropped(state)}

        # The dropped conversation's runtime goes with it: a connection holding no
        # session can never be kept, and the next turn launches another anyway.
        match?(%{"code" => "checkpoint_lost"}, recorded) ->
          conn = state.conn
          state = dropped(state)
          if conn, do: Connection.stop(conn)
          {:noreply, state}

        # Its next prompt starts Copilot again, on the thread's saved session.
        status == "failed" and HalC2.Acp.copilot?(state.agent) and
            PromptErrors.session_lost?(result) ->
          conn = state.conn
          state = dropped(state)
          Connection.stop(conn)
          {:noreply, state}

        true ->
          {:noreply, state}
      end
    end
  end

  # The tokens a turn used, from ACP's prompt answer, beside the context fill its
  # `usage_update` left on the provider turn. Only Cursor's sidecar is known to count a
  # whole run there (upstream #36323); other agents' counts are not guessed at. A turn
  # with no fill gets none: a run's total is not how full the context is, which is what
  # `usedTokens` tells `HalC2.Orchestration.Handoff`.
  defp prompt_usage(%{turn: %{ids: ids}} = state, {:ok, %{"usage" => %{} = usage}}) do
    if HalC2.Acp.driver(state.agent) == "cursor" do
      count = fn key -> if is_integer(usage[key]) and usage[key] >= 0, do: usage[key] end

      totals =
        Map.reject(
          %{
            "inputTokens" => count.("inputTokens"),
            "cachedInputTokens" => count.("cachedReadTokens"),
            "outputTokens" => count.("outputTokens"),
            "reasoningOutputTokens" => count.("thoughtTokens")
          },
          fn {_, value} -> value == nil end
        )

      commit(state, fn stream ->
        [
          match?(
            %{"tokenUsage" => %{"usedTokens" => _}},
            HalC2.StreamState.get(stream, "provider-turn")[ids[:provider_turn]]
          ) &&
            Orchestration.upsert(
              stream,
              "provider-turn",
              ids.provider_turn,
              &Map.update!(&1, "tokenUsage", fn usage -> Map.merge(usage, totals) end)
            )
        ]
      end)

      state
    else
      state
    end
  end

  defp prompt_usage(state, _result), do: state

  # What an OpenCode or a registry agent's turn used, with how much of the turn that
  # counts. Subagents, this turn's and those still working from an earlier one, are named
  # but not counted.
  defp turn_usage(%{turn: %{ids: ids}} = state, result, status) do
    reported = with {:ok, %{"usage" => usage}} <- result, do: usage

    usage =
      cond do
        opencode?(state) -> OpenCode.turn_usage(reported, Map.get(state, :opencode), status)
        registry?(state) -> PromptUsage.turn(state.agent_id, reported, status)
        true -> nil
      end

    if usage do
      usage = Map.put(usage, "hasSubagents", state.subagents != %{})

      commit(state, fn stream ->
        [
          HalC2.StreamState.get(stream, "provider-turn")[ids[:provider_turn]] &&
            Orchestration.upsert(
              stream,
              "provider-turn",
              ids.provider_turn,
              &Map.put(&1, "turnTokenUsage", usage)
            )
        ]
      end)
    end

    state
  end

  # The connection failed the call because the agent ended (`HalC2.JsonRpc.Connection`
  # marks those errors `"ended"`): it is on its way out, and the next message starts
  # the agent afresh rather than waiting on it. An error the agent answers itself,
  # with or without a code, leaves it running.
  defp ended?({:error, :closed}), do: true
  defp ended?({:error, %{"ended" => true}}), do: true
  defp ended?(_result), do: false

  # A registry agent's exit keeps the ACP client's words (`exits/1`), with what it last
  # wrote to its error output. The log keeps all of it; the failure the end that fits
  # beside the exit, in the 4,096 characters a thread keeps of one
  # (`HalC2.Orchestration.UserFacingErrors`). A built-in agent's is told as every
  # provider's is, in the shape the driver's own failures have.
  defp exit_failure(state, %{"message" => message} = error) do
    label = HalC2.Acp.label(state.agent)

    if HalC2.Acp.driver(state.agent) == "acpRegistry" and error["stderr"] != nil do
      Logger.warning("#{label} failed: #{message}\n#{HalC2.Acp.Stderr.redact(error["stderr"])}")
      HalC2.Acp.Stderr.last_words(message, error)
    else
      log_ending(state, error)
      message = ProviderEnding.exited(label, error) || message
      cursor_failure(state, %{error | "message" => message}) || message
    end
  end

  defp log_ending(state, reason),
    do:
      ProviderEnding.log(
        HalC2.Acp.driver(state.agent),
        state.thread_id,
        state.turn != nil,
        reason
      )

  # Its exit, when it comes, no longer matches `state.conn` and is ignored.
  defp dropped(%{conn: conn} = state) when is_pid(conn) do
    Process.unlink(conn)
    released(%{state | conn: nil, session_id: nil, prompt: nil, server: nil})
  end

  defp dropped(state), do: state

  # OpenCode 2 names why a prompt failed (`data.errorName`): its quota, rate-limit and
  # plan-limit stops are usage limits, with no reset time it does not give. A Claude plan
  # spent through OpenCode says so only in its message, with the reset time it names.
  @opencode_limits ~w(provider.quota provider.rate-limit provider.free-limit provider.go-limit
                      provider.budget-limit provider.model-budget-limit provider.chatgpt-limit)

  defp usage_limit(state, %{"code" => -32003} = error) do
    # xAI's rate limit; another agent's error of that code is its own.
    if grok?(state),
      do: "Grok usage limit reached. Try again later.",
      else: usage_limit(state, Map.delete(error, "code"))
  end

  defp usage_limit(state, %{"message" => message} = error) when is_binary(message) do
    # Only OpenCode's errors are read this way, and a JSON-RPC `data` need not be a
    # map: check the driver first, then match its shape instead of walking into it.
    if HalC2.Acp.driver(state.agent) == "opencode" do
      name =
        case error do
          %{"data" => %{"errorName" => name}} -> name
          _ -> nil
        end

      # A quota stop the provider answered 402 is a payment problem, not a limit
      # that resets: it stays a provider error in its own words.
      status =
        case error do
          %{"data" => %{} = data} -> data["statusCode"] || data["status"]
          _ -> nil
        end

      if (name in @opencode_limits and status != 402) or
           message =~ ~r/\bYou've hit your \w+ limit\b/ do
        %{
          "class" => "usage_limit",
          "message" => message,
          "code" => name || "usage_limit",
          "retryable" => nil,
          "resetAt" => reset_at(message)
        }
      end
    end
  end

  defp usage_limit(_state, _error), do: nil

  # The turn's one retry row, on its latest attempt. OpenCode takes a retry back
  # (`"opencode/retry": null`) as each attempt's step starts, which a failed attempt's does
  # right before the next retry is announced, so that says nothing of how it went: the row
  # settles on what the turn does next, or with it (`TurnWriter.retrying/2`).
  defp opencode_retry(state, attempt, retry) do
    error = if is_map(retry["error"]), do: retry["error"], else: %{}
    message = meta(error["message"], "The model request failed.")

    # As the failure of a turn that runs out of retries is read.
    failure =
      usage_limit(state, %{
        "message" => message,
        "data" => %{"errorName" => error["type"], "status" => error["status"]}
      }) ||
        %{
          "class" => "provider_error",
          "message" => message,
          "code" => meta(error["type"], nil)
        }

    provider_retry(state, failure, attempt, retry_delay(retry["nextRetryAt"]))
  end

  defp retry_native(state), do: "terminal-failure:#{state.turn.ids.provider_turn}"

  defp provider_retry(%{interrupted: true} = state, _failure, _attempt, _delay), do: state

  defp provider_retry(state, failure, attempt, delay) do
    fields = %{
      "title" => "Provider retry",
      "failure" => Map.put(failure, "retryable", true),
      "retry" => %{"attempt" => attempt, "maxAttempts" => nil, "retryDelayMs" => delay}
    }

    native = retry_native(state)
    state = state |> next_segment(native) |> flush() |> ensure_item(native, :error, fields)
    %{id: item_id} = item = state.items[native]
    state = %{state | items: Map.put(state.items, native, Map.put(item, :attempt, attempt))}
    running = Map.merge(fields, %{"status" => "running", "updatedAt" => Entities.now()})

    commit(state, fn stream ->
      [Orchestration.upsert(stream, "turn-item", item_id, &Map.merge(&1, running))]
    end)

    retrying(state, native)
  end

  defp retry_delay(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, next, _} -> max(DateTime.diff(next, DateTime.utc_now(), :millisecond), 0)
      _ -> nil
    end
  end

  defp retry_delay(_at), do: nil

  # A failed Cursor run fails the turn with Cursor's own message, as an error
  # item a thread that delegated the turn reads its result from.
  defp cursor_failure(state, %{"message" => message} = error) when is_binary(message) do
    if HalC2.Acp.driver(state.agent) == "cursor" do
      %{
        "class" => "provider_error",
        "message" => message,
        # Cursor's own code rides in the RPC error's `data` (cursor-acp forwards
        # the SDK's); the RPC code itself is always -32603 and says nothing.
        "code" =>
          case error do
            %{"data" => %{"code" => code}} when is_binary(code) and code != "" -> code
            %{"code" => code} when is_binary(code) and code != "" -> code
            _ -> "cursor_run_failed"
          end,
        "retryable" => nil
      }
    end
  end

  defp cursor_failure(_state, _error), do: nil

  # How a failed prompt reads in the thread. OpenCode's own words are kept, except
  # an error with no message of its own (a model provider's error page names itself
  # in its title and status, and "<none>" is no message): that gets a plain sentence
  # instead of the raw payload, or of nothing at all.
  # A registry agent's is kept with its code.
  defp prompt_failure(state, error) do
    message = error["message"]

    text =
      if is_binary(message) and not blank_message?(message),
        do: grok_failure(state, error, message),
        else: detail_failure(state, error)

    cond do
      state.agent_id == "mistral-vibe" -> PromptErrors.vibe_failure(text, error["code"])
      registry?(state) -> PromptErrors.failure(text, error["code"])
      true -> text
    end
  end

  defp blank_message?(message),
    do: String.trim(message) in ["", "<none>", "none"]

  defp detail_failure(state, error) do
    data = if is_map(error["data"]), do: error["data"], else: %{}
    status = data["statusCode"] || data["status"]

    title =
      with body when is_binary(body) <-
             data["responseBody"] || data["body"] || data["response"] || data["html"],
           [_, title] <- Regex.run(~r/<title[^>]*>\s*(.+?)\s*<\/title>/is, body) do
        String.trim(title)
      else
        _ -> nil
      end

    cond do
      title && is_integer(status) ->
        "#{title} (HTTP #{status})"

      is_integer(status) ->
        "#{HalC2.Acp.label(state.agent)}'s model provider failed the request (HTTP #{status})."

      true ->
        "#{HalC2.Acp.label(state.agent)} session failed without an error payload."
    end
  end

  defp reset_at(message) do
    with [_, at] <- Regex.run(~r/Resets at (\d{4}-\d\d-\d\dT\S+Z)/, message),
         {:ok, reset, _} <- DateTime.from_iso8601(at) do
      HalC2.Projection.JS.iso(DateTime.to_unix(reset, :millisecond))
    else
      _ -> nil
    end
  end

  # The runtime or its provider plugin's supervisor crashed (not a stop): the turn
  # it was running ends, with what was buffered, so the thread shows the session is gone.
  # The agent's subagents ran in its process and end with it.
  # Background work stops with the agent process either way (released when idle, or
  # stopped with its thread); when the MC itself stops, its next boot ends what is
  # left (`HalC2.Orchestration.Recovery`).
  #
  # It leaves the registry first, as a release does: the turn it fails here lets the
  # thread's queue start the next one while this runtime still stops its agent, and a
  # lookup must start a new runtime for it, not hand it this one.
  @impl true
  def terminate(reason, %{turn: turn} = state) when turn != nil do
    Registry.unregister(@registry, state.thread_id)
    state = state |> ClientAccess.stop() |> leave_children()
    Durable.leaving(state, &flush(&1, :timer))
    # The agent of an MC that stops keeps its connections for the next one; the bridge
    # goes with this process.
    unless HalC2.Orchestration.Recovery.stopping?(), do: close_mcp_bridge(state)

    unless reason in [:normal, :shutdown] or match?({:shutdown, _}, reason) do
      session_ended(state, :failed)

      for {_, %{done: false, sub: sub}} <- state.subagents,
          do: NativeSubagent.finish(sub, "failed", nil)

      end_turn(state, "failed", "#{HalC2.Acp.label(state.agent)}'s session ended unexpectedly.")
    end

    :ok
  after
    stop_conn(state)
  end

  def terminate(reason, state) do
    Registry.unregister(@registry, state.thread_id)
    state = state |> ClientAccess.stop() |> leave_children()
    Durable.leaving(state, &flush(&1, :timer))
    # A form can wait on the user after its turn ended.
    session_stopped(state, reason)
    # The agent of an MC that stops keeps its connections for the next one; the bridge
    # goes with this process.
    unless HalC2.Orchestration.Recovery.stopping?(), do: close_mcp_bridge(state)
    # Stopping with the MC, its work goes on in the program, or the next boot ends it.
    unless HalC2.Orchestration.Recovery.stopping?(), do: end_work(state, "interrupted")
    :ok
  catch
    _, _ -> :ok
  after
    stop_conn(state)
  end

  # The agent goes before the runtime does, helpers and all (`Subprocess.stop/2`): left
  # to its link, its stop would race the MC's own.
  defp stop_conn(%{conn: conn}) when is_pid(conn), do: Connection.stop(conn)
  defp stop_conn(_state), do: :ok

  @impl true
  def code_change(_old, state, _extra), do: {:ok, migrate(state)}

  # Every older state shape migrates forward here; v2 added the agent's mode.
  defp migrate(%{v: @state_version} = state), do: state

  defp migrate(%{v: 1} = state),
    do: state |> Map.put_new(:mode, nil) |> Map.put(:v, 2) |> migrate()

  defp migrate(%{v: 2} = state),
    do: state |> Map.put_new(:announce, false) |> Map.put(:v, 3) |> migrate()

  defp migrate(%{v: 3} = state),
    do: state |> Map.put_new(:allowed, MapSet.new()) |> Map.put(:v, 4) |> migrate()

  defp migrate(%{v: 4} = state),
    do: state |> Map.put_new(:options, []) |> Map.put(:v, 5) |> migrate()

  defp migrate(%{v: 5} = state),
    do:
      state
      |> Map.merge(%{subagents: %{}, orphans: %{}, config: %{}})
      |> Map.put(:v, 6)
      |> migrate()

  # An agent started before v7 runs no OpenCode server; its turns go unrecorded.
  defp migrate(%{v: 6} = state),
    do: state |> Map.merge(%{server: nil, leaf: :unknown}) |> Map.put(:v, 7) |> migrate()

  defp migrate(%{v: 7} = state),
    do: state |> Map.put_new(:tasks, %{}) |> Map.put(:v, 8) |> migrate()

  # Planning modes are read from the session's next config options.
  defp migrate(%{v: 8} = state),
    do: state |> Map.merge(%{plan_modes: %{}, build_modes: %{}}) |> Map.put(:v, 9) |> migrate()

  defp migrate(%{v: 9} = state),
    do: state |> Map.merge(%{v: 10, prompts: :gen_server.reqids_new(), answer: nil}) |> migrate()

  defp migrate(%{v: 10} = state),
    do: state |> Map.merge(%{v: 11, last_run: nil}) |> migrate()

  defp migrate(%{v: 11} = state),
    do:
      state
      |> Map.merge(%{v: 12, model_method: "session/set_config_option"})
      |> migrate()

  defp migrate(%{v: 12} = state),
    do: state |> Map.merge(%{v: 13, kimi: Kimi.agent?(state.agent)}) |> migrate()

  defp migrate(%{v: 13} = state),
    do: state |> Map.merge(%{v: 14, wire: nil}) |> migrate()

  defp migrate(%{v: 14} = state), do: state |> Map.merge(%{v: 15, temp_dir: nil}) |> migrate()

  # The MCP-over-ACP bridge and the instruction state the last prompt announced.
  defp migrate(%{v: 15} = state),
    do:
      state
      |> Map.merge(%{v: 16})
      |> Map.put_new(:mcp_bridge, nil)
      |> Map.put_new(:announced, nil)
      |> Map.put_new(:temp_dir, nil)
      |> migrate()

  defp migrate(%{v: 16} = state), do: state |> Map.merge(%{v: 17, titled: nil}) |> migrate()

  defp migrate(%{v: 17} = state),
    do:
      state
      |> Map.merge(%{v: 18, grok_prompt: nil, grok_seq: 0, grok_done: []})
      |> migrate()

  # Older ACP session modes are read from the session's next options.
  defp migrate(%{v: 18} = state),
    do: state |> Map.merge(%{v: 19, legacy_modes: nil}) |> migrate()

  # Whether the agent itself cancelled the last run; states from before it lack the key.
  defp migrate(%{v: 19} = state),
    do: state |> Map.put_new(:agent_cancelled, false) |> Map.put(:v, 20) |> migrate()

  # A runtime from before knows its instance, and its agent is the one it names now.
  defp migrate(%{v: 20} = state),
    do:
      state
      |> Map.merge(%{v: 21, agent_id: agent_id(state[:agent])})
      |> migrate()

  # An agent launched before workspace trust was launched trusted.
  defp migrate(%{v: 21} = state), do: state |> Map.merge(%{v: 22, trusted: true}) |> migrate()

  # A runtime from before review budgets has counted nothing toward one.
  defp migrate(%{v: 22} = state),
    do: state |> Map.put_new(:review_spent, %{}) |> Map.put(:v, 23) |> migrate()

  # A runtime from before the launch folder was kept knows no folder to compare a
  # turn's with, so its live session is kept.
  defp migrate(%{v: 23} = state),
    do: state |> Map.put_new(:cwd, nil) |> Map.put(:v, 24) |> migrate()

  defp migrate(%{v: 24} = state),
    do: state |> Map.put_new(:last_ids, nil) |> Map.put(:v, 25) |> migrate()

  # What ran before is known to `tasks` alone: the module hears of it as running.
  defp migrate(%{v: 25} = state) do
    work =
      if state.turn, do: elem(GrokWork.handle(GrokWork.new(), :turn), 0), else: GrokWork.new()

    work =
      Enum.reduce(Map.keys(state.tasks), work, fn task, work ->
        work |> GrokWork.handle({:started, task, %{}}) |> elem(0)
      end)

    state
    |> Map.put_new(:grok_work, work)
    |> Map.put_new(:finished, [])
    |> Map.put(:v, 26)
    |> migrate()
  end

  # Of a task that ended before, nothing more is waited for, as it was then.
  defp migrate(%{v: 26} = state) do
    ended =
      Enum.map(state.grok_work.ended, fn
        {task, status} -> {task, status, []}
        entry -> entry
      end)

    state
    |> Map.merge(%{v: 27, grok_work: %{state.grok_work | ended: ended}})
    |> Map.put_new(:ended_tasks, [])
    |> migrate()
  end

  # A runtime from before has logged no dropped update.
  defp migrate(%{v: 27} = state),
    do: state |> Map.put_new(:warned, []) |> Map.put(:v, 28) |> migrate()

  # One from before showed none of the replies OpenCode 1 makes unasked.
  defp migrate(%{v: 28} = state) do
    state
    |> Map.merge(%{v: 29, replies: %OpenCode.Replies{}, early_ends: %{}})
    |> migrate()
  end

  # One from before followed none of the commands OpenCode 2 leaves running.
  defp migrate(%{v: 29} = state),
    do: state |> Map.merge(%{v: 30, shells: %OpenCode.Shells{}}) |> migrate()

  defp agent_id(nil), do: nil
  defp agent_id(instance), do: HalC2.Acp.agent_id(instance)

  # --- session -------------------------------------------------------------------

  # Everything a turn needs before its prompt: its session open, on the model and the
  # options picked.
  defp ready(state, turn) do
    driver = turn.ids.driver

    with :ok <- Antigravity.check_turn(turn),
         :ok <- OpenCode.check_turn(turn),
         :ok <- check_signed_in(state, driver),
         {:ok, state} <- ensure_session(state, turn),
         :ok <- goes_on(state, turn),
         :ok <- can_compact(state, turn),
         {state, turn} = settle_carried(state, turn),
         state = shown_for(%{state | turn: turn}, turn),
         {:ok, state} <- check_model(state, driver, turn.model),
         {:ok, state} <- select_model(state, turn.model),
         # The options are the model's: none is set on the one the session is still on.
         :ok <- applied(state),
         state = set_options(state, turn),
         {:ok, state} <- set_session_options(state, turn),
         {:ok, state} <- within_cap(state),
         state = set_parameters(state, turn),
         :ok <- applied(state),
         do: {:ok, Map.delete(state, :shown), turn}
  end

  # A resume (`Handoff.bare_resume?/1`) is a prompt with nothing in it, which OpenCode 1
  # runs its session on for. Nothing shows another version, or agent, takes one. A session
  # opened in place of a lost one is handed the thread instead (`handed/2`).
  defp goes_on(state, turn) do
    if (opencode?(state) and state[:opencode] == 1) or Map.get(state, :fresh_start, false) or
         not Handoff.bare_resume?(turn),
       do: :ok,
       else:
         {:refused,
          "This provider cannot resume without a new message. Send a message to continue.", state}
  end

  # A `/compact` for a Kiro that has no request for it is refused in the words of every
  # provider that cannot compact. Which Kiro this is, only its launch tells.
  defp can_compact(state, turn) do
    if kiro_compacts?(state, turn) and not Kiro.compacts?(state.capabilities),
      do: {:refused, Compact.unsupported(message(turn), []), state},
      else: :ok
  end

  defp kiro_compacts?(state, turn),
    do:
      registry?(%{state | turn: turn}) and Kiro.agent?(state.agent_id, state.capabilities) and
        compact?(turn)

  # Whether the turn's message is `/compact` alone.
  defp compact?(turn), do: Compact.bare(message(turn)) == "/compact"

  defp message(turn),
    do: %{"text" => turn.text, "attachments" => Map.get(turn, :attachments, [])}

  # The agent the turn was to go on with can turn out to have ended at any call that leads
  # to the prompt. Nothing was sent, so the turn starts once more, on a new agent; one
  # started for the turn that ends fails it. A stop that came meanwhile starts no agent.
  defp ready_once_more({:error, reason, %{conn: conn} = state}, %{conn: conn}, turn)
       when conn != nil and not is_binary(reason) do
    cond do
      not ended?({:error, reason}) or not starts_again?(state) ->
        {:error, reason, state}

      stopping?(state) or run_ended?(state) ->
        {:stopped, agent_gone(state, reason)}

      true ->
        Logger.info("#{state.agent} ended before run #{turn.ids.run} was sent; starts another")
        ready(Map.merge(agent_gone(state, reason), %{turn: turn, unapplied: []}), turn)
    end
  end

  defp ready_once_more(readied, _began, _turn), do: readied

  # A session the agent no longer had starts afresh with the whole thread, once
  # nothing stands between the turn and the agent: a turn the session would not
  # switch models for leaves that to the next.
  defp handed(state, turn) do
    state
    |> AppliedModel.record(state.model)
    |> HalC2.Orchestration.Handoff.fresh_start(turn)
  end

  # Fails the turn `ready/2` refused, the runtime's state before it `state`. The agent was
  # not sent its prompt, whether the run had started (`resend/2`) or not.
  defp not_ready(state, {:error, message}) when is_binary(message) do
    finish(ContinuationRetry.refused(state), "failed", message)
    %{state | turn: nil}
  end

  # Refused before the agent heard of it, in words that need no agent's name.
  defp not_ready(_state, {:refused, %{} = failure, state}) do
    finish(never_got(state), "failed", failure)
    %{state | turn: nil}
  end

  defp not_ready(_state, {:refused, message, state}) do
    finish(never_got(state), "failed", HalC2.ProviderSecrets.hide(message, state.agent))
    %{state | turn: nil}
  end

  defp not_ready(_state, {:error, reason, state}) do
    driver = state.turn.ids.driver
    state = state |> never_got() |> ContinuationRetry.refused(reason)
    instance = Entities.instance(state.turn.ids)
    reason = driver |> Antigravity.failure(reason) |> HalC2.ProviderSecrets.hide(instance)
    Logger.warning("#{driver} turn failed to start: #{redacted(instance, reason)}")
    label = HalC2.Acp.label(driver)

    opening = ProviderEnding.opening(label, reason)

    failure =
      cond do
        opening || reason == :closed ->
          reason

        HalC2.Subprocess.Priority.not_started?(reason) ->
          HalC2.Subprocess.Priority.binary_hint(label)

        true ->
          format(reason)
      end

    # An agent that died starting adds what it last printed.
    failure = HalC2.Acp.Stderr.last_words(opening || start_failure(label, failure), reason)
    finish(state, "failed", failure)
    %{state | turn: nil}
  end

  # A signed-out registry agent is not started for a thread: it could only refuse the
  # session, and the thread says why instead. One set to a sign-in method is: it may sign in
  # with it by itself (`open_signed_in/2`).
  defp check_signed_in(%{conn: conn}, _instance) when conn != nil, do: :ok

  defp check_signed_in(_state, instance) do
    if HalC2.Acp.signed_out?(instance) and SessionSignIn.configured(instance) == nil,
      do:
        {:error,
         "#{HalC2.Acp.label(instance)} is not signed in. Sign in to it in the provider's settings, then send the message again."},
      else: :ok
  end

  # The agent's permission mode is set when it starts, so a new mode means a new process.
  # So does a changed MCP credential: the header, env and bridge the live
  # session carries would otherwise keep a token the flipped setting revoked. And so
  # does an instance pointed at another registry agent: the next turn runs that one.
  # And so does a change of the project's trust, which sets the agent's project
  # switches: a revoked project's configuration is not kept, a trusted one's is loaded.
  # And so does a turn in another folder than the agent's, as after a move into a
  # worktree: the agent resumes its session there (upstream #34794).
  defp keeps_session?(%{conn: conn, session_id: sid, agent: agent, mode: mode} = state, turn)
       when conn != nil and sid != nil and agent == turn.ids.driver and mode == turn.runtime_mode do
    HalC2.Mcp.prepared?(state.thread_id, Entities.instance(turn.ids)) and
      agent_id(agent) == state.agent_id and
      state.trusted == turn_trusted(turn, state.trusted) and
      state.cwd in [nil, Map.get(turn, :cwd)]
  end

  defp keeps_session?(_state, _turn), do: false

  # The agent's launch and its session's servers share one project environment
  # load (`HalC2.ProjectEnvironment.once/1`).
  defp ensure_session(state, turn) do
    if keeps_session?(state, turn),
      do: {:ok, state},
      else: HalC2.ProjectEnvironment.once(fn -> launch_session(state, turn) end)
  end

  defp launch_session(state, turn) do
    driver = turn.ids.driver

    with {:ok, state} <- launch(state, driver, turn.runtime_mode, turn) do
      with :ok <- authenticate(state, driver),
           {:ok, forked} <- fork_first(state, turn),
           {:ok, session_id, state} <- open_signed_in(state, forked) do
        state = orphaned_subagents(state, session_id)

        # A session in place of a lost one is the thread's once it has been handed the
        # thread (`handed_fresh/2`): until then a new runtime finds the lost one again.
        if session_id != turn.native_thread_id and not Map.get(state, :fresh_start, false),
          do: record_session(state, session_id)

        Antigravity.opened(state.conn, session_id, driver, turn.runtime_mode, state.options)

        {:ok,
         answer_children(%{
           state
           | session_id: session_id,
             announce: announce?(state, turn),
             announced: nil
         })}
      else
        # The credential minted for a session that failed to open is revoked:
        # nothing live holds it, and it must not outlive the attempt.
        {failed, reason, state} when failed in [:error, :refused] ->
          HalC2.Mcp.revoke(state.thread_id, Entities.instance(turn.ids))
          {failed, reason, state}
      end
    else
      {:error, reason, state} ->
        HalC2.Mcp.revoke(state.thread_id, Entities.instance(turn.ids))
        {:error, reason, state}
    end
  end

  # An agent that refuses its sign-in stays blocked in `authenticate`, so it is stopped
  # and the next turn sees the instance as signed out.
  defp authenticate(state, driver) do
    case Antigravity.authenticate(state.conn, driver) do
      :ok ->
        :ok

      {:error, reason} ->
        Connection.stop(state.conn)
        {:error, reason, released(%{state | conn: nil, session_id: nil, server: nil})}
    end
  end

  # An agent that dies, as it starts or later, can stop its connection before a call
  # reaches it; the call then fails with how the agent ended (`Connection.gone/2`). One it
  # does not answer in time exits.
  defp native_call(conn, method, params, timeout \\ nil) do
    if timeout,
      do: Connection.call(conn, method, params, timeout),
      else: Connection.call(conn, method, params)
  catch
    :exit, reason -> Connection.gone(conn, reason)
  end

  # A registry agent's connection fails its calls with how the agent ended, in the ACP
  # client's words ("ACP process exited with code 1", "ACP input stream ended."), and
  # keeps its error output for the failure. A line of it that is not JSON ends it too.
  # It alone may be of either protocol generation.
  # Built-in agents keep their own wording.
  defp exits(instance) do
    if HalC2.Acp.driver(instance) == "acpRegistry",
      do: [
        program: "ACP",
        stderr_tail: :whole,
        eof_grace: 100,
        strict: true,
        generations: true
      ],
      else: []
  end

  # A new agent process for `instance` in the working directory of `context` (a turn,
  # or a rewind's plan), initialized; OpenCode's serves its HTTP API.
  defp launch(state, instance, mode, %{cwd: cwd} = context) do
    # The old process's background work ends with it: its ends arrive on this
    # runtime's connection, so the stopped process's exit can no longer name it.
    # OpenCode's subagents are the exception: they are child sessions, not the
    # process's, so the new process loads the session they run in and their ends
    # still arrive matched by session id (`opencode_child/2`). Grok's and Kimi's run
    # in the process that spawned them and stop with it.
    state =
      if state.conn do
        Connection.stop(state.conn)

        if opencode?(state),
          do: end_tool_tasks(state, "interrupted"),
          else: end_work(state, "interrupted")
      else
        state
      end

    # The old session's MCP-over-ACP connections end with it; the next one
    # starts a fresh bridge with the credential this launch prepares.
    state = state |> ClientAccess.stop() |> close_mcp_bridge()
    release_temp(state)
    state = %{state | conn: nil, session_id: nil, server: nil, temp_dir: nil}
    trusted = turn_trusted(context, false)

    review? = Map.get(context, :review_sandbox) == true
    kept = if state.agent == instance, do: state[:client]
    client = ClientAccess.new(instance, context, state.thread_id, kept)
    HalC2.Acp.Discovery.interrupt(instance)

    with {:ok, command, env} <-
           HalC2.Acp.command(instance, mode, trusted: trusted, review: review?),
         # The way back to HAL-C2's tools from the agent's terminal
         # (`HalC2.Mcp.AcpServers`): the MCP address, its credential and the
         # command to run one call with.
         mcp = HalC2.Mcp.for_agent(state.thread_id, instance),
         env =
           env ++
             HalC2.Mcp.AcpServers.build(%{}, mcp).env ++
             [{"HAL_C2_THREAD_ID", state.thread_id}],
         agent = command,
         {command, env, server} = serve_opencode(instance, command, env),
         env = HalC2.ProjectEnvironment.for_turn(context, env, command),
         env = project_config_off(instance, trusted, env),
         :ok = project_config_notice(instance, trusted, context),
         workers_only = HalC2.Mcp.workers_only?(mcp),
         env = opencode_permissions(instance, workers_only, mode, env, review?),
         env = grok_subagents(instance, workers_only, env),
         # In an agent sandbox no other copy takes over.
         cli = if(Map.get(context, :contain) == nil, do: HalC2.Acp.starting(instance, agent)),
         {:started, {:ok, conn}, _cli} <-
           {:started,
            Connection.start_link(
              Keyword.merge(
                [
                  cmd: command,
                  handler: self(),
                  cd: cwd,
                  env: env,
                  cli: cli,
                  dialect: :v2,
                  log: HalC2.ProviderLog.for_agent(state.thread_id, instance),
                  durable: state.thread_id,
                  # The agent sandbox the project asks for (`HalC2.AgentSandbox`), or nil.
                  contain: Map.get(context, :contain),
                  program: HalC2.Acp.label(instance),
                  # Why an agent that died as it started died (`HalC2.ProviderCli`).
                  stderr_tail: true,
                  stderr_prefix: Antigravity.stderr_prefix(instance)
                ],
                # A registry agent's own wording of its exit wins over the label.
                exits(instance)
              )
            ), cli},
         {:started, {:ok, init}, _cli} <-
           {:started,
            native_call(conn, "initialize", %{
              "protocolVersion" => 1,
              "clientCapabilities" =>
                %{
                  # A sign-in page the agent asks for shows on the provider
                  # (`HalC2.Acp.UrlAuth`), a form as questions in the thread
                  # (`HalC2.Acp.Form`).
                  "elicitation" => %{"url" => %{}, "form" => %{}},
                  # An agent sends its notices only to a client that takes them.
                  "session" => %{"notices" => %{}},
                  # An agent in a sandbox reads files itself. A registry agent writes
                  # files and runs commands through HAL-C2; every other does both itself.
                  "fs" => %{
                    "readTextFile" => not contained?(context),
                    "writeTextFile" => client != nil
                  },
                  "terminal" => client != nil
                }
                |> Map.merge(own_capabilities(instance))
                # A sandboxed review's agent asks the user for nothing.
                |> Map.drop(if(review?, do: ["elicitation"], else: [])),
              "clientInfo" => HalC2.Acp.client_info(instance)
            }), cli},
         :ok = HalC2.ProviderCli.worked(cli),
         _ = Antigravity.started(instance, init),
         {:ok, server} <- served(instance, agent, server, init, conn, context) do
      # The thread now runs on the instance's sign-in, which a sign-out closes
      # (`HalC2.Acp.Antigravity.stop_sessions/2`).
      Registry.update_value(@registry, state.thread_id, fn _ -> instance end)

      {:ok,
       %{
         state
         | conn: conn,
           warned: [],
           agent: instance,
           agent_id: agent_id(instance),
           kimi: Kimi.agent?(instance),
           mode: mode,
           trusted: trusted,
           cwd: cwd,
           server: server,
           temp_dir:
             if(Antigravity.antigravity?(instance),
               do: HalC2.Acp.Antigravity.runtime_tmp(env)
             ),
           capabilities: init["agentCapabilities"] || %{}
       }
       |> Map.put(:plan_prefixes, HalC2.Acp.GrokPlan.prefixes(env))
       |> Map.put(:review, review?)
       # Whether the session is kept to HAL-C2's workers, read once for it.
       |> Map.put(:workers_only, workers_only)
       |> Map.put(:client, client)
       |> Map.put(:auth_methods, init["authMethods"])
       # What release this is, nil for a runtime an upgrade carried (`prompt_capabilities/1`).
       |> Map.put(:release, get_in(init, ["agentInfo", "version"]))
       # OpenCode's major version, nil until known (a runtime an upgrade carried has none).
       |> Map.put(:opencode, OpenCode.major(get_in(init, ["agentInfo", "version"])))}
    else
      # An OpenCode 1 taken for a 2 (its program was put back since) starts again, with
      # its server.
      {:unserved, conn} ->
        Connection.stop(conn)
        launch(state, instance, mode, Map.put(context, :server_asked, true))

      # Another installed copy takes the place of one that died as it started; an
      # OpenCode whose database was locked is tried again.
      {:started, {:error, reason}, cli} ->
        again = Map.get(context, :again, 0)

        case HalC2.Acp.failover(instance, cli, reason, again) do
          :next -> launch(state, instance, mode, context)
          :again -> launch(state, instance, mode, Map.put(context, :again, again + 1))
          :none -> {:error, reason, state}
        end

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp project_config_off(instance, trusted, env) do
    if HalC2.Acp.driver(instance) == "opencode" and not trusted,
      do: OpenCode.without_project_config(env),
      else: env
  end

  # Grok, Antigravity and registry agents have no switch HAL-C2 can set to make them
  # skip a checkout's own hooks, MCP servers and rules (Grok's own folder trust is a
  # grant HAL-C2 cannot revoke), so an untrusted project's run says so.
  @no_config_switch ~w(grok antigravity acpRegistry)
  defp project_config_notice(instance, trusted, context) do
    if not trusted and HalC2.Acp.driver(instance) in @no_config_switch,
      do: HalC2.ProjectEnvironment.config_not_deferred(context, HalC2.Acp.label(instance)),
      else: :ok
  end

  # OpenCode's own permission rules for a launch, in the config OpenCode starts with,
  # so they hold for every session it opens, its subagents' included:
  # - its own subagents (its task tool) are denied while agents use HAL-C2's workers
  #   (`HalC2.Mcp.workers_only?/1`);
  # - in Full access, work outside the project (`external_directory`) is allowed. A
  #   subagent is asked about it by its own agent's rules, which do not inherit the
  #   thread's mode (upstream #35401), and allowing it here spares the ask. What a
  #   subagent still asks about there is granted, by `allowed?/4` or, as OpenCode 1
  #   never forwards it over ACP, by `HalC2.Acp.OpenCode.Asks`. A new mode starts a
  #   new process (`ensure_session/2`), so the rule ends with Full access. A rule of
  #   the user's own other than "ask", for it or for every permission ("*"), is kept.
  # The user's own `OPENCODE_CONFIG_CONTENT` is kept: the rules are merged into the
  # value the finished launch environment carries, which may come from the instance's
  # variables or the project's environment, and only then from the MC's own, the order
  # they apply in (`HalC2.ProjectEnvironment`).
  defp opencode_permissions(instance, workers_only, mode, env, review?) do
    full_access = mode == "full-access"

    if HalC2.Acp.driver(instance) == "opencode" and (workers_only or full_access) do
      config =
        case JSON.decode(opencode_config(env, review?) || "") do
          {:ok, %{} = config} -> config
          _ -> %{}
        end

      permission =
        case config["permission"] do
          %{} = permission -> permission
          # OpenCode's shorthand for one rule over every permission.
          all when is_binary(all) -> %{"*" => all}
          _ -> %{}
        end
        |> then(&if(workers_only, do: Map.put(&1, "task", "deny"), else: &1))
        |> then(&if(full_access, do: allow_outside(&1), else: &1))

      merged =
        {"OPENCODE_CONFIG_CONTENT", JSON.encode!(Map.put(config, "permission", permission))}

      Enum.reject(env, &(elem(&1, 0) == "OPENCODE_CONFIG_CONTENT")) ++ [merged]
    else
      env
    end
  end

  # Grok's own subagent tool is taken from a session kept to HAL-C2's workers. Its
  # `--disallowed-tools` is for `grok -p` alone; `grok agent stdio` reads this variable,
  # which goes before the user's configuration (xai-org/grok-build, user guide,
  # 16-subagents.md).
  defp grok_subagents(instance, true, env) do
    if HalC2.Acp.driver(instance) == "grok",
      do: Enum.reject(env, &(elem(&1, 0) == "GROK_SUBAGENTS")) ++ [{"GROK_SUBAGENTS", "0"}],
      else: env
  end

  defp grok_subagents(_instance, false, env), do: env

  defp allow_outside(permission) do
    case Map.get(permission, "external_directory", Map.get(permission, "*", "ask")) do
      "ask" -> Map.put(permission, "external_directory", "allow")
      _own -> permission
    end
  end

  # The launch's `OPENCODE_CONFIG_CONTENT`: in the final environment the launch
  # variables follow the project's, so the last entry is the one that applies;
  # with none, the MC's own variable is the one the agent would inherit. A sandboxed
  # review inherits none (`HalC2.AgentSandbox.env/2`): it may hold the user's keys.
  defp opencode_config(env, review?) do
    env
    |> HalC2.AgentSandbox.Carried.reveal()
    |> Enum.reverse()
    |> Enum.find_value(fn
      {"OPENCODE_CONFIG_CONTENT", value} -> value
      _ -> nil
    end)
    |> case do
      nil when review? -> nil
      nil -> System.get_env("OPENCODE_CONFIG_CONTENT")
      value -> value
    end
  end

  defp serve_opencode(instance, command, env) do
    if HalC2.Acp.driver(instance) == "opencode",
      do: OpenCode.serve(command, env),
      else: {command, env, nil}
  end

  # The server of the agent that opened. OpenCode tells by its version: 2 has none, though
  # a wrapper may drop the flags it would refuse.
  defp served(instance, command, server, init, conn, context) do
    if HalC2.Acp.driver(instance) == "opencode" do
      case OpenCode.learn(command, get_in(init, ["agentInfo", "version"])) do
        true when server == nil and not is_map_key(context, :server_asked) -> {:unserved, conn}
        false -> {:ok, nil}
        _ -> {:ok, server}
      end
    else
      {:ok, server}
    end
  end

  # OpenCode for a rewind, with its server if it has one: the thread's own process, else
  # one started for it.
  defp serve(%{conn: conn, agent: agent} = state, plan)
       when conn != nil and agent == plan.instance,
       do: {:ok, state}

  # Outside a turn, so the server asks for the project's sandbox itself.
  defp serve(state, plan) do
    context = %{cwd: plan.cwd, project_id: plan[:project_id], thread_id: plan.thread_id}

    sandbox =
      HalC2.AgentSandbox.for_turn(%{
        project_id: plan[:project_id],
        cwd: plan.cwd,
        ids: %{instance: plan.instance, thread: plan.thread_id}
      })

    case sandbox do
      {:error, reason} ->
        {:error, reason}

      sandbox ->
        context = Map.put(context, :contain, with({:ok, spec} <- sandbox, do: spec))
        launch(state, plan.instance, state.mode || "approval-required", context)
    end
  end

  # A session carried from another machine (`HalC2.PortableSessions`) is the thread's
  # session here: the agent loads the copy by its id, as it loads any session of its own.
  defp carried(%{fork: %{carried: true, thread: id}} = turn) when is_binary(id),
    do: %{turn | native_thread_id: id}

  defp carried(turn), do: turn

  # An agent that could not load the copy has started a new session instead, which
  # gets the conversation as a transcript.
  defp settle_carried(state, %{fork: %{carried: true, thread: id}} = turn) do
    if state.session_id == id do
      record_session(state, id)
      turn = %{turn | fork: nil}
      {%{state | turn: turn}, turn}
    else
      turn = HalC2.Orchestration.Handoff.not_carried(turn)
      {%{state | turn: turn}, turn}
    end
  end

  defp settle_carried(state, turn), do: {state, turn}

  defp fork_first(_state, %{fork: %{carried: true}} = turn), do: {:ok, turn}

  # A forked OpenCode thread's first turn opens a fork of the source's session, cut
  # before the source's turn after the fork point. One whose source OpenCode no longer
  # has starts a new session, handed the thread.
  defp fork_first(%{server: server} = state, %{fork: %{thread: source, before: before}} = turn)
       when server != nil and is_binary(source) do
    case OpenCode.fork(server, source, before) do
      {:ok, id, _copies} ->
        {:ok, %{turn | native_thread_id: id}}

      {:error, reason} ->
        if OpenCode.gone?(server, source),
          do: {:ok, %{turn | fork: :transcript}},
          else: {:error, reason, state}
    end
  end

  # OpenCode 2 copies a session whole, where it is: that is the fork at the source's
  # latest run (a run it began meanwhile is in the copy too), in the source's folder. Any
  # other fork starts a new session, handed the thread.
  defp fork_first(state, %{fork: %{thread: source, whole: whole}} = turn) do
    latest? = fn -> HalC2.Orchestration.Handoff.latest_run?(whole.thread, whole.run) end

    with true <- is_map(get_in(state.capabilities, ["sessionCapabilities", "fork"])),
         true <- whole.cwd == turn.cwd and latest?.(),
         params = %{
           "sessionId" => source,
           "cwd" => turn.cwd,
           "mcpServers" => mcp_servers(state, turn)
         },
         {:ok, %{"sessionId" => id}} when is_binary(id) <-
           native_call(state.conn, "session/fork", params, 60_000),
         true <- latest?.() do
      {:ok, %{turn | native_thread_id: id}}
    else
      _ -> {:ok, %{turn | fork: :transcript}}
    end
  end

  defp fork_first(_state, turn), do: {:ok, turn}

  # A session refused for want of a sign-in is opened once more, after the agent signed in
  # by itself: a second refusal is the turn's failure.
  defp open_signed_in(state, turn) do
    with {:error, %{"code" => -32000} = refusal, state} <-
           state |> open_session(turn) |> ended_opening(),
         {:ok, state} <- sign_in(state, refusal),
         do: state |> open_session(turn) |> ended_opening()
  end

  # Marked for `ProviderEnding.opening/2`: the agent ended before its session was open.
  defp ended_opening({:error, %{"ended" => true} = ended, state}),
    do: {:error, Map.put(ended, "opening", true), state}

  defp ended_opening(result), do: result

  # An agent that could not sign in may still be waiting on it, so it is stopped.
  defp sign_in(state, refusal) do
    case SessionSignIn.run(state.conn, state.agent, Map.get(state, :auth_methods), refusal) do
      :ok ->
        {:ok, state}

      {:error, reason} ->
        {:error, reason, state}

      {:refused, message} ->
        Connection.stop(state.conn)
        state = released(%{state | conn: nil, session_id: nil, server: nil})
        {:refused, message, ContinuationRetry.refused(state)}
    end
  end

  # Continue the recorded session when the agent can; otherwise start a new one, handed
  # the thread (`fresh_session/2`), as an agent that cannot reopen sessions at all is
  # after every relaunch: a move, a restart, a new mode or trust (hal-c2#3345).
  defp open_session(state, %{fork: :transcript} = turn), do: fresh_session(state, turn)

  defp open_session(state, %{native_thread_id: native} = turn) when is_binary(native) do
    servers = mcp_servers(state, turn)

    params =
      started_in(%{"sessionId" => native, "cwd" => turn.cwd, "mcpServers" => servers}, turn)

    caps = state.capabilities

    cond do
      # OpenCode 2 goes on in the folder a session was started in, whichever it is told.
      opencode?(state) and state.server == nil and Map.get(turn, :session_cwd) != nil and
          turn.session_cwd != turn.cwd ->
        fresh_session(state, turn)

      is_map(get_in(caps, ["sessionCapabilities", "resume"])) ->
        case native_call(state.conn, "session/resume", params, 60_000) do
          {:ok, result} ->
            result = reported_early(state.conn, native, result || %{})
            {:ok, native, opened(state, result, turn, false, servers)}

          {:error, reason} ->
            not_reopened(state, turn, reason)
        end

      caps["loadSession"] == true ->
        {result, state} = load_session(state, params)

        case result do
          {:ok, result} -> {:ok, native, opened(state, result, turn, false, servers)}
          {:error, reason} -> not_reopened(state, turn, reason)
        end

      true ->
        fresh_session(state, turn)
    end
  end

  defp open_session(state, turn), do: new_session(state, turn)

  # An agent that ended says nothing of the session: the next one opens it.
  defp not_reopened(state, turn, reason) do
    if ended?({:error, reason}),
      do: {:error, reason, state},
      else: fresh_session(state, turn)
  end

  # A session started in another directory than the turn's (its thread moved into a
  # worktree since) names where it was started, for an agent whose sessions are kept by
  # working directory (Cursor, upstream #34794); the turn still runs in `cwd`.
  defp started_in(params, %{session_cwd: started, cwd: cwd})
       when is_binary(started) and started != cwd,
       do: Map.put(params, "_meta", %{"sessionCwd" => started})

  defp started_in(params, _turn), do: params

  # What the agent replays of the session while it loads is history, not this turn. It
  # all comes ahead of the load's reply, so the agent's messages are handled as they come
  # until then, as replayed (`replaying`); the runtime's other messages wait their turn.
  # An agent may replay the session and never answer: once it has, and has gone quiet, the
  # session is loaded (upstream's AcpSessionRuntime). An answer that comes later is ignored.
  defp load_session(state, %{"sessionId" => session} = params) do
    tag = make_ref()
    Connection.ask(state.conn, "session/load", params, tag)
    deadline = System.monotonic_time(:millisecond) + SessionOpening.load_timeout_ms()
    # `:infinity`, as any atom, sorts after every number.
    load = %{session: session, tag: tag, deadline: deadline, quiet: :infinity, seen: []}
    {result, state, load} = await_load(%{state | replaying: true}, load)
    state = %{state | replaying: false}

    case result do
      {:ok, result} ->
        result =
          Enum.reduce(
            Enum.reverse(load.seen),
            result || %{},
            &SessionOpening.reported(&2, &1, session)
          )

        {{:ok, reported_early(state.conn, session, result)}, state}

      error ->
        {error, state}
    end
  end

  defp await_load(%{conn: conn} = state, %{tag: tag} = load) do
    late? = System.monotonic_time(:millisecond) >= load.deadline

    receive do
      {:json_rpc, ^conn, {:reply, ^tag, reply}} ->
        {reply, state, load}

      {:json_rpc, ^conn, content} = message when not late? ->
        {:noreply, state} = handle_info(message, state)
        await_load(state, heard_loading(load, content))

      # A connection killed without a goodbye ends the wait at once; the exit goes back
      # to the mailbox so `handle_info({:EXIT, ...})` still ends the turn and the work.
      {:EXIT, ^conn, reason} = exit ->
        send(self(), exit)

        error =
          case reason do
            {:shutdown, {_kind, %{} = error}} -> error
            _ -> :closed
          end

        {{:error, error}, state, load}
    after
      max(min(load.quiet, load.deadline) - System.monotonic_time(:millisecond), 0) ->
        if load.quiet < load.deadline do
          Logger.info("#{state.agent} replayed a session without answering session/load")
          {{:ok, %{}}, state, load}
        else
          {{:error, :timeout}, state, load}
        end
    end
  end

  defp heard_loading(load, {:notification, "session/update", %{"update" => update} = params}) do
    load =
      if SessionOpening.replays?(params, load.session),
        do: %{load | quiet: System.monotonic_time(:millisecond) + SessionOpening.quiet_ms()},
        else: load

    if update["sessionUpdate"] in @reported,
      do: %{load | seen: [params | load.seen]},
      else: load
  end

  defp heard_loading(load, _content), do: load

  # The mode and options the agent reported of the session ahead of its answer, which wait
  # behind it: handled after the turn's own were set, they would undo those.
  defp reported_early(conn, session, result) do
    receive do
      {:json_rpc, ^conn,
       {:notification, "session/update",
        %{"sessionId" => ^session, "update" => %{"sessionUpdate" => kind}} = params}}
      when kind in @reported ->
        reported_early(conn, session, SessionOpening.reported(result, params, session))
    after
      0 -> result
    end
  end

  # A new session in place of the recorded one the agent could not open.
  defp fresh_session(state, turn) do
    with {:ok, id, state} <- new_session(state, turn),
         do: {:ok, id, Map.put(state, :fresh_start, true)}
  end

  # A turn that started afresh (`Handoff.fresh_start/2`) but never reached the agent
  # leaves the new session as empty as it found it: the next turn hands it the thread.
  defp unsent_fresh(state, %{fresh_start: true}), do: Map.put(state, :fresh_start, true)
  defp unsent_fresh(state, _turn), do: state

  # The new session holds the thread once this turn's prompt is sent (`prompt/2`), so it
  # becomes the one the thread resumes.
  defp handed_fresh(state, %{fresh_start: true}) do
    record_session(state, state.session_id)
    state
  end

  defp handed_fresh(state, _turn), do: state

  defp new_session(state, turn) do
    servers = mcp_servers(state, turn)
    # Read ahead of the session, whose own defaults the composer shows once it is open.
    shown = shown_options(state, turn)

    case native_call(
           state.conn,
           "session/new",
           %{"cwd" => turn.cwd, "mcpServers" => servers},
           60_000
         ) do
      {:ok, %{"sessionId" => id} = result} ->
        result = reported_early(state.conn, id, result)
        {:ok, id, state |> opened(result, turn, true, servers) |> hold_shown(turn.model, shown)}

      {:ok, other} ->
        # `session/new` is OpenCode's own `session.create`.
        if other == nil and opencode?(state),
          do: {:error, "OpenCode session.create returned no response payload.", state},
          else: {:error, {:unexpected, other}, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # Copilot opens a session on the model and effort stored in its CLI, and can say it is
  # on the one asked for while it runs the other (upstream #35199). So a new session is
  # told the model whatever it reports, and the effort the composer showed for the turn
  # where the user picked none (`set_session_options/2`), until a turn has gone out on both.
  defp shown_options(state, turn) do
    if HalC2.Acp.copilot?(state.agent) do
      for %{"role" => "reasoning", "id" => id, "currentValue" => value} <-
            HalC2.Acp.session_options(state.agent, turn.model),
          is_binary(value),
          into: %{},
          do: {id, value}
    end
  end

  defp hold_shown(state, _model, nil), do: state

  defp hold_shown(state, model, shown),
    do: state |> unsure_model() |> untold() |> Map.put(:shown, {model, shown})

  # What was shown with the model of a turn that never went out is not what is shown with
  # the one picked next.
  defp shown_for(%{shown: {held, _shown}} = state, %{model: model} = turn) when held != model,
    do: hold_shown(state, model, shown_options(state, turn))

  defp shown_for(state, _turn), do: state

  # HAL-C2's own MCP server, in the form this agent takes servers
  # (`HalC2.Mcp.AcpServers`): by address over HTTP, as a local stdio
  # command, and over the ACP connection itself when it can carry MCP.
  # The user's own connectors (`HalC2.Mcp.Connectors`) follow it.
  defp mcp_servers(state, turn) do
    server = HalC2.Mcp.for_agent(state.thread_id, Entities.instance(turn.ids))

    HalC2.Mcp.AcpServers.build(state.capabilities, server).servers ++
      HalC2.Mcp.Connectors.acp(
        HalC2.Mcp.Connectors.for_thread(state.thread_id),
        state.capabilities
      )
  end

  # Whether `mcp_servers/2` gives the session any server. HAL-C2's own settles it,
  # so the connectors, and the project environment a `.mcp.json` may load, are read
  # again only when it is not there.
  defp announce?(state, turn) do
    server = HalC2.Mcp.for_agent(state.thread_id, Entities.instance(turn.ids))

    HalC2.Mcp.AcpServers.build(state.capabilities, server).servers != [] or
      HalC2.Mcp.Connectors.acp(
        HalC2.Mcp.Connectors.for_thread(state.thread_id),
        state.capabilities
      ) != []
  end

  # Runs `answer` off the runtime and responds with its result; a dead
  # bridge or connection answers with an error instead of never answering.
  defp answer_mcp(conn, id, answer) do
    spawn(fn ->
      result =
        try do
          answer.()
        rescue
          _ -> {:error, "The hal-c2 MCP bridge is no longer available."}
        catch
          :exit, _ -> {:error, "The hal-c2 MCP bridge is no longer available."}
        end

      respond_mcp(conn, id, result)
    end)
  end

  defp respond_mcp(conn, id, {:ok, result}), do: Connection.respond(conn, id, {:ok, result})

  defp respond_mcp(conn, id, {:error, message}),
    do: Connection.respond(conn, id, {:error, %{"code" => -32603, "message" => message}})

  # The ids of the MCP-over-ACP connections the agent has open. A state from before they
  # were kept has none: its agent keeps those until the MC restarts, as it did. Read this
  # way rather than migrated, so the version before can still read the state.
  defp mcp_connections(state), do: Map.get(state, :mcp_connections, [])

  # The thread's MCP-over-ACP bridge, started on its first connection.
  defp mcp_bridge(state) do
    cond do
      state.mcp_bridge != nil ->
        {state.mcp_bridge, state}

      state.turn == nil ->
        {nil, state}

      true ->
        case HalC2.Mcp.current(state.thread_id, Entities.instance(state.turn.ids)) do
          %{url: url, authorization: authorization} ->
            {:ok, bridge} =
              HalC2.Mcp.OverAcp.start_link(
                endpoint: url,
                authorization: authorization,
                connections: mcp_connections(state)
              )

            {bridge, %{state | mcp_bridge: bridge}}

          _ ->
            {nil, state}
        end
    end
  end

  defp close_mcp_bridge(state) do
    if bridge = Map.get(state, :mcp_bridge) do
      try do
        HalC2.Mcp.OverAcp.dispose(bridge)
        GenServer.stop(bridge)
      catch
        :exit, _ -> :ok
      end
    end

    if is_map_key(state, :mcp_bridge),
      do: Map.merge(state, %{mcp_bridge: nil, mcp_connections: []}),
      else: state
  end

  # What the agent asked of the HAL-C2 tools and never heard back on, as the MC that ran
  # the call went: an agent whose tools come over its own connection sees no socket close,
  # and would wait on the call for good.
  defp answer_cut_off(conn, channel) do
    for {id, method} <- Connection.unanswered(channel), method in @mcp_requests do
      respond_mcp(
        conn,
        id,
        {:error,
         "HAL-C2 restarted before it answered this call, which may have taken effect: " <>
           "check before you make it again."}
      )
    end
  end

  # A session that opens without saying its model gets the turn's model set again.
  # Whether it offers a way to switch models is recorded on the provider thread
  # (`canSwitchModel`), which outlives the process and its session record: a new
  # session's answer says so, a continued one only when it names its model.
  defp opened(state, result, turn, new?, servers) do
    # The protocol log keeps how the run started (model, mode, the MCP
    # servers offered by name) — never a server's credential.
    HalC2.ProviderLog.options(HalC2.ProviderLog.for_agent(state.thread_id, state.agent),
      model: turn.model,
      permission_mode: turn.runtime_mode,
      cd: turn.cwd,
      mcp_servers: servers |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1)
    )

    # What a local OpenCode session as it opened offers is its settled list:
    # an instance first read while its server was still starting is completed
    # by it, without a provider refresh. Other drivers' catalogs are their
    # reads' business, not rewritten from a session open.
    if opencode?(state), do: offer_models(state, result["configOptions"])

    named? =
      Enum.any?(result["configOptions"] || [], &(&1["id"] == "model")) or is_map(result["models"])

    if named? or new?, do: record_models(state, turn, named?, result)
    # A session without older modes drops those of the session before it.
    state =
      remember_model(
        on_model(state, if(named?, do: state.model)),
        Map.put_new(result, "modes", nil)
      )

    # What the session opened on is what a pick taken off the thread goes back to. Only
    # the open sets it: a mid-session update reports the current state, picks included.
    state =
      state
      |> Map.put(:opened_config, state.config)
      |> Map.put(:refused_options, [])
      |> Map.put(:variants, %{})
      |> landed()

    if grok?(state),
      do: Map.put(state, :opened_reasoning, session_reasoning(result)),
      else: state
  end

  # The models, and the current one's reasoning variants, as the session's options name
  # them. An external OpenCode server's own read names its providers (the billing names),
  # so no session rewrites that list.
  defp offer_models(state, options) do
    if is_list(options) and
         not (opencode?(state) and HalC2.Acp.setting(state.agent, "serverUrl") != nil),
       do: HalC2.Acp.put_models(state.agent, options)

    state
  end

  # OpenCode's variants belong to a model: the one it reports when the session first
  # lands on a model is that model's own, what a turn picking none goes back to.
  defp landed(%{model: model} = state) when is_binary(model) do
    if opencode?(state),
      do: Map.update(state, :variants, %{}, &Map.put_new(&1, model, state.config["effort"])),
      else: state
  end

  defp landed(state), do: state

  defp record_models(state, turn, switches?, result) do
    windows = if grok?(state), do: session_windows(result), else: %{}

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", turn.ids.provider_thread, fn
          nil ->
            nil

          thread when windows == %{} ->
            Map.put(thread, "canSwitchModel", switches?)

          thread ->
            Map.merge(thread, %{"canSwitchModel" => switches?, "modelWindows" => windows})
        end)
      ]
    end)
  end

  # What stands for the model a Grok session opened on (`grok_model/3`).
  @grok_default_model "grok-build"

  # The context window of each model a Grok session offers, by model: the default one,
  # which `totalContextTokens` is (`contextWindows` lists larger ones to pick).
  defp session_windows(%{"models" => %{"availableModels" => [_ | _] = models} = offered}) do
    windows =
      for %{"modelId" => id, "_meta" => %{"totalContextTokens" => tokens}} <- models,
          is_integer(tokens) and tokens > 0,
          into: %{},
          do: {id, tokens}

    case windows[offered["currentModelId"]] do
      nil -> windows
      window -> Map.put_new(windows, @grok_default_model, window)
    end
  end

  defp session_windows(_result), do: %{}

  defp remember_model(state, result) do
    state =
      case HalC2.Acp.session_models(result) do
        [] -> state
        models -> Map.put(state, :options, models)
      end

    state = remember_config(state, result)

    # Only a result naming the session's models says which level it is on.
    state =
      if grok?(state) and is_map(result["models"]) do
        Map.put(
          state,
          :reasoning,
          session_reasoning(result)[get_in(result, ["models", "currentModelId"])]
        )
      else
        state
      end

    case Enum.find(result["configOptions"] || [], &(&1["id"] == "model")) do
      %{"currentValue" => model} ->
        %{state | model: model, model_method: "session/set_config_option"}

      _ ->
        case result["models"] do
          %{} = models ->
            %{state | model: models["currentModelId"], model_method: "session/set_model"}

          _ ->
            state
        end
    end
  end

  defp check_model(state, driver, model) do
    case Antigravity.check_model(driver, model, state.options) do
      :ok -> offered(state, driver, model)
      {:error, message} -> {:error, message, state}
    end
  end

  # The session's options, its older ACP modes among them as one "mode" option
  # (`HalC2.Acp.session_config/1`); a result without `modes` keeps the session's.
  defp remember_config(state, %{"modes" => _} = result), do: remember_options(state, result)

  defp remember_config(state, %{"configOptions" => [_ | _]} = result),
    do: remember_options(state, result)

  defp remember_config(state, _result), do: state

  defp remember_options(state, result) do
    modes = Map.get(result, "modes", state.legacy_modes)

    options =
      HalC2.Acp.session_config(%{"configOptions" => result["configOptions"], "modes" => modes})

    # The model those options go with: the one they name, else the session's.
    model =
      Enum.find_value(options, &(&1["id"] == "model" && &1["currentValue"])) ||
        current_model(result) || state.model

    # A session that opens without a word on its options leaves what others said.
    if Enum.any?(["configOptions", "modes", "models"], &result[&1]),
      do: HalC2.Acp.put_config(state.agent, options, state.agent_id, model)

    # What each option offers (`configId` -> its choices' values).
    state =
      Map.put(
        state,
        :choices,
        Map.new(options, &{&1["id"], Enum.map(flat_choices(&1), fn c -> c["value"] end)})
      )
      |> Map.put(:session_options, options)
      |> Map.put(:options_model, model)

    %{
      state
      | legacy_modes: if(Enum.any?(options, &(&1["setBy"] == "session/set_mode")), do: modes),
        config: Map.new(options, &{&1["id"], &1["currentValue"]}),
        plan_modes:
          for(
            %{"id" => id, "category" => category} = option <- options,
            category in ["mode", "collaboration_mode"],
            choice = plan_choice(option),
            into: %{},
            do: {id, choice}
          )
    }
  end

  # The model an older agent names outside its options. Anything but an object names none.
  defp current_model(%{"models" => %{} = models}), do: models["currentModelId"]
  defp current_model(_result), do: nil

  defp set_options(state, turn) do
    if opencode?(state), do: opencode_options(state, turn), else: agent_options(state, turn)
  end

  # OpenCode's agent and reasoning variant (`OpenCodeAdapterV2`): the thread's `agent`
  # option, else its plan agent in plan mode (back to build after), and `variant`.
  defp opencode_options(state, turn) do
    options = Map.get(turn, :options) || %{}

    value = fn id ->
      case options[id] do
        value when is_binary(value) -> value
        _ -> nil
      end
    end

    # An agent taken off the thread goes back to the one the session opened on (build,
    # when it opened in plan), as OpenCode keeps what was set last. So does a variant, to
    # the turn's model's own; one saved from another model that this one does not offer
    # counts as none picked.
    opened = Map.get(state, :opened_config, %{})
    offered = Map.get(state, :choices, %{})["effort"] || []

    variant =
      Enum.find(
        [value.("variant"), Map.get(state, :variants, %{})[state.model]],
        &(&1 in offered)
      )

    agent =
      value.("agent") ||
        cond do
          turn.interaction_mode == "plan" -> "plan"
          opened["mode"] not in [nil, "plan"] -> opened["mode"]
          state.config["mode"] == "plan" -> "build"
          true -> nil
        end

    state
    |> set_config("mode", agent)
    |> set_config("effort", variant)
  end

  # Any other agent with a mode of its own for planning (a mode option offering `plan`
  # or `architect`) runs in it while the thread is in plan mode. HAL-C2 owns only that
  # override: the next turn out of plan mode puts back what the options held before.
  # What the options held is also kept on the thread's provider thread, since the
  # agent keeps its mode with the session and this runtime may not live as long.
  defp agent_options(%{plan_modes: plan_modes} = state, %{interaction_mode: "plan"}) do
    before = state.build_modes

    state =
      Enum.reduce(plan_modes, state, fn {id, plan}, state ->
        if state.config[id] == plan do
          state
        else
          build_modes = Map.put_new(state.build_modes, id, state.config[id])
          set_config(%{state | build_modes: build_modes}, id, plan)
        end
      end)

    if state.build_modes != before, do: save_build_modes(state, state.build_modes)
    state
  end

  defp agent_options(state, _turn) do
    build_modes =
      if state.build_modes == %{} and planning?(state),
        do: saved_build_modes(state),
        else: state.build_modes

    if build_modes != %{}, do: save_build_modes(state, nil)

    Enum.reduce(
      build_modes,
      %{state | build_modes: %{}},
      &set_config(&2, elem(&1, 0), elem(&1, 1))
    )
  end

  # The session is in one of the agent's planning modes.
  defp planning?(state),
    do: Enum.any?(state.plan_modes, fn {id, plan} -> state.config[id] == plan end)

  defp saved_build_modes(state) do
    HalC2.Streams.state(state.thread_id)
    |> HalC2.StreamState.get("provider-thread")
    |> get_in([state.turn.ids.provider_thread, "buildModes"])
    |> case do
      %{} = modes -> modes
      _ -> %{}
    end
  end

  defp save_build_modes(state, modes) do
    id = state.turn.ids.provider_thread

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", id, fn
          nil -> nil
          thread when modes == nil -> Map.delete(thread, "buildModes")
          thread -> Map.put(thread, "buildModes", modes)
        end)
      ]
    end)
  end

  # Cursor takes the options picked for a model with the model, as its parameters, so
  # each turn says both (none picked clears what an earlier turn chose).
  defp set_parameters(%{agent: agent} = state, turn) do
    if HalC2.Acp.driver(agent) == "cursor" do
      params =
        for {id, value} <- Map.get(turn, :options) || %{}, is_binary(id), value != nil do
          %{"id" => HalC2.Acp.cursor_parameter(id), "value" => to_string(value)}
        end

      model = if turn.model in [nil, ""], do: state.model || "default", else: turn.model

      case native_call(state.conn, "session/set_config_option", %{
             "sessionId" => state.session_id,
             "configId" => "model",
             "value" => model,
             "_meta" => %{"params" => Enum.sort_by(params, & &1["id"])}
           }) do
        {:ok, _} ->
          %{state | model: model}

        {:error, reason} ->
          Logger.warning("could not set Cursor's model options: #{redacted(state.agent, reason)}")
          unapplied(state, "the model #{model} with its options", reason)
      end
    else
      state
    end
  end

  # The options picked for a registry agent's model, or Antigravity's, that are its session's own
  # (`HalC2.Acp.session_options/1`): a value it does not offer is refused before
  # the turn reaches the agent, one it already has is not sent again, and an option
  # its session does not offer is skipped. An id the model's own descriptors share is
  # the model's, as `HalC2.Acp.taken/2` offers it.
  defp set_session_options(%{agent: agent} = state, turn) when agent != nil do
    options = Map.get(turn, :options) || %{}
    {_model, shown} = Map.get(state, :shown, {nil, %{}})

    if (options == %{} and shown == %{}) or
         HalC2.Acp.driver(agent) not in ["acpRegistry", "antigravity"] do
      {:ok, state}
    else
      model = Enum.find(state.options || [], &(&1["slug"] == state.model))
      own = get_in(model || %{}, ["capabilities", "optionDescriptors"]) || []
      offered = state |> session_offers() |> HalC2.Acp.taken(model)
      shown = Map.filter(shown, fn {id, v} -> HalC2.Acp.check_option(offered, id, v) == :ok end)

      shown
      |> Map.merge(options)
      |> Enum.sort()
      |> Enum.reduce_while({:ok, state}, fn {id, value}, {:ok, state} ->
        with :ok <- HalC2.Acp.check_option(offered, id, value),
             nil <- ModeCap.refusal(session_option(state, id), value) do
          {:cont, {:ok, set_picked(state, id, value)}}
        else
          refusal when is_binary(refusal) ->
            {:halt, {:refused, refusal, state}}

          # The model's own option (its `_meta.parameters`) is not the session's to set.
          :skip ->
            if Enum.any?(own, &(&1["id"] == id)),
              do: Logger.debug("#{agent}: the option #{id} is the model's, not its session's"),
              else:
                Logger.warning(
                  "#{agent}: skipped the option #{id}, which its session does not offer"
                )

            {:cont, {:ok, state}}

          {:error, message} ->
            {:halt, {:refused, message, state}}
        end
      end)
    end
  end

  defp set_session_options(state, _turn), do: {:ok, state}

  defp session_option(state, id),
    do: Enum.find(Map.get(state, :session_options) || [], %{"id" => id}, &(&1["id"] == id))

  # A session can be in a mode of the agent's own above the cap a policy sets, from before
  # the policy or because the agent went there itself. A turn starts only once it left it.
  defp within_cap(state) do
    Enum.reduce_while(over_cap(state), {:ok, state}, fn {id, mode}, {:ok, state} ->
      if mode,
        do: {:cont, {:ok, set_config(state, id, mode)}},
        else:
          {:halt, {:refused, ModeCap.refusal(session_option(state, id), state.config[id]), state}}
    end)
  end

  # The same for a mode the agent goes to by itself, a turn running or not. Its answer is
  # not waited for; where it says no, the next turn does not start (`within_cap/1`).
  defp ask_within_cap(state) do
    for {id, mode} <- over_cap(state), mode != nil do
      {method, params} =
        if state.legacy_modes != nil and id == "mode",
          do: {"session/set_mode", %{"modeId" => mode}},
          else: {"session/set_config_option", %{"configId" => id, "value" => mode}}

      params = Map.put(params, "sessionId", state.session_id)
      Connection.ask(state.conn, method, params, :within_cap)
    end

    state
  end

  defp over_cap(state) do
    if HalC2.Acp.driver(state.agent) == "acpRegistry",
      do: ModeCap.over(Map.get(state, :session_options) || [], state.config),
      else: []
  end

  # What the session offers with the model it is on; one that said nothing, what the
  # instance's last session did.
  defp session_offers(state) do
    offered =
      case Map.get(state, :session_options) do
        [_ | _] = options -> HalC2.Acp.session_options(options)
        _ -> HalC2.Acp.session_options(state.agent, state.model)
      end

    # The access mode decides Antigravity's own mode, so only its thinking level is picked.
    if Antigravity.antigravity?(state.agent),
      do: Enum.filter(offered, &(&1["role"] == "reasoning")),
      else: offered
  end

  # A picked value the agent refuses as invalid is not offered to it again in the session:
  # the thread says so and the turn goes on. Any other failure refuses the turn, so the
  # next one writes it again (upstream #34782). A mode decides what the agent may do, so
  # no turn runs in another than the one picked.
  defp set_picked(state, id, value) do
    option = session_option(state, id)
    refused = Map.get(state, :refused_options, [])
    pick = {state.model, id, value}

    cond do
      option["category"] in ["mode", "collaboration_mode"] or not is_map_key(state.config, id) ->
        set_config(state, id, value)

      pick in refused ->
        state

      true ->
        case write_option(state, id, value) do
          {:ok, state} ->
            state

          {:error, %{"code" => -32602} = reason} ->
            text =
              "#{HalC2.Acp.label(state.agent)} would not set #{option["name"] || id} to " <>
                "#{value} (#{format(reason)}), so it was left as it was."

            state
            |> Map.put(:refused_options, [pick | refused])
            |> notice("option-refused:#{state.turn.ids.run}:#{id}", text)

          {:error, reason} ->
            unapplied(state, "#{id} #{value}", reason)
        end
    end
  end

  defp notice(state, native, text) do
    text = HalC2.ProviderSecrets.hide(text, state.agent)

    state
    |> flush()
    |> ensure_item(native, :notice, %{"title" => text, "message" => text})
    |> finish_item(native, "completed", & &1)
  end

  # An agent's error as the MC's log keeps it, its secrets redacted.
  # Those set on its instance go first, whole, as a pattern can stop inside one.
  defp redacted(instance, reason) do
    said = HalC2.ProviderSecrets.hide(reason, instance)
    HalC2.Acp.Stderr.redact(if(is_binary(said), do: said, else: inspect(said)))
  end

  # The choice of a select option (flat or grouped) that plans, if it has one.
  defp plan_choice(option),
    do:
      Enum.find_value(
        flat_choices(option),
        &(HalC2.Acp.plan_mode?(&1["value"]) && &1["value"])
      )

  # An option's choices, those of its groups included.
  defp flat_choices(option),
    do: option["options"] |> List.wrap() |> Enum.flat_map(&(&1["options"] || [&1]))

  # An agent with older ACP modes says when it changes mode itself, leaving plan mode
  # for one, in or between turns. The "mode" option follows, so picking the mode it
  # left sends `session/set_mode` again.
  defp mode_changed(%{legacy_modes: %{} = modes} = state, %{"currentModeId" => id})
       when is_binary(id) and is_map_key(state.config, "mode") do
    if Enum.any?(List.wrap(modes["availableModes"]), &(is_map(&1) and &1["id"] == id)) do
      HalC2.Acp.put_option(state.agent, "mode", id, state.agent_id, state.model)

      %{
        state
        | legacy_modes: Map.put(modes, "currentModeId", id),
          config: Map.put(state.config, "mode", id)
      }
    else
      state
    end
  end

  defp mode_changed(state, _update), do: state

  # A mode of the session's older ACP modes is set through `session/set_mode`. One the
  # session already holds is recorded again, as the instance may have been dropped
  # (another agent named, then this one again) while the session ran on.
  defp set_config(%{legacy_modes: %{} = modes} = state, "mode", value)
       when is_binary(value) and is_map_key(state.config, "mode") do
    if state.config["mode"] == value do
      HalC2.Acp.put_option(state.agent, "mode", value, state.agent_id, state.model)
      state
    else
      case native_call(state.conn, "session/set_mode", %{
             "sessionId" => state.session_id,
             "modeId" => value
           }) do
        {:ok, _} ->
          HalC2.Acp.put_option(state.agent, "mode", value, state.agent_id, state.model)

          %{
            state
            | legacy_modes: Map.put(modes, "currentModeId", value),
              config: Map.put(state.config, "mode", value)
          }

        {:error, reason} ->
          Logger.warning("could not set the mode to #{value}: #{redacted(state.agent, reason)}")
          unapplied(state, "the mode #{value}", reason)
      end
    end
  end

  defp set_config(state, id, value)
       when (is_binary(value) or is_boolean(value)) and is_map_key(state.config, id) do
    case write_option(state, id, value) do
      {:ok, state} -> state
      {:error, reason} -> unapplied(state, "#{id} #{value}", reason)
    end
  end

  defp set_config(state, _id, _value), do: state

  defp write_option(state, id, value) do
    if state.config[id] == value and not doubted?(state, id) do
      HalC2.Acp.put_option(state.agent, id, value, state.agent_id, state.model)
      {:ok, state}
    else
      case native_call(
             state.conn,
             "session/set_config_option",
             %{"sessionId" => state.session_id, "configId" => id, "value" => value}
             |> then(&if(is_boolean(value), do: Map.put(&1, "type", "boolean"), else: &1))
           ) do
        {:ok, result} ->
          state = remember_config(state, result || %{})
          HalC2.Acp.put_option(state.agent, id, value, state.agent_id, state.model)
          {:ok, told(%{state | config: Map.put(state.config, id, value)}, id)}

        {:error, reason} ->
          Logger.warning("could not set #{id} to #{value}: #{redacted(state.agent, reason)}")
          {:error, reason}
      end
    end
  end

  # Copilot can say a model runs at the effort picked while it runs another, so what it
  # says of a model's own options counts only once the session was told them on that model:
  # `:told` has the ids of those. Other agents are taken at their word.
  defp doubted?(%{told: told} = state, id) do
    id not in told and
      Enum.any?(
        Map.get(state, :session_options) || [],
        &(&1["id"] == id and ModelOptions.own?(&1))
      )
  end

  defp doubted?(_state, _id), do: false

  defp told(%{told: told} = state, id), do: %{state | told: Enum.uniq([id | told])}
  defp told(state, _id), do: state

  defp untold(state),
    do: if(HalC2.Acp.copilot?(state.agent), do: Map.put(state, :told, []), else: state)

  # A model OpenCode no longer offers fails the turn, as OpenCode's own prompt does, so
  # the user can pick another; other agents keep their session's model.
  defp opencode_model(state, model) do
    case native_call(state.conn, "session/set_config_option", %{
           "sessionId" => state.session_id,
           "configId" => "model",
           "value" => model
         }) do
      {:ok, result} ->
        result = result || %{}

        {:ok,
         on_model(state, model)
         |> remember_config(result)
         |> landed()
         |> offer_models(result["configOptions"])}

      {:error, reason} ->
        if ended?({:error, reason}),
          do: {:error, reason, unsure_model(state)},
          else:
            {:error,
             "the model #{model} is no longer offered (#{format(reason)}). Pick another model and try again.",
             unsure_model(state)}
    end
  end

  # Antigravity's default alias runs on HAL-C2's preferred model when the
  # account offers it, and otherwise leaves the agent's own selection alone:
  # it is never asked to change to the alias itself, nor to a model it
  # already has. A picked model is set again, so a restarted session resumes
  # on the thread's model.
  defp select_model(state, model) do
    cond do
      opencode?(state) and is_binary(model) and model != "" and not on_model?(state, model) ->
        opencode_model(state, model)

      grok?(state) ->
        {:ok, grok_model(state, model, Map.get(state.turn, :options) || %{})}

      true ->
        select_model_of(state, model)
    end
  end

  defp select_model_of(state, model) do
    if Antigravity.antigravity?(state.agent) and Antigravity.default_alias?(model) do
      case Antigravity.default_model(state.options, state.model) do
        resolved when is_binary(resolved) -> {:ok, set_model(state, resolved)}
        _ -> {:ok, state}
      end
    else
      {model, level} = Antigravity.model_and_level(state.agent, model, state.options)
      {:ok, state |> set_model(model) |> set_level(level)}
    end
  end

  # The thinking level a saved model id names (`Antigravity.model_and_level/3`), when the
  # session offers it for the model it is now on. One it does not offer leaves the model
  # at its own level, and the thread says what it runs on (`AppliedModel`).
  defp set_level(state, level) do
    case Antigravity.level_option(Map.get(state, :session_options), level) do
      {id, value} ->
        state = set_config(state, id, value)
        # The saved id is what this turn runs, by its new name.
        %{state | turn: Map.put(state.turn, :launch, %{model: state.model})}

      nil ->
        state
    end
  end

  # A registry agent's session lists the models its account may use: a model it does
  # not offer, and the user did not add (`config.customModels`), is refused rather than
  # skipped for the agent's own default (upstream #26623). The default alias, and an
  # agent that lists no models, leave the choice to the agent.
  defp offered(state, instance, model) do
    offered = for %{"slug" => slug} <- state.options || [], do: slug

    if HalC2.Acp.driver(instance) == "acpRegistry" and is_binary(model) and
         model not in ["", "default"] and offered != [] and model not in offered and
         not custom_model?(instance, model) do
      {:error,
       "the model #{model} is not available to this account. Pick another model and try again.",
       state}
    else
      {:ok, state}
    end
  end

  defp custom_model?(instance, model) do
    case HalC2.Acp.entry(instance) do
      %{"models" => models} when is_list(models) ->
        Enum.any?(models, &(&1["isCustom"] == true and &1["slug"] == model))

      _ ->
        false
    end
  end

  # Grok's `grok-build` is the CLI's product name, not a model it accepts: choosing it
  # keeps the model the session has. A reasoning level goes with the model, as
  # `session/set_model`'s `_meta.reasoningEffort`, and only when it is a plain word and
  # differs from the level the session is on. No level picked is the level the model
  # started at when the session opened: Grok keeps a level set by an earlier turn, so
  # one taken off the thread is set back, and Grok's own level is otherwise left alone.
  @grok_effort ~r/^[a-z0-9][a-z0-9._-]{0,31}$/i

  defp grok_model(state, model, options) do
    requested = if model in [nil, "", @grok_default_model], do: nil, else: model
    target = requested || state.model
    provided = options["reasoningEffort"]

    effort =
      if is_binary(provided) and provided =~ @grok_effort,
        do: provided,
        else: Map.get(state, :opened_reasoning, %{})[target]

    model_changed = target != nil and not on_model?(state, target)
    effort_changed = effort != nil and effort != Map.get(state, :reasoning)

    cond do
      (not model_changed and not effort_changed) or target == nil ->
        state

      # Agents that switch models through a config option keep that way when no level
      # needs to travel with the model.
      effort == nil and state.model_method == "session/set_config_option" ->
        set_model(state, target)

      true ->
        params = %{"sessionId" => state.session_id, "modelId" => target}

        params =
          if effort, do: Map.put(params, "_meta", %{"reasoningEffort" => effort}), else: params

        case native_call(state.conn, "session/set_model", params) do
          {:ok, _} ->
            %{on_model(state, target) | model_method: "session/set_model"}
            |> Map.put(:reasoning, effort)

          {:error, reason} ->
            Logger.warning("could not select #{target}: #{redacted(state.agent, reason)}")
            unapplied(unsure_model(state), "the model #{target}", reason)
        end
    end
  end

  # The level of reasoning each model a Grok session offers starts at, by model.
  defp session_reasoning(%{"models" => %{"availableModels" => [_ | _] = models}}) do
    for %{"modelId" => id, "_meta" => %{"reasoningEffort" => effort}} <- models,
        is_binary(effort) and effort =~ @grok_effort,
        into: %{},
        do: {id, effort}
  end

  defp session_reasoning(_result), do: %{}

  # "Pi default" leaves the model to the user's own Pi settings, and a registry agent's
  # default to the agent when its session offers no model of that name.
  defp set_model(%{agent: agent} = state, "default") when agent != nil do
    case HalC2.Acp.driver(agent) do
      "pi" ->
        state

      "acpRegistry" ->
        offered = for %{"slug" => slug} <- state.options || [], do: slug
        if offered == [] or "default" in offered, do: set_model_now(state, "default"), else: state

      _ ->
        set_model_now(state, "default")
    end
  end

  defp set_model(state, model), do: set_model_now(state, model)

  defp set_model_now(state, model) when is_binary(model) and model != "" do
    if on_model?(state, model), do: state, else: switch_model(state, model)
  end

  # No model picked keeps the session's.
  defp set_model_now(%{model: kept} = state, _none) when is_binary(kept) and kept != "",
    do: set_model_now(state, kept)

  defp set_model_now(state, _none), do: state

  defp switch_model(state, model) do
    case select_model(state, state.model_method, model) do
      {:ok, result} ->
        switched(state, model, result || %{})

      # A resumed session may not say which method its agent switches models with.
      {:error, first} when state.model_method == "session/set_config_option" ->
        case select_model(state, "session/set_model", model) do
          {:ok, _} ->
            %{switched(state, model, %{}) | model_method: "session/set_model"}

          {:error, reason} ->
            Logger.warning("could not select #{model}: #{redacted(state.agent, reason)}")
            # An agent without the first method says why by the second.
            second? = ended?({:error, reason}) or match?(%{"code" => -32601}, first)
            reason = if second?, do: reason, else: first
            unapplied(unsure_model(state), "the model #{model}", reason)
        end

      {:error, reason} ->
        Logger.warning("could not select #{model}: #{redacted(state.agent, reason)}")
        unapplied(unsure_model(state), "the model #{model}", reason)
    end
  end

  # The session on its new model. A registry agent that does not say what it offers there
  # is taken to offer what it did before on that model, at values nobody knows.
  defp switched(state, model, %{"configOptions" => [_ | _]} = result),
    do: state |> on_model(model) |> untold() |> remember_config(result)

  defp switched(state, model, _result) do
    state = untold(state)
    from = Map.get(state, :options_model)

    if from == model or HalC2.Acp.driver(state.agent) != "acpRegistry" do
      on_model(state, model)
    else
      before = Map.get(state, :session_options) || []
      options = HalC2.Acp.moved_options(state.agent, before, from, model)

      config =
        Map.new(options, fn option ->
          {option["id"], unless(ModelOptions.own?(option), do: state.config[option["id"]])}
        end)

      state
      |> on_model(model)
      |> Map.merge(%{config: config, session_options: options, options_model: model})
    end
  end

  # An agent may take a model and still answer the switch with an error (a timeout,
  # say), so after a failed one the session's model is a guess (`unsure_model`) until a
  # switch succeeds or the session opens again, and every pick is sent to it.
  defp on_model?(state, model),
    do: model == state.model and not Map.get(state, :unsure_model, false)

  defp on_model(state, model), do: Map.put(%{state | model: model}, :unsure_model, false)

  defp unsure_model(state), do: Map.put(state, :unsure_model, true)

  # A model or option the turn picked that the agent would not switch to: the turn is
  # refused (`applied/1`) rather than run on what the session had before. An agent that
  # ended refused nothing.
  defp unapplied(state, what, reason),
    do: Map.update(state, :unapplied, [{what, reason}], &(&1 ++ [{what, reason}]))

  defp applied(state) do
    unapplied = Map.get(state, :unapplied, [])
    ended = Enum.find(unapplied, fn {_what, reason} -> ended?({:error, reason}) end)

    case {ended, unapplied} do
      {{_what, reason}, _} ->
        {:error, reason, state}

      {nil, []} ->
        :ok

      # The agent knows no such model, or not for this account (upstream #19699).
      {nil, [{"the model " <> _ = what, %{"code" => -32602} = reason} | _]} ->
        {:refused,
         "#{HalC2.Acp.label(state.agent)} would not use #{what} (#{format(reason)}), so the " <>
           "turn was not sent. Pick another model and try again.", state}

      {nil, [{what, reason} | _]} ->
        {:refused,
         "Could not switch to #{what} (#{format(reason)}), so the turn was not sent. " <>
           "Try again, or pick another.", state}
    end
  end

  defp select_model(state, "session/set_model", model),
    do:
      native_call(state.conn, "session/set_model", %{
        "sessionId" => state.session_id,
        "modelId" => model
      })

  defp select_model(state, method, model) do
    params = %{"sessionId" => state.session_id, "configId" => "model", "value" => model}
    native_call(state.conn, method, params)
  end

  defp told_goal(update), do: with(:error <- OpenCode.goal(update), do: nil)

  # The session's goal, which OpenCode changes in a turn or between two.
  defp put_goal(state, {:ok, goal}) do
    if ids = (state.turn && state.turn.ids) || state.last_ids do
      commit(state, fn stream ->
        known = HalC2.StreamState.get(stream, "provider-thread")[ids.provider_thread]

        if known == nil or known["goal"] == goal do
          []
        else
          put = &Map.put(&1, "goal", goal)
          [Orchestration.upsert(stream, "provider-thread", ids.provider_thread, put)]
        end
      end)
    end

    state
  end

  # A conversation whose checkpoint Antigravity lost can never run again: every
  # later prompt dies in its checkpoint validation before any work. It is dropped
  # here, recorded and held, so the next turn is decided without one and starts a
  # new conversation handed the thread (`HalC2.Orchestration.Handoff.plan/6`).
  defp drop_lost_session(state, %{"code" => "checkpoint_lost"}) do
    ids = state.turn.ids

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", ids.provider_thread, fn thread ->
          thread
          |> left_goal(nil)
          |> Map.put("nativeThreadRef", nil)
        end)
      ]
    end)

    %{state | session_id: nil}
  end

  defp drop_lost_session(state, _recorded), do: state

  # The session the thread resumes from now on, and the directory it was opened in
  # (`started_in/2`).
  defp record_session(state, session_id) do
    ids = state.turn.ids
    cwd = Map.get(state.turn, :cwd)

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", ids.provider_thread, fn thread ->
          thread
          |> left_goal(session_id)
          |> Map.put("nativeThreadRef", Entities.provider_ref(session_id, ids.driver))
          |> Map.update("nativeMetadata", session_cwd(%{}, cwd), &session_cwd(&1 || %{}, cwd))
        end)
      ]
    end)
  end

  # A goal is its session's own: one in place of another starts without.
  defp left_goal(%{"goal" => %{}, "nativeThreadRef" => %{"nativeId" => id}} = thread, session)
       when id != session,
       do: Map.put(thread, "goal", nil)

  defp left_goal(thread, _session), do: thread

  defp session_cwd(metadata, cwd) when is_binary(cwd), do: Map.put(metadata, "sessionCwd", cwd)
  defp session_cwd(metadata, _cwd), do: Map.delete(metadata, "sessionCwd")

  # OpenCode names a session still untitled at its first prompt with a title model of
  # its own; the session takes the thread's name before any prompt it has changed for.
  defp titled(%{server: nil} = state), do: state

  defp titled(%{thread_id: thread_id, session_id: session} = state) do
    title =
      HalC2.Streams.read(
        thread_id,
        &get_in(HalC2.StreamState.get(&1, "thread"), [thread_id, "title"])
      )

    cond do
      not is_binary(title) or String.trim(title) == "" or state.titled == {session, title} ->
        state

      true ->
        case OpenCode.retitle(state.server, session, title) do
          :ok ->
            %{state | titled: {session, title}}

          {:error, reason} ->
            Logger.warning(
              "could not name the OpenCode session: #{redacted(state.agent, reason)}"
            )

            state
        end
    end
  end

  # Where an OpenCode session stood when the turn began.
  defp leaf(%{server: nil}), do: :unknown

  defp leaf(state) do
    case OpenCode.leaf(state.server, state.session_id) do
      {:ok, leaf} ->
        {:ok, leaf}

      {:error, reason} ->
        Logger.warning("could not read the OpenCode session: #{redacted(state.agent, reason)}")
        :unknown
    end
  end

  # The OpenCode message that began the turn names it, so a rewind or a fork can cut
  # the session there. `leaf` is then spent, or kept as tried for the turn's end.
  defp record_turn(state, opts \\ %{})

  defp record_turn(%{server: server, leaf: {asked, leaf}, turn: turn} = state, opts)
       when server != nil and turn != nil and asked in [:ok, :tried] do
    case OpenCode.turn_message(server, state.session_id, leaf, opts) do
      message when is_binary(message) ->
        began_with(state, message)

      nil ->
        %{state | leaf: {:tried, leaf}}
    end
  end

  defp record_turn(state, _opts), do: state

  defp began_with(%{turn: %{ids: ids}} = state, message) do
    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-turn",
          ids.provider_turn,
          &Map.put(&1, "nativeTurnRef", Entities.provider_ref(message, ids.driver))
        )
      ]
    end)

    %{state | leaf: :unknown}
  end

  # A turn whose answer never comes (one the user has to force stop, or one a crash
  # ends) is never asked for at its end, so it is recorded as soon as OpenCode works on
  # it: at its first output, or at its stop. A session read that hangs must not hold the
  # runtime then; the turn's end asks again.
  defp record_early(%{leaf: {:ok, _}} = state),
    do: record_turn(state, %{recent: 10, timeout: 2_000})

  defp record_early(state), do: state

  # --- updates -------------------------------------------------------------------

  defp turn_update(%{"sessionUpdate" => kind} = update, state) when kind in @output,
    do: updated(update, state |> heard(update) |> record_early())

  defp turn_update(update, state), do: updated(update, heard(state, update))

  # An update as `update/2` reads it, what the terminals it shows printed in their place.
  defp updated(update, state) do
    {state, update} = state |> cleared(update) |> ClientDisplay.read(update)
    update = own_tool(state, update)
    # The title first: a plugin that hears of the tool's end hears the name the thread keeps.
    state = retitled(state, update)
    update |> update(state) |> ClientDisplay.linked(update)
  end

  # What an agent of the protocol's second generation took back of a tool call
  # (`HalC2.Acp.Generation`): the call shows what one that never said it does.
  defp cleared(%{items: items} = state, %{:cleared => fields, "toolCallId" => id})
       when is_map_key(items, id) do
    %{kind: kind, id: item_id} = item = items[id]
    content? = "content" in fields and kind in [:tool, :command]
    # What HAL-C2 calls a tool of its own is not the agent's to take back.
    untitled = if "title" in fields and item[:own] != true, do: item[:untitled]

    if content? and kind == :command,
      do: Orchestration.CommandTail.delete(state.thread_id, item_id)

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "turn-item", item_id, fn entity ->
          entity
          # With its size, which is all a running command's item says of what it printed.
          |> then(
            &if(content?, do: &1 |> Map.put("output", "") |> Map.delete("outputSize"), else: &1)
          )
          |> then(
            &if(kind == :tool and "rawInput" in fields, do: Map.put(&1, "input", %{}), else: &1)
          )
          |> then(&if(untitled, do: Map.put(&1, @labels[kind], untitled), else: &1))
        end)
      ]
    end)

    item = if untitled, do: Map.delete(item, :title), else: item
    item = if "content" in fields, do: Map.drop(item, [:progress, :blocks]), else: item
    item = if kind == :tool and "rawInput" in fields, do: Map.put(item, "input", %{}), else: item
    state = %{state | items: Map.put(items, id, item)}

    # Nor does it show the terminals it named.
    if "content" in fields and state[:client] != nil,
      do: update_in(state.client.shown, &Map.delete(&1, id)),
      else: state
  end

  defp cleared(state, _update), do: state

  # A registry agent's call of one of HAL-C2's own tools, under the name every provider's
  # is shown with. Only an agent that was given the tools can call them. `:own` is an atom,
  # which nothing an agent sends can be.
  defp own_tool(state, %{"sessionUpdate" => s, "toolCallId" => id} = call)
       when s in ["tool_call", "tool_call_update"] do
    with true <- registry?(state),
         {name, input} <- OwnTools.named(call),
         true <- HalC2.Mcp.current(state.thread_id, Entities.instance(state.turn.ids)) != nil do
      call = Map.merge(call, %{:own => true, "title" => name, "kind" => "other"})
      if input, do: Map.put(call, "rawInput", input), else: call
    else
      _ ->
        case state.items[id] do
          # A later update need not name the tool again, and may title it otherwise.
          %{own: true} ->
            input = OwnTools.input(call["rawInput"])
            call = Map.delete(call, "title")
            if input, do: Map.put(call, "rawInput", input), else: call

          _ ->
            call
        end
    end
  end

  defp own_tool(_state, update), do: update

  # A registry agent may give a tool its title, or a better one, once it runs. A command
  # and a file change are known by what they run and change, so a title only takes the
  # place of the plain one they had without either.
  defp retitled(state, %{"toolCallId" => id, "title" => title}) do
    with true <- registry?(state) and non_empty(title, nil) != nil,
         %{kind: kind, id: item_id} = item when kind in [:tool, :command, :file] <-
           state.items[id],
         true <- item[:title] != title do
      commit(state, fn stream ->
        [
          Orchestration.upsert(stream, "turn-item", item_id, fn
            %{"toolName" => _} = entity -> Map.put(entity, "toolName", title)
            %{"input" => "Command"} = entity -> Map.put(entity, "input", title)
            %{"fileName" => "File change"} = entity -> Map.put(entity, "fileName", title)
            entity -> entity
          end)
        ]
      end)

      %{state | items: Map.put(state.items, id, Map.put(item, :title, title))}
    else
      _ -> state
    end
  end

  defp retitled(state, _update), do: state

  defp update(%{"sessionUpdate" => "agent_message_chunk"} = u, state),
    do: chunk(state, u, :assistant)

  defp update(%{"sessionUpdate" => "agent_thought_chunk"} = u, state),
    do: chunk(state, u, :reasoning)

  # The protocol lets an agent send any JSON as a tool's raw input. Only a map names a
  # command, a pattern or an address, so anything else is left out.
  defp update(%{"sessionUpdate" => s, "rawInput" => input} = call, state)
       when s in ["tool_call", "tool_call_update"] and not is_map(input),
       do: update(Map.delete(call, "rawInput"), state)

  defp update(%{"sessionUpdate" => s, "toolCallId" => id} = call, state)
       when s in ["tool_call", "tool_call_update"] and is_map_key(state.subagents, id),
       do: subagent_call(state, id, call)

  defp update(%{"sessionUpdate" => "tool_call", "toolCallId" => id} = call, state) do
    state = plan_file(state, call)
    call = grok_call(call, state)

    cond do
      quiet_call?(call, state) -> quiet_call(state, id, call)
      plan_call?(call, state) -> plan_call(state, id, call)
      subagent_call?(call, state) -> subagent_call(state, id, call)
      true -> tool(state, id, call)
    end
  end

  # What a running command just printed, from Cursor's agent (`packages/cursor-acp`): the new
  # text alone. It is gathered and kept off the thread's log as every running command's is
  # (`HalC2.Orchestration.CommandTail`).
  defp update(
         %{"sessionUpdate" => "tool_call_update", "_meta" => %{"outputDelta" => text}} = call,
         state
       )
       when is_binary(text) do
    case state.items[call["toolCallId"]] do
      %{kind: :command} -> buffer(state, call["toolCallId"], "output", text)
      _ -> state
    end
  end

  defp update(%{"sessionUpdate" => "tool_call_update", "toolCallId" => id} = call, state) do
    state = plan_file(state, call)
    call = grok_call(call, state)

    cond do
      quiet_call?(call, state) -> quiet_call(state, id, call)
      plan_call?(call, state) -> plan_call(state, id, call)
      Map.has_key?(state.items, id) -> tool_update(state, id, call)
      subagent_call?(call, state) -> subagent_call(state, id, call)
      true -> tool_update(state, id, call)
    end
  end

  # The agent's task list for the turn (ACP `plan`), replaced whole on each update. An
  # empty one clears it.
  defp update(%{"sessionUpdate" => "plan", "entries" => []}, state),
    do: clear_plan(state, plan_key(state, nil))

  defp update(%{"sessionUpdate" => "plan", "entries" => entries}, state)
       when is_list(entries),
       do: checklist(state, entries)

  # A plan with an id of its own, in one of the forms ACP has for it.
  defp update(%{"sessionUpdate" => "plan_update", "plan" => %{"planId" => id} = plan}, state)
       when is_binary(id) do
    key = plan_key(state, id)

    case plan do
      %{"type" => "items", "entries" => entries} when is_list(entries) ->
        case Enum.filter(entries, &match?(%{"content" => text} when is_binary(text), &1)) do
          [] -> clear_plan(state, key)
          entries -> checklist(state, entries, key)
        end

      %{"type" => "markdown", "content" => text} when is_binary(text) ->
        checklist(state, [%{"content" => text}], key)

      %{"type" => "file", "uri" => uri} when is_binary(uri) ->
        checklist(state, [%{"content" => "Plan file: #{uri}"}], key)

      _ ->
        text = "[Unsupported ACP plan content: #{meta(plan["type"], "unknown")}]"
        checklist(state, [%{"content" => text}], key)
    end
  end

  defp update(%{"sessionUpdate" => "plan_removed", "planId" => id}, state) when is_binary(id),
    do: clear_plan(state, plan_key(state, id))

  # The agent says it compacts the conversation, and how that went.
  defp update(%{"sessionUpdate" => s, "compactionId" => id} = u, state)
       when s in ["compaction_update", "compaction_summary_chunk"] and is_binary(id) do
    native = "acp-compaction:#{id}"
    fields = %{"driver" => Entities.driver(state.turn.ids), "title" => "Compact context"}
    state = state |> flush() |> ensure_item(native, :compaction, fields)
    item = state.items[native]

    summary =
      case u do
        %{"content" => content} -> (item[:summary] || "") <> block_text([content])
        %{"error" => error} when is_binary(error) -> error
        %{"summary" => [_ | _] = blocks} -> block_text(blocks)
        _ -> item[:summary] || ""
      end
      |> HalC2.Acp.Antigravity.Protocol.bound()

    state = %{state | items: Map.put(state.items, native, Map.put(item, :summary, summary))}

    status =
      case u["status"] do
        "completed" -> "completed"
        failed when failed in ["failed", "cancelled"] -> "failed"
        _ -> nil
      end

    state = if compacted?(u), do: forgotten(state), else: state

    if status,
      do:
        finish_item(
          state,
          native,
          status,
          &if(summary == "", do: &1, else: Map.put(&1, "summary", summary))
        ),
      else: state
  end

  # A plan the agent proposes (HAL-C2's own update, which the Cursor agent sends for
  # Cursor's plan tool): a proposed plan the user can implement once it is whole.
  defp update(%{"sessionUpdate" => "proposed_plan", "planId" => id} = u, state)
       when is_binary(id) do
    native = "plan:#{id}"
    state = state |> flush() |> ensure_item(native, :plan)
    markdown = if is_binary(u["markdown"]) and u["markdown"] != "", do: u["markdown"]

    cond do
      Map.get(state.items[native], :proposed) ->
        state

      u["status"] == "completed" and markdown != nil ->
        state = finish_plan(state, native, markdown)
        %{state | items: Map.update!(state.items, native, &Map.put(&1, :proposed, true))}

      true ->
        state
    end
  end

  # A session notice. It has no id, so each is an item of its own, and the message the
  # agent is writing goes on past it.
  defp update(%{"sessionUpdate" => "notice", "title" => title} = notice, state)
       when is_binary(title) do
    title = title |> String.trim() |> String.slice(0, 1_024)
    description = if is_binary(notice["description"]), do: notice["description"], else: ""
    description = description |> String.trim() |> String.slice(0, 4_096)

    if title == "" do
      state
    else
      message = if description == "", do: title, else: "#{title}\n\n#{description}"
      native = "session-notice:#{state.turn.ids.run}:#{map_size(state.items)}"

      state
      |> flush()
      |> ensure_item(native, :notice, %{"title" => title, "message" => message})
      |> finish_item(native, "completed", & &1)
    end
  end

  # A warning the agent itself announces for the thread (a HAL-C2 update, which
  # the Cursor agent sends when its sandbox cannot run): a system notice.
  defp update(%{"sessionUpdate" => "notice", "message" => message}, state)
       when is_binary(message) do
    native = "notice:#{state.turn.ids.run}:#{:erlang.phash2(message)}"

    state
    |> flush()
    |> ensure_item(native, :notice, %{"title" => message, "message" => message})
    |> finish_item(native, "completed", & &1)
  end

  # Models the agent adds or drops mid-session reach the picker without a provider refresh.
  defp update(%{"sessionUpdate" => "config_option_update", "configOptions" => options}, state)
       when is_list(options) do
    state
    |> offer_models(options)
    |> remember_model(%{"configOptions" => options})
    |> ask_within_cap()
  end

  # OpenCode 2 reports a compaction, asked for (`/compact`) or its own, in the
  # session's info.
  defp update(
         %{
           "sessionUpdate" => "session_info_update",
           "_meta" => %{"opencode/compaction" => %{"status" => "completed"}}
         },
         state
       ),
       do: compaction(state)

  # OpenCode 2 waits to send a failed model request again. OpenCode 1 says nothing of its
  # retries over ACP.
  defp update(
         %{
           "sessionUpdate" => "session_info_update",
           "_meta" => %{"opencode/retry" => %{"attempt" => attempt} = retry}
         },
         state
       )
       when is_integer(attempt) and attempt > 0,
       do: opencode_retry(state, attempt, retry)

  # How full the session's context is, for the context meter.
  defp update(%{"sessionUpdate" => "usage_update", "used" => used} = u, state)
       when is_integer(used) do
    state = review_spent(state, used)

    usage =
      if is_integer(u["size"]) and u["size"] > 0,
        do: %{"usedTokens" => used, "maxTokens" => u["size"]},
        else: %{"usedTokens" => used}

    # A cost is shown only with the currency it is in.
    usage =
      case u["cost"] do
        %{"amount" => amount, "currency" => currency} when is_number(amount) ->
          case meta(currency, nil) do
            code when is_binary(code) and byte_size(code) <= 32 ->
              Map.put(usage, "cost", %{"amount" => amount, "currency" => code})

            _ ->
              usage
          end

        _ ->
          usage
      end

    ids = state.turn.ids
    # The provider turn it came in keeps it too, with when it came: a turn the agent
    # reports nothing in keeps none, never an earlier turn's. That says which run it
    # counts (`HalC2.Orchestration.Handoff.room/3`).
    reported = Map.put(usage, "updatedAt", Entities.now())

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-thread",
          ids.provider_thread,
          &Map.put(&1, "contextUsage", usage)
        ),
        HalC2.StreamState.get(stream, "provider-turn")[ids[:provider_turn]] &&
          Orchestration.upsert(
            stream,
            "provider-turn",
            ids.provider_turn,
            &Map.put(&1, "tokenUsage", reported)
          )
      ]
    end)

    state
  end

  @max_terminal_bytes 1024 * 1024

  # ACP v2: a command the agent runs in a terminal of its own, told whole
  # (`terminal_update`) or as output chunks. It is a command of the turn, never a
  # terminal session, so nobody can type into it.
  defp update(%{"sessionUpdate" => s, "terminalId" => terminal} = u, state)
       when s in ["terminal_update", "terminal_output_chunk"] and is_binary(terminal) do
    native = "acp-agent-terminal:#{terminal}"
    fields = %{"input" => "Terminal", "output" => ""}
    state = state |> flush() |> ensure_item(native, :command, fields)
    item = state.items[native]

    bytes =
      case u do
        %{"sessionUpdate" => "terminal_output_chunk", "data" => data} ->
          Map.get(item, :bytes, "") <> terminal_bytes(data)

        %{"output" => %{"data" => data}} ->
          terminal_bytes(data)

        _ ->
          Map.get(item, :bytes, "")
      end

    over = max(byte_size(bytes) - @max_terminal_bytes, 0)
    bytes = binary_part(bytes, over, byte_size(bytes) - over)

    # What chunks pushed out of a full buffer still counts as output told.
    cut = if s == "terminal_output_chunk", do: Map.get(item, :cut, 0) + over, else: over
    command = if is_binary(u["command"]), do: u["command"], else: item[:command]
    item = Map.merge(item, %{bytes: bytes, cut: cut, command: command})
    state = %{state | items: Map.put(state.items, native, item)}

    shown =
      %{"output" => String.replace_invalid(bytes, "")}
      |> then(&if(command, do: Map.put(&1, "input", command), else: &1))

    cond do
      Map.get(item, :exited) ->
        state

      is_map(u["exitStatus"]) ->
        code = u["exitStatus"]["exitCode"]
        status = if code == 0, do: "completed", else: "failed"
        shown = if is_integer(code), do: Map.put(shown, "exitCode", code), else: shown
        state = finish_item(state, native, status, &Map.merge(&1, shown))
        # What it exits with is its last output, so none is held back any more.
        item = item |> Map.delete(:progress) |> Map.put(:exited, true)
        %{state | items: Map.put(state.items, native, item)}

      true ->
        {output, fields} = Map.pop(shown, "output")
        report(state, native, %{title: command}, output, fields, cut)
    end
  end

  # A registry agent's update of a kind the protocol does not name is shown in the
  # work log rather than dropped. Built-in agents send vendor kinds of their own.
  defp update(%{"sessionUpdate" => kind}, state) when is_binary(kind) do
    if UpdateShape.known?(kind) or HalC2.Acp.driver(state.agent) != "acpRegistry" do
      state
    else
      text = "Unsupported ACP update: #{String.slice(kind, 0, 256)}"
      native = "acp-update:#{state.turn.ids.provider_turn}:#{kind}"

      if Map.has_key?(state.items, native) do
        state
      else
        state
        |> flush()
        |> ensure_item(native, :notice, %{"title" => text, "message" => text})
        |> finish_item(native, "completed", & &1)
      end
    end
  end

  defp update(_update, state), do: state

  # What a review sandbox's budget counts for this session (`HalC2.ReviewSandbox.running_count/2`).
  defp review_spent(state, used) do
    key = state.session_id || "main"
    {count, run} = HalC2.ReviewSandbox.running_count(Map.get(state.review_spent, key), used)
    HalC2.ReviewSandbox.spent(state.thread_id, key, count)
    %{state | review_spent: Map.put(state.review_spent, key, run)}
  end

  defp terminal_bytes(data) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> bytes
      :error -> ""
    end
  end

  defp terminal_bytes(_data), do: ""

  # The text of ACP content blocks.
  defp block_text(blocks) do
    for(%{"type" => "text", "text" => text} when is_binary(text) <- blocks, do: text)
    |> Enum.join("\n")
  end

  defp tool(state, id, call) do
    {kind, fields} = tool_shape(call, state)

    state =
      state
      |> next_segment(id)
      |> flush()
      |> ensure_item(id, kind, fields)
      # A call announced again shows nothing new.
      |> then(&if(is_map_key(state.items, id), do: &1, else: labelled(&1, id, call, true)))
      |> owned(id, call)
      |> place_edit(call)
      |> note_changes(id, call)
      |> note_asks(id, call)
      |> note_read(id, call)

    cond do
      Reads.served?(state, id) ->
        state

      batch?(state, id) ->
        batch_update(state, id, call)

      started = starts(state, id, call) ->
        start_task(state, id, started, call)

      call["status"] in ["completed", "failed", "cancelled"] ->
        state |> asked_of(id, call) |> finish_tool(id, call)

      true ->
        progress(state, id, call)
    end
  end

  # Keeps how a `new?` call reads without its title (`:untitled`), which is what it reads
  # again once it takes that back (`cleared/2`). A command and a file change are known by
  # what they run and change, from when a call first says so: no title names those, and
  # they have none. Nor has a call an earlier MC took, whose title stays.
  defp labelled(state, id, call, new?) do
    case state.items[id] do
      %{kind: kind} = item when is_map_key(@labels, kind) ->
        cond do
          named_by_itself?(kind, call) -> put_in(state.items[id], Map.delete(item, :untitled))
          new? -> put_in(state.items[id][:untitled], untitled(kind, call))
          true -> state
        end

      _ ->
        state
    end
  end

  defp named_by_itself?(:command, call),
    do: non_empty(command_text(call["rawInput"] || %{}, nil), nil) != nil

  defp named_by_itself?(:file, %{"locations" => [%{"path" => path} | _]}), do: is_binary(path)
  defp named_by_itself?(_kind, _call), do: false

  defp untitled(:command, _call), do: "Command"
  defp untitled(:file, _call), do: "File change"
  defp untitled(:tool, call), do: non_empty(call["kind"], "tool")

  # Known before anything of the call is kept: how much of its result is depends on it.
  # An agent may name the tool only in an update.
  defp owned(state, id, %{own: true}), do: put_in(state.items[id][:own], true)
  defp owned(state, _id, _call), do: state

  # What a registry agent's running tool printed so far (`HalC2.Acp.Progress`).
  defp progress(state, id, call) do
    if registry?(state) do
      about =
        for {k, v} when v != nil <- [title: call["title"], status: call["status"]],
            into: %{},
            do: {k, v}

      output = ClientDisplay.text(call["content"]) || raw_output(call["rawOutput"])
      report(state, id, about, output, %{})
    else
      state
    end
  end

  # Shows `output` of a running tool when it is due, with `fields` whenever they change.
  # `cut` is how many bytes were already dropped from its front.
  defp report(state, id, about, output, fields, cut \\ 0) do
    with %{kind: kind, id: item_id} = item when kind in [:command, :tool] <- state.items[id] do
      {show?, progress} =
        Progress.report(item[:progress], kept_as(item), about, output, cut)

      fields = if show?, do: Map.put(fields, "output", progress.output), else: fields

      if fields != %{} do
        commit(state, fn stream ->
          [Orchestration.upsert(stream, "turn-item", item_id, &Map.merge(&1, fields))]
        end)
      end

      %{state | items: Map.put(state.items, id, Map.put(item, :progress, progress))}
    else
      _ -> state
    end
  end

  # The output held back from the thread (`HalC2.Acp.Progress`), written as its turn ends.
  defp show_held(state) do
    held =
      for {_id, %{id: item_id, progress: progress}} <- state.items,
          output = Progress.held(progress),
          do: {item_id, output}

    if held != [] do
      commit(state, fn stream ->
        for {item_id, output} <- held,
            do: Orchestration.upsert(stream, "turn-item", item_id, &Map.put(&1, "output", output))
      end)
    end

    items =
      Map.new(state.items, fn
        {id, %{progress: %{} = progress} = item} ->
          {id, %{item | progress: %{progress | held: false}}}

        entry ->
          entry
      end)

    %{state | items: items}
  end

  # An edit Antigravity asks about before it announces it shows from the asking on, under
  # the request it asked with: `refuse_edit/4` ends one that is not allowed.
  defp announce_edit(state, rpc_id, %{"toolCallId" => id} = call) do
    with true <- antigravity_turn?(state) and not Map.has_key?(state.items, id),
         {:file, fields} <- tool_shape(call, state) do
      state = state |> next_segment(id) |> flush() |> ensure_item(id, :file, fields)
      %{state | items: Map.update!(state.items, id, &Map.put(&1, :asked, rpc_id))}
    else
      _ -> state
    end
  end

  defp announce_edit(state, _rpc_id, _call), do: state

  # Antigravity may never name an edit it did not announce and was not allowed: it does not
  # stay running. One the user accepted is not allowed either when Antigravity offered no
  # option that says so, and is told "cancelled".
  defp refuse_edit(state, rpc_id, decision, answer) do
    refused? =
      decision not in ~w(accept acceptForSession acceptAlways) or
        match?(%{"outcome" => %{"outcome" => "cancelled"}}, answer)

    case refused? && Enum.find(state.items, &match?({_, %{asked: ^rpc_id}}, &1)) do
      {id, _} -> finish_item(state, id, "cancelled", & &1)
      _ -> state
    end
  end

  # An edit Antigravity makes itself shows as a diff from before it runs, while the file
  # still says where the edit goes (`EditDiff`). The first one placed stands.
  defp place_edit(state, %{"toolCallId" => id} = call) do
    with true <- antigravity_turn?(state) and not contained?(state.turn),
         true <- call["status"] in [nil, "pending"],
         %{kind: :file, id: item_id} = item when not is_map_key(item, :diff) <- state.items[id],
         %{} = fields <- EditDiff.fields(call, state.turn.cwd) do
      commit(state, fn stream ->
        [Orchestration.upsert(stream, "turn-item", item_id, &Map.merge(&1, fields))]
      end)

      %{state | items: Map.put(state.items, id, Map.put(item, :diff, fields["diffStr"]))}
    else
      _ -> state
    end
  end

  defp place_edit(state, _call), do: state

  # What an edit changes, by the diff blocks of its call. The update that ends the call need
  # not carry them again.
  defp note_changes(state, id, call) do
    with %{kind: :file} = item <- state.items[id],
         [_ | _] = blocks <- FilePatch.blocks(call["content"]) do
      %{state | items: Map.put(state.items, id, Map.put(item, :blocks, blocks))}
    else
      _ -> state
    end
  end

  defp drop_blocks(items, id) when is_map_key(items, id),
    do: Map.update!(items, id, &Map.delete(&1, :blocks))

  defp drop_blocks(items, _id), do: items

  # The diff a file change ends with: the one placed in its file, or its call's.
  defp file_diff(%{diff: diff}), do: %{"diffStr" => diff}
  defp file_diff(%{blocks: blocks}), do: FilePatch.fields(blocks)
  defp file_diff(_item), do: nil

  # The diff an edit's approval carries. The change itself keeps one that is longer.
  @max_asked_diff 8_000

  defp asked_diff(state, call) do
    case state.items[call["toolCallId"]] do
      %{diff: diff} when byte_size(diff) <= @max_asked_diff -> %{"diff" => diff}
      _ -> %{}
    end
  end

  defp note_read(state, id, call),
    do: if(antigravity_turn?(state), do: Reads.announced(state, id, call), else: state)

  # A cancelled item is left out rather than left pending, so the list can finish;
  # an item with no text is numbered, as OpenCode numbers its to-dos. An empty list
  # clears the one before it.
  defp checklist(state, entries, key \\ nil) do
    fallback = if opencode?(state), do: &"Todo #{&1}", else: &"Step #{&1}"

    steps =
      entries
      |> Enum.reject(&(&1["status"] in ["cancelled", "canceled"]))
      |> Enum.with_index(1)
      |> Enum.map(fn {entry, index} ->
        %{
          "id" => "step-#{index}",
          "text" => non_empty(entry["content"], fallback.(index)),
          "status" =>
            case entry["status"] do
              "completed" -> "completed"
              "in_progress" -> "running"
              _ -> "pending"
            end
        }
      end)

    state |> flush() |> write_todo(key || plan_key(state, nil), steps)
  end

  defp plan_key(state, nil), do: "acp-plan:#{state.turn.ids.run}"
  defp plan_key(state, id), do: "acp-plan:#{state.turn.ids.run}:#{id}"

  # Empties a list the turn showed; one it did not show stays unshown.
  defp clear_plan(state, key) do
    plan = "plan:#{Entities.driver(state.turn.ids)}:#{key}"

    if HalC2.StreamState.fetch(HalC2.Streams.state(state.thread_id), "plan", plan),
      do: state |> flush() |> write_todo(key, []),
      else: state
  end

  # OpenCode's `todowrite` and `question` calls are shown as the checklist and the
  # question they are for, not as tools. Neither version sends an ACP `plan`: the call's
  # result carries the to-dos, at the same place in both, though OpenCode 1 retitles the
  # finished call ("2 todos"). Only OpenCode 2 offers `question` over ACP.
  @quiet_calls ~w(todowrite question)

  defp quiet_call?(%{"toolCallId" => id} = call, state) do
    opencode?(state) and not Map.has_key?(state.items, id) and
      (Map.has_key?(quiet(state), id) or (call["name"] || call["title"]) in @quiet_calls)
  end

  # Held until it ends. One that failed, or brought no list, is a tool call after all.
  defp quiet_call(state, id, call) do
    held = quiet(state)[id]
    state = if held, do: state, else: state |> next_segment(id) |> flush() |> went_on()
    call = Map.merge(held || %{}, Map.reject(call, fn {_, value} -> value == nil end))
    state = put_in(state.turn[:quiet], Map.put(quiet(state), id, call))

    todos =
      case call["rawOutput"] do
        %{"metadata" => %{"todos" => todos}} -> todos
        _ -> nil
      end

    cond do
      call["status"] not in ["completed", "failed", "cancelled"] ->
        state

      call[:asked] ->
        state

      call["status"] == "completed" and is_list(todos) and Enum.all?(todos, &is_map/1) ->
        checklist(state, todos)

      true ->
        state = put_in(state.turn[:quiet], Map.delete(quiet(state), id))
        tool(state, id, call)
    end
  end

  defp quiet(state), do: Map.get(state.turn, :quiet, %{})

  # The call a question came from, which the question itself now shows however it ends.
  defp asked(state, id) when is_binary(id) do
    call = Map.get(quiet(state), id, %{"toolCallId" => id, "name" => "question"})
    put_in(state.turn[:quiet], Map.put(quiet(state), id, Map.put(call, :asked, true)))
  end

  defp asked(state, _id), do: state

  # A new tool ends the message before it.
  defp next_segment(state, id) do
    if Map.has_key?(state.items, id),
      do: state,
      else: %{state | turn: Map.update(state.turn, :segment, 1, &(&1 + 1))}
  end

  defp tool_update(state, id, call) do
    state =
      if Map.has_key?(state.items, id),
        do: state,
        else:
          (fn {kind, fields} -> ensure_item(flush(next_segment(state, id)), id, kind, fields) end).(
            tool_shape(call, state)
          )
          |> labelled(id, call, true)

    state =
      state
      |> labelled(id, call, false)
      |> owned(id, call)
      |> place_edit(call)
      |> note_changes(id, call)
      |> note_asks(id, call)
      |> note_read(id, call)

    cond do
      Reads.served?(state, id) ->
        state

      batch?(state, id) ->
        batch_update(state, id, call)

      # A background task's tool call ends with its task, not its acknowledgement or a
      # later update of the call (upstream #19938).
      id in Map.values(state.tasks) and starts(state, id, call) == nil ->
        running_command(state, id, call)

      state.items[id][:settled] == true ->
        running_command(state, id, call)

      started = starts(state, id, call) ->
        start_task(state, id, started, call)

      call["status"] in ["completed", "failed", "cancelled"] ->
        state |> asked_of(id, call) |> finish_tool(id, call)

      true ->
        state
        |> running_command(id, call)
        |> running_search(id, call)
        |> running_file(id, call)
        |> running_tool(id, call)
        |> running_web(id, call)
        |> progress(id, call)
    end
  end

  # A running update carries the output so far whole: the thread keeps its last
  # `CommandTail.kept/0` bytes, as it does of a finished command's.
  defp bounded_output(output) when is_binary(output),
    do: HalC2.Orchestration.CommandTail.cut(output, HalC2.Orchestration.CommandTail.kept())

  defp bounded_output(output), do: output

  # OpenCode names a command only once it runs (`rawInput` on an in-progress update)
  # and sends its output so far with each update.
  defp running_command(state, id, call) do
    with %{kind: :command, id: item_id} = item <- state.items[id],
         fields =
           %{
             "input" => command_text(call["rawInput"] || %{}, nil),
             # `progress/3` shows a registry agent's.
             "output" =>
               unless(registry?(state), do: bounded_output(ClientDisplay.text(call["content"])))
           }
           |> Map.reject(fn {key, value} -> value in [nil, ""] or item[key] == value end),
         true <- fields != %{} do
      commit(state, fn stream ->
        [Orchestration.upsert(stream, "turn-item", item_id, &Map.merge(&1, fields))]
      end)

      %{state | items: Map.put(state.items, id, Map.merge(item, fields))}
    else
      _ -> state
    end
  end

  # A read or search announced before its input says what it looked for once it runs.
  defp running_search(state, id, call) do
    with %{kind: :search, id: item_id} = item <- state.items[id],
         fields = Map.drop(search_fields(call), Map.keys(item)),
         true <- fields != %{} do
      commit(state, fn stream ->
        [Orchestration.upsert(stream, "turn-item", item_id, &Map.merge(fields, &1))]
      end)

      %{state | items: Map.put(state.items, id, Map.merge(item, fields))}
    else
      _ -> state
    end
  end

  # A file change announced before its input names its file once it runs.
  defp running_file(state, id, %{"locations" => [%{"path" => path} | _]}) when is_binary(path) do
    with %{kind: :file, id: item_id} = item <- state.items[id],
         true <- item["fileName"] != path do
      commit(state, fn stream ->
        [Orchestration.upsert(stream, "turn-item", item_id, &Map.put(&1, "fileName", path))]
      end)

      %{state | items: Map.put(state.items, id, Map.put(item, "fileName", path))}
    else
      _ -> state
    end
  end

  defp running_file(state, _id, _call), do: state

  # A tool announced before its input (Kimi streams it in) shows it once it runs.
  defp running_tool(state, id, %{"rawInput" => input}) do
    with %{kind: :tool, id: item_id} = item <- state.items[id],
         true <- item["input"] != input do
      commit(state, fn stream ->
        [Orchestration.upsert(stream, "turn-item", item_id, &Map.put(&1, "input", input))]
      end)

      %{state | items: Map.put(state.items, id, Map.put(item, "input", input))}
    else
      _ -> state
    end
  end

  defp running_tool(state, _id, _call), do: state

  # A web call announced before its input (OpenCode's) says what it looked for once
  # it runs.
  defp running_web(state, id, call) do
    with %{kind: :web, id: item_id} = item <- state.items[id],
         true <- item["patterns"] in [nil, []],
         %{"patterns" => [_ | _]} = fields <- web_fields(call) do
      commit(state, fn stream ->
        [Orchestration.upsert(stream, "turn-item", item_id, &Map.merge(&1, fields))]
      end)

      %{state | items: Map.put(state.items, id, Map.merge(item, fields))}
    else
      _ -> state
    end
  end

  # --- provider subagents -----------------------------------------------------------

  @uuid "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
  @child_session [
    # OpenCode 2's session ids, in its subagent's answer, background start or failure.
    ~r/<subagent sessionID="(ses_[A-Za-z0-9]+)"/,
    ~r/\(sessionID:\s*(ses_[A-Za-z0-9]+)\)/,
    # OpenCode 1's.
    ~r/\A\s*<task id="(ses_[A-Za-z0-9]+)"/,
    ~r/(?:^|\n)\s*Agent ID:\s*(#{@uuid})\b/i,
    ~r/(?:^|\n)\s*subagent_id:\s*(#{@uuid})\b/i,
    ~r/===\s*Task\s+(#{@uuid})\s*===/i
  ]

  # Devin's (`HalC2.Acp.Devin`).
  defp subagent_call?(%{subagent: true}, _state), do: true

  defp subagent_call?(call, %{kimi: true}), do: Kimi.subagent?(call)

  # Grok's Task / spawn_subagent tool.
  defp subagent_call?(call, %{turn: %{ids: %{driver: "grok"}}}) do
    title = String.downcase(call["title"] || "")
    input = call["rawInput"] || %{}
    variant = String.downcase(to_string(input["variant"] || ""))

    title in ["task", "spawn_subagent"] or String.contains?(title, "spawn subagent") or
      variant in ["task", "cursortask", "spawn_subagent"] or
      Enum.any?([input["subagent_type"], input["subagentType"]], &(is_binary(&1) and &1 != ""))
  end

  # Cursor's and OpenCode's `task` tool runs a subagent to its end inside the tool
  # call: cursor-acp names the call after the SDK's tool, and OpenCode 1's input names
  # the subagent it picked.
  defp subagent_call?(call, %{turn: %{ids: %{driver: driver}}}) do
    input = call["rawInput"] || %{}

    title = String.downcase(call["title"] || "")

    case HalC2.Acp.driver(driver) do
      # OpenCode 2's tool is `subagent`, its input naming the agent it picked.
      "opencode" when title == "subagent" -> true
      d when d in ["cursor", "opencode"] -> title == "task" or present?(input["subagent_type"])
      _ -> false
    end
  end

  defp present?(value), do: is_binary(value) and value != ""

  # Cursor's `createPlan` tool hands the user a plan (cursor-acp names the call after
  # the SDK's tool and repeats its input when it ends). It is a proposed plan once
  # the tool has finished, never a tool call in the timeline.
  defp plan_call?(%{"title" => "createPlan"}, %{turn: %{ids: %{driver: driver}}}),
    do: HalC2.Acp.driver(driver) == "cursor"

  defp plan_call?(_call, _state), do: false

  defp plan_call(state, id, %{"status" => "completed", "rawInput" => %{"plan" => plan}})
       when is_binary(plan) do
    native = "plan:#{id}"

    markdown =
      case String.trim(plan) do
        "" -> @empty_plan
        text -> text
      end

    state |> flush() |> ensure_item(native, :plan) |> finish_plan(native, markdown)
  end

  defp plan_call(state, _id, _call), do: state

  # Grok names a tool "Tool" and reports a command's end in its own result; the call
  # is read as the other agents' are, with a name and a status.
  defp grok_call(call, %{turn: %{ids: %{driver: driver}}}) do
    if HalC2.Acp.driver(driver) == "grok",
      do: call |> grok_mcp() |> grok_mcp_result() |> grok_title() |> grok_status(),
      else: call
  end

  defp grok_call(call, _state), do: call

  # Grok calls an MCP tool through its own `use_tool`, which names it
  # `<server>__<tool>` and wraps its arguments. The call is read as the tool's own,
  # named as Codex names one.
  defp grok_mcp(%{"rawInput" => %{"tool_name" => name, "tool_input" => input}} = call)
       when is_binary(name) do
    with "use_tool" <- get_in(call, ["_meta", "x.ai/tool", "name"]),
         [server, tool] when server != "" and tool != "" <- String.split(name, "__", parts: 2) do
      Map.merge(call, %{"title" => "#{server}.#{tool}", "rawInput" => input || %{}})
    else
      _ -> call
    end
  end

  defp grok_mcp(call), do: call

  # The end of the call has only its result, which is given as MCP's own `CallToolResult`.
  defp grok_mcp_result(%{"rawOutput" => %{"type" => "MCP", "output" => output}} = call) do
    {text, failed} =
      case output do
        %{"Error" => text} -> {text, %{"isError" => true}}
        %{"OkayOutput" => text} -> {text, %{}}
        _ -> {nil, %{}}
      end

    if is_binary(text) do
      result = Map.put(failed, "content", [%{"type" => "text", "text" => text}])
      status = if failed == %{}, do: call["status"], else: "failed"

      call
      |> Map.delete("content")
      |> Map.merge(%{"rawOutput" => {:mcp, result}, "status" => status})
    else
      call
    end
  end

  defp grok_mcp_result(call), do: call

  # What the call is about names it, in this order: its description (a monitor's
  # reads "Monitor: ..."), what kind of call it is, and its command cut to 80
  # characters.
  defp grok_title(%{"title" => title} = call) when title in [nil, ""] or is_binary(title) do
    if String.downcase(String.trim(title || "")) in ["", "tool", "tool call", "terminal"] do
      input = if is_map(call["rawInput"]), do: call["rawInput"], else: %{}
      # Only a command's result is known to be a map: others are any JSON, or an MCP result.
      output = if is_map(call["rawOutput"]), do: call["rawOutput"], else: %{}
      description = non_empty(input["description"], nil)
      variant = input["variant"] |> to_string() |> String.downcase()
      command = non_empty(input["command"], nil) || non_empty(output["command"], nil)

      name =
        cond do
          description && variant == "monitor" &&
              not String.starts_with?(String.downcase(description), "monitor") ->
            "Monitor: " <> description

          description ->
            description

          variant == "monitor" ->
            "Monitor"

          variant in ["task", "cursortask", "spawn_subagent"] ->
            "Task"

          variant in ["taskoutput", "task_output"] ->
            "Task output"

          variant != "" ->
            variant

          is_binary(command) ->
            if utf16_length(command) > 80, do: cut_utf16(command, 77) <> "...", else: command

          true ->
            nil
        end

      if name, do: Map.put(call, "title", name), else: call
    else
      call
    end
  end

  defp grok_title(call), do: call

  defp utf16_length(text),
    do: text |> String.to_charlist() |> Enum.reduce(0, &(&2 + if(&1 > 0xFFFF, do: 2, else: 1)))

  # The first `units` UTF-16 code units of `text`, never half a character or half an
  # emoji sequence.
  defp cut_utf16(text, units) do
    {kept, _} =
      text
      |> String.graphemes()
      |> Enum.reduce_while({[], 0}, fn grapheme, {kept, used} ->
        width = utf16_length(grapheme)

        if used + width > units,
          do: {:halt, {kept, used}},
          else: {:cont, {[grapheme | kept], used + width}}
      end)

    kept |> Enum.reverse() |> Enum.join()
  end

  # A command's exit code decides how it ended; one that exited cleanly and has said
  # nothing yet is still going.
  defp grok_status(%{"rawOutput" => %{"type" => "Bash"} = output} = call) do
    code =
      Enum.find_value(["exit_code", "exitCode", "code"], fn key ->
        if is_integer(output[key]), do: output[key]
      end)

    text = String.trim(ClientDisplay.text(call["content"]) || raw_output(output) || "")

    cond do
      code == nil ->
        call

      code != 0 ->
        Map.put(call, "status", "failed")

      text == "" and call["status"] not in ["completed", "failed"] ->
        Map.put(call, "status", "in_progress")

      true ->
        Map.put(call, "status", "completed")
    end
  end

  defp grok_status(%{"status" => "completed", "kind" => "execute"} = call) do
    text = ClientDisplay.text(call["content"]) || ""

    if text =~ ~r/Exit Code:\s*-?(?!0\b)\d+/i,
      do: Map.put(call, "status", "failed"),
      else: call
  end

  defp grok_status(call), do: call

  # A write to the plan file of a Grok session shows as the thread's plan while Grok is
  # still in plan mode (`HalC2.Acp.GrokPlan`).
  defp plan_file(%{turn: %{ids: %{driver: driver}}} = state, call) do
    markdown =
      if HalC2.Acp.driver(driver) == "grok",
        do: HalC2.Acp.GrokPlan.markdown(call, Map.get(state, :plan_prefixes, []))

    if markdown in [nil, ""] do
      state
    else
      file = plan_file_native(state)
      state = state |> flush() |> ensure_item(file, :plan) |> finish_plan(file, markdown)

      %{state | items: Map.update!(state.items, file, &Map.put(&1, :markdown, markdown))}
    end
  end

  defp plan_file(state, _call), do: state

  # One plan item per run: a later plan-mode turn must not rewrite the earlier plan.
  defp plan_file_native(state), do: "plan:grok-file:#{state.turn.ids.run}"

  # The subagent's own session streams under another session id: its answer goes to
  # its child thread. Updates for a session no subagent has named yet wait for it.
  defp child_session?(session, state),
    do:
      is_binary(session) and state.subagents != %{} and state.session_id != nil and
        session != state.session_id

  # An update for a session of the agent's that is not the thread's, such as one it
  # started by itself, is not the thread's to show.
  defp foreign_session?(session, state),
    do: is_binary(session) and is_binary(state.session_id) and session != state.session_id

  # OpenCode 2 reports a child session in its own notification once the client asks
  # for them (`opencode/child-session-updates`): the child's updates, and how its run
  # ended. That end is the only word of a background child that fails: it never
  # reports back to its parent (upstream pingdotgg/t3code#21979), so every call
  # attached to the child ends with it, a steer that joined its run included. A
  # grandchild's updates and end are its parent subagent's work, not a call the MC
  # names, and a report replayed while a session loads was settled when it first came.
  defp opencode_child(%{"type" => "update", "update" => %{} = update} = params, state) do
    session = params["childSessionId"]

    if not state.replaying and params["parentSessionId"] == state.session_id and
         child_session?(session, state),
       do: child_update(%{"sessionId" => session, "update" => update}, state),
       else: state
  end

  defp opencode_child(
         %{
           "type" => "status",
           "childSessionId" => session,
           "parentSessionId" => parent,
           "status" => status
         },
         %{replaying: false, session_id: parent} = state
       )
       when is_binary(session) and is_binary(parent) and
              status in ["completed", "failed", "interrupted"],
       do: end_task(state, session, status)

  defp opencode_child(_params, state), do: state

  @doc false
  def child_update(%{"sessionId" => session, "update" => update}, state) do
    case child_call(state, session) do
      {id, %{sub: sub} = entry} ->
        sub =
          case update do
            %{"sessionUpdate" => "agent_message_chunk", "content" => %{"text" => text}}
            when is_binary(text) ->
              child_text(sub, update["messageId"], text)

            %{"sessionUpdate" => "agent_thought_chunk", "content" => %{"text" => text}}
            when is_binary(text) ->
              child_thought(sub, update["messageId"], text)

            # The child thread shows its command's output when the command ends.
            %{"_meta" => %{"outputDelta" => _}} ->
              sub

            %{"sessionUpdate" => kind, "toolCallId" => call_id}
            when kind in ["tool_call", "tool_call_update"] and is_binary(call_id) ->
              child_tool(entry, call_id, update, state)

            _ ->
              sub
          end

        state = %{state | subagents: Map.put(state.subagents, id, %{entry | sub: sub})}
        if is_map_key(sub, :held), do: flush_soon(state), else: state

      nil ->
        %{state | orphans: Map.update(state.orphans, session, [update], &(&1 ++ [update]))}
    end
  end

  # A later call naming a child's session (a steer, or a call resuming it) opens a run of
  # the child's own: what the child says from then on is that call's, so it goes to the
  # newest call on the session still running, or the newest of all once each has ended.
  defp child_call(state, session) do
    calls = for {_id, entry} = call <- state.subagents, entry.session == session, do: call

    case Enum.reject(calls, fn {_id, entry} -> Map.get(entry, :done, false) end) do
      [] -> newest(calls)
      running -> newest(running)
    end
  end

  defp newest(calls), do: Enum.max_by(calls, &seq/1, fn -> nil end)

  defp seq(nil), do: 0
  defp seq({_id, entry}), do: Map.get(entry, :seq, 0)

  # A subagent's own tool call, in its child thread, in the same item shapes
  # the parent thread's calls take.
  # An update carries only what changed, so it is merged into the call the child
  # announced before the item is computed, as the parent's calls are. A tool call also
  # ends the message before it: what the child says after it is a new message. News of a
  # call it already made ends none: the child may be saying something meanwhile.
  # Of a subagent that ended, a call its stop cut short stays so whatever is still said of it.
  defp child_tool(%{sub: sub} = entry, call_id, call, state) do
    native = "cursor-task-tool:#{call_id}"
    calls = Map.get(sub, :calls, %{})
    {cleared, call} = Map.pop(call, :cleared, [])
    made? = call["sessionUpdate"] == "tool_call" or not is_map_key(calls, call_id)
    changed = call |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
    call = calls |> Map.get(call_id, %{}) |> Map.drop(cleared) |> Map.merge(changed)
    {type, status, fields} = child_item(call, state)

    fields =
      if "content" in cleared and type in ["dynamic_tool", "command_execution"],
        do: Map.put_new(fields, "output", ""),
        else: fields

    status =
      if Map.get(entry, :done, false) and NativeSubagent.cut_short?(sub, native),
        do: "interrupted",
        else: status

    {call, images} = child_images(call, type, changed["content"], sub.child)
    fields = Map.merge(fields, images)

    sub
    |> Map.merge(%{
      calls: Map.put(calls, call_id, compact_child_call(call, fields)),
      segment: Map.get(sub, :segment, 0) + if(made?, do: 1, else: 0)
    })
    |> NativeSubagent.item(native, type, status, fields)
  end

  # The images of an update of a subagent's call, saved with its child thread as they
  # arrive: the update that ends the call need not carry them again. One that repeats
  # those the call already has saves nothing, which the call keeps their hash to know.
  defp child_images(call, "dynamic_tool", content, child) do
    images = ClientDisplay.images(content)
    seen = :erlang.phash2(images, 4_294_967_296)

    if images == [] or call["imagesSeen"] == seen,
      do: {call, %{}},
      else: {Map.put(call, "imagesSeen", seen), ToolImages.store(%{}, images, child)}
  end

  defp child_images(call, _type, _content, _child), do: {call, %{}}

  # What the next sparse update needs of a call, and no more: the output is kept as the
  # bounded text the item shows (the cache lives in memory and in the durable checkpoint),
  # beside the raw fields `child_item/2` reads the exit code, line counts and results from.
  # A file change's diff is not kept: the item has it, and an update without one leaves it.
  defp compact_child_call(call, fields) do
    output = fields["output"] || fields["failure"]

    raw =
      with %{} = raw <- call["rawOutput"] do
        raw
        |> Map.take(["results", "linesAdded", "linesRemoved", "exitCode", "metadata"])
        |> Map.update("metadata", nil, &Map.take(&1 || %{}, ["exit"]))
        |> Map.reject(fn {_key, value} -> is_nil(value) end)
      end

    call
    |> Map.put(
      "content",
      if(is_binary(output),
        do: [%{"type" => "content", "content" => %{"type" => "text", "text" => output}}]
      )
    )
    |> Map.put("rawOutput", raw)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The child's text, one message per message id (one per stretch between tool calls
  # when the agent names none), so "Checking", a tool and "Done" stay in that order.
  defp child_text(sub, _message_id, ""), do: sub

  defp child_text(sub, message_id, text) do
    {sub, native, whole, started?} = child_chunk(sub, "message", message_id, text)

    # A message shows as it starts. The rest is written on the flush timer, as the
    # parent's own text is: a write for every chunk sends each client that many.
    if started?,
      do: NativeSubagent.hold(sub, native, whole),
      else: NativeSubagent.item(sub, native, "assistant_message", "completed", %{"text" => whole})
  end

  # What the child thinks, written as its messages are, but never its answer.
  defp child_thought(sub, _message_id, ""), do: sub

  defp child_thought(sub, message_id, text) do
    {sub, native, whole, started?} = child_chunk(sub, "thought", message_id, text)

    if started?,
      do: NativeSubagent.hold_thought(sub, native, whole),
      else: NativeSubagent.thought(sub, native, whole)
  end

  # The item a chunk of the child's text or thinking belongs to, that item's text so far
  # with it, and whether the item was there before.
  defp child_chunk(sub, kind, message_id, text) do
    key = message_id || "segment-#{Map.get(sub, :segment, 0)}"
    native = "cursor-task-#{kind}:#{key}"
    # A message is kept under its plain key, as an MC from before thoughts kept it.
    key = if kind == "message", do: key, else: native
    chunks = Map.get(sub, :chunks, %{})
    whole = Map.get(chunks, key, "") <> text
    {Map.put(sub, :chunks, Map.put(chunks, key, whole)), native, whole, is_map_key(chunks, key)}
  end

  # Writes the turn's buffered text (`TurnWriter.flush/2`) and what the subagents said
  # since the last write. They share the flush timer, which the first may cancel.
  defp flush(state, how \\ :all), do: state |> write_children() |> TurnWriter.flush(how)

  defp write_children(state) do
    subagents =
      Map.new(state.subagents, fn {id, entry} ->
        {id, %{entry | sub: NativeSubagent.write_held(entry.sub)}}
      end)

    %{state | subagents: subagents}
  end

  # The same as the runtime stops, whatever stops it: nothing else has this text, and what
  # ends its subagents then may be the thread's record alone (`settle_children/2`). A
  # thread that takes no more writes does not keep the rest of the stop from happening.
  defp leave_children(state) do
    write_children(state)
  catch
    _, _ -> state
  end

  @doc false
  # The item type, status and fields a subagent's tool call is shown with.
  def child_item(call, state) do
    {kind, fields} = tool_shape(call, state)

    type =
      case kind do
        :command -> "command_execution"
        :file -> "file_change"
        :search -> "file_search"
        :web -> "web_search"
        _ -> "dynamic_tool"
      end

    status =
      cond do
        # A tool the agent itself closed as never finished when its run ended.
        get_in(call, ["_meta", "interrupted"]) == true ->
          "interrupted"

        # OpenCode reports a shell command's non-zero exit in its metadata alone, on a
        # call it completes; Cursor's agent reports such a command failed itself.
        call["status"] == "completed" and kind == :command and
            match?(
              %{"metadata" => %{"exit" => code}} when is_integer(code) and code != 0,
              call["rawOutput"]
            ) ->
          "failed"

        call["status"] == "completed" ->
          "completed"

        call["status"] == "failed" ->
          "failed"

        true ->
          "running"
      end

    diff = if kind == :file, do: call["content"] |> FilePatch.blocks() |> FilePatch.fields()
    content = if diff, do: FilePatch.rest(call["content"]), else: call["content"]
    text = ClientDisplay.text(content) || raw_output(call["rawOutput"])

    # The child thread keeps the last `CommandTail.kept/0` bytes, as the parent's does.
    output = bounded_output(text)

    fields =
      fields
      |> then(fn fields ->
        cond do
          kind == :command and is_binary(output) ->
            Map.put(fields, "output", output)

          kind == :file ->
            Map.merge(fields, FileDiff.ended(status, text, diff, fields["fileName"]))

          kind == :tool and is_binary(output) ->
            Map.put(fields, "output", output)

          true ->
            fields
        end
      end)
      |> then(fn fields ->
        case call["rawOutput"] do
          %{"results" => results} when is_list(results) and kind == :search ->
            Map.put(fields, "results", results)

          %{"linesAdded" => added, "linesRemoved" => removed}
          when is_integer(added) and is_integer(removed) and kind == :file ->
            Map.merge(fields, %{"additions" => added, "deletions" => removed})

          _ ->
            fields
        end
      end)
      |> then(fn fields ->
        case kind == :command && reported_exit(call["rawOutput"]) do
          code when is_integer(code) -> Map.put(fields, "exitCode", code)
          _ -> fields
        end
      end)

    {type, status, fields}
  end

  # Kimi Code creates its Agent call before its input has streamed in, so its subagent
  # starts unnamed and is named once the input is whole. The subagent's work and its
  # end are in the session's records (`HalC2.Acp.Kimi`), read while it runs.
  # A Grok subagent task with no description is named after the tool ("Task").
  defp grok_task_title(%{turn: %{ids: %{driver: driver}}}, call) do
    if HalC2.Acp.driver(driver) == "grok", do: non_empty(call["title"], nil)
  end

  defp grok_task_title(_state, _call), do: nil

  defp subagent_call(%{kimi: true} = state, id, call) do
    state = flush(state)
    input = call["rawInput"] || %{}
    prompt = if is_binary(input["prompt"]), do: input["prompt"]

    entry =
      case state.subagents[id] do
        nil ->
          sub =
            NativeSubagent.start(state.turn.ids, id, %{
              "prompt" => prompt,
              "title" => input["description"],
              "model" => input["model"]
            })

          %{
            sub: sub,
            session: nil,
            parent: state.session_id,
            done: false,
            agent: nil,
            named: prompt != nil
          }

        %{named: false} = entry when prompt != nil ->
          %{
            entry
            | sub: NativeSubagent.prompt(entry.sub, prompt, input["description"]),
              named: true
          }

        entry ->
          entry
      end

    entry =
      if input["run_in_background"] == true, do: Map.put(entry, :background, true), else: entry

    state = %{state | subagents: Map.put(state.subagents, id, entry)}

    # Its arguments stream in as many updates; the poll reads its work while it runs,
    # and its call's end reads the last of it.
    state =
      if call["status"] in ["completed", "failed"], do: read_wire(state), else: poll_wire(state)

    entry = state.subagents[id]

    # A background subagent outlives its call, and ends with its record's end.
    if call["status"] in ["completed", "failed"] and not entry.done and
         not (background?(entry) and call["status"] == "completed") do
      output = ClientDisplay.text(call["content"]) || raw_output(call["rawOutput"])
      status = if call["status"] == "failed", do: "failed", else: "completed"
      sub = NativeSubagent.finish(entry.sub, status, output)
      %{state | subagents: Map.put(state.subagents, id, %{entry | sub: sub, done: true})}
    else
      state
    end
  end

  defp subagent_call(state, id, call) do
    state = flush(state)
    output = ClientDisplay.text(call["content"]) || raw_output(call["rawOutput"])
    input = call["rawInput"] || %{}

    prompt = if is_binary(input["prompt"]), do: input["prompt"]

    entry =
      case state.subagents[id] do
        nil ->
          %{
            sub:
              NativeSubagent.start(state.turn.ids, id, %{
                "prompt" => prompt,
                "title" => input["description"] || grok_task_title(state, call),
                # A subagent the call names no model for ran on the session's own.
                "model" => input["model"] || state.model
              }),
            # An agent that streams the subagent's own session names it on the
            # call (Cursor's nested task updates); others name it in the result.
            session: get_in(call, ["_meta", "childSessionId"]),
            # The session it is a child of, which a relaunch must reopen to keep it.
            parent: state.session_id,
            done: false,
            named: prompt != nil,
            # The order calls were made in, for `child_call/2`, also across an MC restart.
            seq: seq(newest(state.subagents)) + 1
          }

        # OpenCode 2 opens its call before its input has streamed in.
        %{named: false} = entry when prompt != nil ->
          %{
            entry
            | sub: NativeSubagent.prompt(entry.sub, prompt, input["description"]),
              named: true
          }

        entry ->
          entry
      end

    fresh =
      cond do
        entry.session == nil ->
          reported_session(call["rawOutput"]) || child_session(output)

        not Map.has_key?(state.subagents, id) ->
          entry.session

        true ->
          nil
      end

    entry = if fresh, do: %{entry | session: fresh}, else: entry

    {waiting, orphans} =
      if fresh, do: Map.pop(state.orphans, fresh, []), else: {[], state.orphans}

    state = %{state | subagents: Map.put(state.subagents, id, entry), orphans: orphans}

    state =
      Enum.reduce(waiting, state, fn update, state ->
        child_update(%{"sessionId" => fresh, "update" => update}, state)
      end)

    entry = state.subagents[id]

    # A background spawn's acknowledgement ends the tool call, not the subagent. So
    # does a completed call that joins the run of a subagent still working, a steer:
    # OpenCode sends one report for both. A failed or stopped steer ends with its own
    # error or interruption.
    joined =
      Enum.any?(state.subagents, fn {other, e} ->
        other != id and not e.done and entry.session != nil and e.session == entry.session
      end)

    cond do
      call["status"] in ["completed", "failed"] and
          ((call["status"] == "completed" and joined) or spawn_ack?(output)) ->
        entry = Map.merge(entry, %{background: true, since: System.monotonic_time()})
        ended_early(%{state | subagents: Map.put(state.subagents, id, entry)}, entry.session)

      # A task the user's stop cut off was stopped, though OpenCode 1 reports it failed
      # with the stop as its error.
      call["status"] in ["completed", "failed"] and not entry.done and stopped?(state, call) ->
        sub = NativeSubagent.finish(entry.sub, "interrupted", nil)
        %{state | subagents: Map.put(state.subagents, id, %{entry | sub: sub, done: true})}

      # A task the agent closed as never finished when its run ended takes the run's
      # outcome, which ends it with the turn (`end_turn_subagents`).
      get_in(call, ["_meta", "interrupted"]) == true and not entry.done ->
        state

      call["status"] in ["completed", "failed"] and not entry.done ->
        status = if call["status"] == "failed", do: "failed", else: "completed"
        sub = NativeSubagent.finish(entry.sub, status, subagent_result(output))
        %{state | subagents: Map.put(state.subagents, id, %{entry | sub: sub, done: true})}

      true ->
        state
    end
  end

  # Told by the server's events, the end of the subagent can come before its launch does.
  defp ended_early(state, session) do
    case Map.pop(state.early_ends, session) do
      {nil, _} ->
        state

      {{status, answer}, left} ->
        end_task(%{state | early_ends: left}, session, status, & &1, answer)
    end
  end

  defp background?(entry), do: Map.get(entry, :background, false)

  # Kimi's records are read from where they reach before a turn's prompt is sent: the
  # turn's subagents' work comes after. While one still runs, they read on from there.
  # A sandboxed Kimi's records are inside its sandbox, and the session id it names could
  # lead to files of the user's, so none are read.
  defp watch_wire(%{kimi: false} = state), do: state

  defp watch_wire(state),
    do: if(contained?(state.turn), do: state, else: watch_records(state))

  defp watch_records(state) do
    running = Enum.any?(state.subagents, fn {_, e} -> not e.done end)

    case state.wire do
      %{session: session} when running and session == state.session_id ->
        state

      wire ->
        dir = Kimi.session_dir(HalC2.Acp.instance_env(state.agent), state.session_id)
        offsets = if dir, do: %{"main" => Kimi.size(Kimi.wire(dir, "main"))}, else: %{}
        timer = wire && wire.timer
        wire = %{session: state.session_id, dir: dir, offsets: offsets, pending: [], timer: timer}
        %{state | wire: wire}
    end
  end

  # Kimi only writes its subagents' work to its records, so they are read again each
  # second while one runs: the subagents the main agent spawned, then each one's own
  # messages, then how they ended. A record can be read before the Agent call it is
  # about reached the MC, so one that names no subagent yet waits for the next read.
  defp read_wire(%{wire: %{} = wire} = state) do
    dir = wire.dir || Kimi.session_dir(HalC2.Acp.instance_env(state.agent), wire.session)

    {records, main} =
      if dir,
        do: Kimi.read(Kimi.wire(dir, "main"), wire.offsets["main"] || 0, "subagent."),
        else: {[], 0}

    records = wire.pending ++ records
    spawned = for %{"type" => "subagent.spawned"} = r <- records, do: r
    ends = for %{"type" => type} = r <- records, type != "subagent.spawned", do: r

    {subagents, waiting} =
      Enum.reduce(spawned, {state.subagents, []}, fn record, {subagents, waiting} ->
        case Enum.find(subagents, fn {id, e} ->
               not e.done and e.agent == nil and Kimi.tool_id(id) == record["parentToolCallId"]
             end) do
          {id, entry} -> {Map.put(subagents, id, %{entry | agent: record["subagentId"]}), waiting}
          nil -> {subagents, [record | waiting]}
        end
      end)

    {subagents, offsets} =
      Enum.reduce(subagents, {subagents, Map.put(wire.offsets, "main", main)}, fn
        {id, %{done: false, agent: agent} = entry}, {subagents, offsets} when is_binary(agent) ->
          {messages, offset} =
            Kimi.read(Kimi.wire(dir, agent), offsets[agent] || 0, "context.append_message")

          blobs = Kimi.blobs(dir, agent)
          sub = Enum.reduce(messages, entry.sub, &Kimi.work(&2, &1, blobs))
          {Map.put(subagents, id, %{entry | sub: sub}), Map.put(offsets, agent, offset)}

        _, acc ->
          acc
      end)

    {subagents, waiting, ended} = Enum.reduce(ends, {subagents, waiting, false}, &kimi_end/2)
    running = Enum.any?(subagents, fn {_, e} -> not e.done end)

    timer =
      cond do
        wire.timer -> wire.timer
        running -> Process.send_after(self(), :kimi_wire, 1_000)
        true -> nil
      end

    # Between turns that may be the last thing a delegated task of this thread waited
    # on, as Grok's background work is (`end_task/3`).
    if ended and state.turn == nil,
      do: Orchestration.Delegation.work_ended(state.thread_id)

    wire = %{wire | dir: dir, offsets: offsets, pending: Enum.reverse(waiting), timer: timer}
    %{state | subagents: subagents, wire: wire}
  end

  defp read_wire(state), do: state

  defp poll_wire(%{wire: %{timer: nil} = wire} = state),
    do: %{state | wire: %{wire | timer: Process.send_after(self(), :kimi_wire, 1_000)}}

  defp poll_wire(state), do: state

  # A turn's foreground subagents end with it: the agent may have exited, or
  # the turn been interrupted, before a subagent that never reported back
  # reached its record or its call. It takes the run's outcome — a run the
  # agent itself cancelled (not the user's stop) cancels its subagents.
  # Background subagents outlive the turn.
  defp end_turn_subagents(state, status) do
    state = if state.kimi, do: read_wire(state), else: state
    status = if status == "interrupted" and state.agent_cancelled, do: "cancelled", else: status

    subagents =
      Map.new(state.subagents, fn
        {id, %{done: false} = entry} ->
          if background?(entry),
            do: {id, entry},
            else: {id, %{entry | sub: NativeSubagent.finish(entry.sub, status, nil), done: true}}

        other ->
          other
      end)

    %{state | subagents: subagents, agent_cancelled: false}
  end

  @kimi_ends %{
    "subagent.completed" => "completed",
    "subagent.failed" => "failed",
    "subagent.cancelled" => "cancelled"
  }

  defp kimi_end(%{"type" => type, "subagentId" => agent} = record, {subagents, waiting, ended})
       when is_map_key(@kimi_ends, type) do
    case Enum.find(subagents, fn {_, e} -> e[:agent] == agent end) do
      {id, %{done: false} = entry} ->
        result = record["resultSummary"] || record["error"]
        sub = NativeSubagent.finish(entry.sub, @kimi_ends[type], result)
        {Map.put(subagents, id, %{entry | sub: sub, done: true}), waiting, true}

      # Already ended, by its Agent call's end.
      {_, _} ->
        {subagents, waiting, ended}

      nil ->
        {subagents, [record | waiting], ended}
    end
  end

  defp kimi_end(_record, acc), do: acc

  # --- Grok's background work -------------------------------------------------------

  # Takes an event of Grok's background work (`GrokWork.handle/2`). A task that is a
  # subagent's session only ends here.
  defp grok(state, {kind, task, status, info}) when is_map_key(state.subagents, task),
    do: grok_subagent(state, kind, task, status, info)

  defp grok(state, {kind, task, status, info} = event) do
    if Enum.any?(state.subagents, fn {_, e} -> e.session == task end),
      do: grok_subagent(state, kind, task, status, info),
      else: grok_event(state, event)
  end

  defp grok(state, event), do: grok_event(state, event)

  defp grok_event(state, event) do
    {work, changes} = GrokWork.handle(state.grok_work, event)
    Enum.reduce(changes, %{state | grok_work: work}, &grok_change/2)
  end

  defp grok_subagent(state, _kind, _task, status, _info) when status in [nil, "running"],
    do: state

  defp grok_subagent(state, _kind, task, status, info),
    do: end_task(state, task, status, & &1, subagent_result(info[:output]))

  # `start_task/4` listed it.
  defp grok_change({:listed, _task, _info}, state), do: state

  # No call of the thread's started it, so the provider thread lists it.
  defp grok_change({:found, task, info}, state) do
    thread = state.turn.ids.provider_thread

    entry = %{
      "taskId" => task,
      "taskType" => if(info.monitor, do: "monitor", else: "command"),
      "description" => info.command
    }

    roster(state, thread, &(&1 ++ [entry]))
    %{state | tasks: Map.put(state.tasks, task, {:roster, thread, info.command})}
  end

  defp grok_change({:printed, task, text}, state),
    do: task_item(state, task, &appended(&1, text))

  defp grok_change({:output, task, text}, state),
    do: task_item(state, task, &Map.put(&1, "output", bounded_output(text)))

  defp grok_change({:ended, task, status, info}, state) do
    ended = for item <- [grok_item(state, task)], item, do: {task, item}
    state = %{state | ended_tasks: Enum.take(ended ++ state.ended_tasks, @ended_tasks)}

    end_task(state, task, status, fn item ->
      cond do
        info[:said] -> appended(item, info.said)
        present?(info[:output]) -> Map.put(item, "output", bounded_output(info.output))
        true -> item
      end
    end)
  end

  defp grok_change({:wait, task, what, ms}, state),
    do: grok_wait(state, {:waited, task, what}, ms)

  defp grok_change({:quiet, n, ms}, state), do: grok_wait(state, {:quiet, n}, ms)
  defp grok_change(:settle, state), do: complete_turn(state)

  defp grok_wait(state, event, ms) do
    Process.send_after(self(), {:grok_wait, event}, ms)
    state
  end

  defp task_item(state, task, fun) do
    # A rewind may have removed the item.
    fun = fn item -> item && fun.(item) end

    if item = grok_item(state, task),
      do: commit(state, &[Orchestration.upsert(&1, "turn-item", item, fun)])

    state
  end

  # The turn item of a task that runs, or of one that ended.
  defp grok_item(state, task) do
    case state.tasks[task] do
      id when is_binary(id) -> state.items[id][:id]
      %{id: id} -> id
      {:roster, _, _} -> nil
      nil -> with {_, item} <- List.keyfind(state.ended_tasks, task, 0), do: item
    end
  end

  defp appended(item, text) do
    before = item["output"] || ""
    gap = if before == "" or String.ends_with?(before, "\n"), do: "", else: "\n"
    Map.put(item, "output", bounded_output(before <> gap <> text))
  end

  defp roster(state, thread, fun) do
    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", thread, fn
          nil -> nil
          entity -> Map.update(entity, "pendingBackgroundTasks", fun.([]), &fun.(&1 || []))
        end)
      ]
    end)
  end

  # What Grok says or does in its turn: its report on work that ended, if it waits for one.
  defp heard(state, update) do
    said? = update["sessionUpdate"] == "agent_message_chunk"
    if grok?(state), do: grok(state, if(said?, do: :said, else: :heard)), else: state
  end

  # A turn held only for word of its background work has its answer: what ends the agent
  # or the wait ends it completed.
  defp let_go(state),
    do: if(GrokWork.held?(state.grok_work), do: complete_turn(state), else: state)

  # The task the call's result started, unless another call is already its own.
  defp starts(state, id, call) do
    with {task, _info} = started <- started(state, call),
         true <- startable?(state, id, task) do
      started
    else
      _ -> nil
    end
  end

  # A command OpenCode 2 left running that cannot be followed is none: its call ends.
  defp started(state, call) do
    cond do
      grok?(state) ->
        GrokWork.started(call)

      opencode?(state) ->
        with {shell, _pid} = launched <- OpenCode.Shells.launched(call),
             false <- is_map_key(state.tasks, shell),
             {:ok, shells} <- OpenCode.Shells.follow(state.shells, launched, agent_pid(state)) do
          {shell, %{shells: shells}}
        else
          _ -> nil
        end

      true ->
        nil
    end
  end

  # None for an agent whose processes are not the machine's (`Connection.os_pid/1`), or
  # one that has just ended.
  defp agent_pid(state) do
    Connection.os_pid(state.conn)
  catch
    :exit, _ -> nil
  end

  defp startable?(state, id, task),
    do: state.tasks[task] in [nil, id] or match?({:roster, _, _}, state.tasks[task])

  # The task's tool call stays running with what it said so far. A monitor's names it so,
  # and says on its input when it runs for the life of the session.
  defp start_task(state, id, {task, info}, call) do
    state =
      if match?({:roster, _, _}, state.tasks[task]),
        do: end_tool_task(state, task, nil, & &1),
        else: state

    state = %{state | tasks: Map.put(state.tasks, task, id)}
    output = bounded_output(ClientDisplay.text(call["content"]))

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "turn-item", state.items[id].id, fn item ->
          item = if output, do: Map.put(item, "output", output), else: item

          if info[:monitor] && item["type"] == "dynamic_tool" do
            input = if is_map(item["input"]), do: item["input"], else: %{}
            input = if info.persistent, do: Map.put(input, "persistent", true), else: input
            Map.merge(item, %{"toolName" => monitor_name(item["toolName"]), "input" => input})
          else
            item
          end
        end)
      ]
    end)

    if info[:shells],
      do: look_again(%{state | shells: info.shells}),
      else: grok(state, {:started, task, info})
  end

  # What a command whose end only its process told is shown to have ended with.
  @shell_ended "(The command ended. OpenCode does not report its exit code here.)"

  # The commands OpenCode 2 left running that have ended since end here. In a turn OpenCode
  # tells its agent by itself. Between turns it does too, in a reply ACP says nothing of: a
  # command the agent waits on wakes the thread, whose run OpenCode then answers with it.
  defp look_at_shells(state) do
    {ended, shells} = OpenCode.Shells.look(state.shells)
    state = %{state | shells: shells}

    told =
      for {id, true} <- ended, state.turn == nil do
        "#{ended_name(state, [], id)} (ended; OpenCode's own notice has its exit code and output)"
      end

    state =
      Enum.reduce(ended, state, fn {id, _}, state ->
        end_tool_task(state, id, "completed", &appended(&1, @shell_ended))
      end)

    state = look_again(state)
    if told == [], do: state, else: wake(%{state | finished: state.finished ++ told})
  end

  # Nothing tells of the end, so the processes are looked at again while there are any.
  defp look_again(%{shells: shells} = state) do
    if shells.timer, do: Process.cancel_timer(shells.timer)

    timer =
      if shells.running != %{} do
        every = Application.get_env(:hal_c2, :opencode_shells_ms, 5_000)
        Process.send_after(self(), :opencode_shells, every)
      end

    %{state | shells: %{shells | timer: timer}}
  end

  # The tasks a call checks on or kills are on the call, which its updates need not
  # repeat, so they are kept on its item until it completes.
  defp note_asks(state, id, call) do
    item = state.items[id]

    case grok?(state) && GrokWork.asks(call) do
      {_kind, [_ | _]} = asks ->
        %{state | items: Map.put(state.items, id, Map.put(item, :asks, asks))}

      _ ->
        state
    end
  end

  # What the end of such a call says of them.
  defp asked_of(state, id, %{"status" => "completed"} = call) do
    events =
      case grok?(state) && (state.items[id][:asks] || GrokWork.asks(call)) do
        {:kills, ids} ->
          for task <- GrokWork.killed(call, ids), do: {:killed, task, "cancelled", %{}}

        {:checks, ids} ->
          GrokWork.checked(call, ids)

        _ ->
          []
      end

    Enum.reduce(events, state, &grok(&2, &1))
  end

  defp asked_of(state, _id, _call), do: state

  # A reminder Grok feeds itself in the root session: of its monitors, and of a
  # background subagent that ended.
  defp reminded(state, %{"content" => %{"text" => text}} = update) when is_binary(text) do
    events = if grok?(state), do: GrokWork.told(text), else: []
    state = Enum.reduce(events, state, &grok(&2, &1))
    if subagent_ended?(update), do: subagent_ended(state, update), else: state
  end

  defp reminded(state, _update), do: state

  # Grok's reminder in the root session that a background subagent ended.
  defp subagent_ended?(%{"sessionUpdate" => "user_message_chunk", "content" => %{"text" => text}})
       when is_binary(text),
       do: text =~ ~r/Background subagent\s+["']?#{@uuid}/i

  defp subagent_ended?(_update), do: false

  defp subagent_ended(state, %{"content" => %{"text" => text}}) do
    [_, session, rest] = Regex.run(~r/Background subagent\s+["']?(#{@uuid})["']?(.*)/is, text)

    # Only the outcome sentence after the id says how it ended: the quoted
    # name ("fix failed tests", "handle cancel errors"), the parenthesised
    # type, and any result text after that sentence may all carry failure
    # words of their own.
    outcome =
      rest
      |> notice_sentence()
      |> String.split(".", parts: 2)
      |> hd()

    status =
      if outcome =~ ~r/\b(fail|crash|cancel|interrupt|error|timed?\s*out)/i,
        do: "failed",
        else: "completed"

    end_task(state, session, status)
  end

  # What follows the notice's id with its leading parenthesised and quoted
  # parts (the subagent's name, its type) stripped off. A parenthesised part
  # may hold quoted text and parentheses of its own: `("handle (cancel) errors")`.
  defp notice_sentence(rest) do
    stripped =
      Regex.replace(
        ~r/^\s*(?:(?<group>\((?:"[^"]*"|'[^']*'|[^()"']|(?&group))*\))|"[^"]*"|'[^']*')/s,
        rest,
        ""
      )

    if stripped == rest, do: rest, else: notice_sentence(stripped)
  end

  # Ends the background task or subagent Grok knows as `task`: a subagent by its
  # tool call or its session id.
  # Between turns Grok is told with a turn of its own (`tell/3`). Nothing wakes another
  # agent, so that may be the last thing a delegated task of this thread waited on:
  # checked as a run's end is, retried while a thread it reads is busy
  # (`Delegation.report/5`). `result` is what a report says the subagent answered.
  defp end_task(state, task, status, fun \\ & &1, result \\ nil) do
    # A steer joins the run of the subagent it names, and one report ends them all. Each
    # call ends with what the subagent said in its own run (an earlier call whose report
    # was lost said its answer before the later one resumed the child, upstream
    # pingdotgg/t3code#36386); one that heard nothing, with the newest call's answer.
    running =
      for {id, e} <- state.subagents, not e.done, id == task or e.session == task, do: {id, e}

    said =
      running
      |> Enum.sort_by(fn {_, e} -> Map.get(e, :seq, 0) end, :desc)
      |> Enum.find_value(fn {_, e} -> NativeSubagent.said(e.sub) end)

    ended =
      cond do
        Map.has_key?(state.tasks, task) ->
          end_tool_task(state, task, status, fun)

        running != [] ->
          Enum.reduce(running, state, fn {id, e}, state ->
            end_subagent(state, id, status, NativeSubagent.said(e.sub) || said || result)
          end)

        true ->
          state
      end

    cond do
      ended == state or ended.turn != nil ->
        ended

      grok?(ended) ->
        tell(ended, ended_name(state, running, task), status)

      # OpenCode 1 goes on by itself with what the subagent said (`reply_begun/2`): the
      # run that shows it ends what the thread was delegated. Should the MC miss that, the
      # next list of the sessions that work does (`child_ask/2`).
      ended.server != nil and status != "interrupted" ->
        name = ended_name(state, running, task)
        %{ended | finished: ended.finished ++ ["#{name} (#{status})"]}

      true ->
        Orchestration.Delegation.work_ended(state.thread_id)
        ended
    end
  end

  defp ended_name(state, running, task) do
    item =
      case {running, state.tasks[task]} do
        {[{_, e} | _], _} -> e.sub.item
        {[], %{id: id}} -> id
        {[], {:roster, _thread, command}} -> {:named, command}
      end

    with id when is_binary(id) <- item,
         entity when entity != nil <-
           HalC2.StreamState.fetch(HalC2.Streams.state(state.thread_id), "turn-item", id) do
      BackgroundWork.describe(entity)
    else
      {:named, command} -> command
      nil -> nil
    end || "a task"
  end

  # What ended after its turn wakes the thread, all of it at once when the last
  # subagent has ended; a command or a monitor may run for good, so none waits for one.
  defp tell(state, name, status) do
    state = %{state | finished: state.finished ++ ["#{name} (#{status})"]}

    if Enum.any?(state.subagents, fn {_, e} -> background?(e) and not e.done end) do
      state
    else
      wake(state)
    end
  end

  # A run of the thread's for what has ended since its last turn. `opts` are the wake's own.
  defp wake(state, opts \\ []) do
    thread = state.thread_id
    runtime = self()
    finished = if state.finished == [], do: ["a subagent"], else: state.finished

    Orchestration.Wake.deliver(
      thread,
      %{
        "text" => "Background work you started has finished: #{Enum.join(finished, ", ")}.",
        "notification" => %{
          "source" => %{"kind" => "background_task"},
          "outcome" => "updated",
          "summary" => "Background work finished"
        }
      },
      [
        instance: state.last_ids && Entities.instance(state.last_ids),
        origin_run_id: state.last_ids && state.last_ids.run,
        on_dropped: fn ->
          send(runtime, {:wake_refused, opts[:message_id]})
          Orchestration.Delegation.work_ended(thread)
        end
      ] ++ opts
    )

    %{state | finished: []}
  end

  defp end_subagent(state, id, status, result, opts \\ []) do
    entry = state.subagents[id]
    sub = NativeSubagent.finish(entry.sub, status, result, opts)
    %{state | subagents: Map.put(state.subagents, id, %{entry | sub: sub, done: true})}
  end

  # While its turn runs the tool call is one of the turn's items; after, its own.
  # `fun` fills in what the end reported.
  defp end_tool_task(state, task, status, fun) do
    {ref, tasks} = Map.pop(state.tasks, task)
    state = %{state | tasks: tasks}

    case ref do
      id when is_binary(id) and is_map_key(state.items, id) ->
        state = finish_item(state, id, status, fun)
        put_in(state.items[id][:settled], true)

      {:roster, thread, _command} ->
        roster(state, thread, &Enum.reject(&1, fn listed -> listed["taskId"] == task end))
        state

      %{id: item_id, node: node_id} ->
        end_item(state, item_id, node_id, status, fun)

      _ ->
        state
    end
  end

  # Antigravity keeps a command it started running after its turn ended: one still
  # running when the turn completes goes on as background work, its tool call's id
  # the task, ended by that call's own end (`antigravity_command_end?/2`).
  defp antigravity_open_commands(state) do
    if antigravity_turn?(state) do
      items = state.thread_id |> HalC2.Streams.state() |> HalC2.StreamState.get("turn-item")

      open =
        for {native, %{kind: :command, id: id}} <- state.items,
            match?(%{"status" => "running"}, items[id]),
            into: %{},
            do: {native, native}

      %{state | tasks: Map.merge(state.tasks, open)}
    else
      state
    end
  end

  defp antigravity_command_end?(
         %{"sessionUpdate" => "tool_call_update", "toolCallId" => id, "status" => status},
         state
       )
       when status in ["completed", "failed", "cancelled"],
       do: Antigravity.antigravity?(state.agent) and is_map_key(state.tasks, id)

  defp antigravity_command_end?(_update, _state), do: false

  # What an Antigravity command's own end reports of it: its output and exit code,
  # over what the command showed; an end with neither keeps what it showed.
  defp ended_command(call) do
    native = HalC2.Acp.Antigravity.Protocol.native_fields(call)

    output =
      native[:output] || ClientDisplay.text(call["content"]) || raw_output(call["rawOutput"])

    exit_code = native[:exit_code] || reported_exit(call["rawOutput"])

    fn entity ->
      entity
      |> then(&if(output, do: Map.put(&1, "output", output), else: &1))
      |> then(&if(is_integer(exit_code), do: Map.put(&1, "exitCode", exit_code), else: &1))
    end
  end

  # Between turns a question still open is OpenCode's, asked by a turn it woke itself for.
  defp work?(state),
    do:
      state.tasks != %{} or state.requests != %{} or
        Enum.any?(state.subagents, fn {_, e} -> background?(e) and not e.done end)

  # Ends the background work cut off with the program that ran it. No run is coming to
  # end the task the thread was delegated, so it ends here if it waited on that work.
  defp work_gone(state, status) do
    if work?(state) do
      state = end_work(state, status)
      Orchestration.Delegation.work_ended(state.thread_id)
      state
    else
      state
    end
  end

  # Ends all background work, running subagents with it, as `status`.
  defp end_work(state, status) do
    state = end_tool_tasks(state, status)

    Enum.reduce(state.subagents, state, fn {id, e}, state ->
      if e.done, do: state, else: end_subagent(state, id, status, nil, cut_off: true)
    end)
  end

  # A relaunch keeps OpenCode's running subagents (`launch/4`) for the session they run
  # in. Those of another session than the one it opened (a load that failed and
  # fell back to a new session, or a rewind onto a fork) are ended: their ends name
  # a parent that is no longer the thread's session, so nothing else would.
  defp orphaned_subagents(state, session_id) do
    Enum.reduce(state.subagents, state, fn {id, e}, state ->
      if e.done or Map.get(e, :parent) == session_id,
        do: state,
        else: end_subagent(state, id, "interrupted", nil, cut_off: true)
    end)
  end

  # Ends the process-bound background tool tasks, and the questions OpenCode waits on,
  # keeping session-bound subagents.
  defp end_tool_tasks(state, status) do
    {forms, requests} = Map.split_with(state.requests, &match?({_, {:form, _, _, _}}, &1))
    state = %{cancel_requests(%{state | requests: forms}) | requests: requests}
    state = %{state | grok_work: state.grok_work |> GrokWork.handle(:stopped) |> elem(0)}
    state = look_again(%{state | shells: %{state.shells | running: %{}}})
    cut_off = &Orchestration.Recovery.cut_off/1
    Enum.reduce(Map.keys(state.tasks), state, &end_tool_task(&2, &1, status, cut_off))
  end

  # Grok keeps background work through a cancel; only stopping its process ends it.
  # The next turn starts it again on the same session. `ending` ends the work.
  defp stop_work(state, status, ending \\ &work_gone/2) do
    if work?(state) do
      state = ending.(state, status)
      if state.conn, do: Connection.stop(state.conn)
      released(%{state | conn: nil, session_id: nil, prompt: nil, server: nil})
    else
      state
    end
  end

  # OpenCode 2 names a subagent's session on its call's end (`metadata.sessionID`).
  defp reported_session(%{"metadata" => %{"sessionID" => session}}) when is_binary(session),
    do: session

  # OpenCode 1 does as soon as the subagent runs.
  defp reported_session(%{"metadata" => %{"sessionId" => session}}) when is_binary(session),
    do: session

  defp reported_session(_raw), do: nil

  # OpenCode asks for its child sessions' own reports (`opencode_child/2`); Copilot
  # sends the session events it is asked for (`copilot_event/2`).
  defp own_capabilities(instance) do
    cond do
      HalC2.Acp.driver(instance) == "opencode" ->
        %{"_meta" => %{"opencode/child-session-updates" => true}}

      HalC2.Acp.copilot?(instance) ->
        %{"_meta" => %{"github.com/copilot" => %{"events" => @copilot_events}}}

      # Devin tells of its subagents, and of which message a chunk is, only when asked to.
      HalC2.Acp.agent_id(instance) == "devin" ->
        %{
          "_meta" => %{
            "cognition.ai/subagentSupport" => true,
            "cognition.ai/messageGrouping" => true
          }
        }

      true ->
        %{}
    end
  end

  defp child_session(nil), do: nil

  defp child_session(output) do
    Enum.find_value(@child_session, fn regex ->
      case Regex.run(regex, output) do
        [_, id] -> id
        _ -> nil
      end
    end)
  end

  defp spawn_ack?(nil), do: false

  defp spawn_ack?(output) do
    # OpenCode 2: "The subagent is working in the background (sessionID: ses_…)".
    # OpenCode 1: `<task id="ses_…" state="running">`.
    output =~ ~r/subagent started in background/i or
      output =~ ~r/\A\s*<task id="[^"]*" state="running">/ or
      output =~ ~r/subagent is working in the background \(sessionID:/i or
      (output =~ ~r/subagent_id:\s*#{@uuid}/i and output =~ ~r/get_command_or_subagent_output/i)
  end

  defp subagent_result(nil), do: nil

  # OpenCode 2 wraps a subagent's answer: `<subagent sessionID="…" state="…">…</subagent>`,
  # and OpenCode 1 its own: `<task id="…" state="…"><task_result>…</task_result></task>`.
  defp subagent_result(output) do
    output
    |> String.replace(
      ~r/\A\s*<subagent sessionID="[^"]*"[^>]*>\n?(.*?)\n?<\/subagent>\s*\z/s,
      "\\1"
    )
    |> String.replace(
      ~r/\A\s*<task id="[^"]*"[^>]*>\n<task_result>\n?(.*?)\n?<\/task_result>\n<\/task>\s*\z/s,
      "\\1"
    )
    # Grok's: what the run cost, then the answer in tags of its own.
    |> String.replace(~r/<subagent_meta>.*?<\/subagent_meta>|<\/?subagent_result>/s, "")
    |> String.replace(~r/(?:^|\n)\s*(?:Agent ID|subagent_id):\s*#{@uuid}[^\n]*(?:\n|$)/i, "\n")
    |> String.trim()
    |> then(&if(&1 == "", do: nil, else: &1))
  end

  defp non_empty(text, fallback) when is_binary(text) do
    case String.trim(text) do
      "" -> fallback
      text -> text
    end
  end

  defp non_empty(_, fallback), do: fallback

  defp chunk(state, %{"content" => %{"type" => "text", "text" => text}} = u, kind)
       when is_binary(text) do
    text = String.slice(text, 0, @max_chunk)
    # Message ids are optional and need only be unique within a turn, so each turn
    # gets its own messages rather than overwriting an earlier turn's.
    # What the agent writes after a tool starts a new message, so the text, the tool
    # and the later text keep their order.
    key = message_key(state.turn, kind, u["messageId"])

    if Map.has_key?(state.items, key) or String.trim(text) != "",
      do: state |> ensure_item(key, kind) |> buffer(key, "text", text),
      else: state
  end

  # Content the client cannot render is shown as a placeholder, never its data.
  defp chunk(state, %{"content" => %{"type" => type} = content} = u, kind)
       when type in ["image", "audio", "resource", "resource_link"] do
    chunk(state, %{u | "content" => %{"type" => "text", "text" => placeholder(content)}}, kind)
  end

  # A text part without text is dropped below, not named as an unknown kind.
  defp chunk(state, %{"content" => %{"type" => type}} = u, kind)
       when is_binary(type) and type != "text" do
    text = "[Unsupported ACP content: #{meta(type, "unknown")}]"
    chunk(state, %{u | "content" => %{"type" => "text", "text" => text}}, kind)
  end

  defp chunk(state, _u, _kind), do: state

  @doc false
  # The item key of a turn's message. A turn begun before v19 has no segment and
  # keeps the key it started with, so an upgrade does not split its message.
  def message_key(%{segment: segment} = turn, kind, message_id),
    do: "#{kind}:#{turn.ids.run}:#{segment}:#{message_id || "current"}"

  def message_key(turn, kind, message_id),
    do: "#{kind}:#{turn.ids.run}:#{message_id || "current"}"

  defp placeholder(%{"type" => "image"} = content),
    do: "[ACP image (#{meta(content["mimeType"], "unknown type")})#{uri(content["uri"])}]"

  defp placeholder(%{"type" => "audio"} = content),
    do: "[ACP audio (#{meta(content["mimeType"], "unknown type")})]"

  defp placeholder(%{"type" => "resource", "resource" => %{"text" => text}}) when is_binary(text),
    do: text

  defp placeholder(%{"type" => "resource", "resource" => resource}) when is_map(resource) do
    mime = meta(resource["mimeType"], nil)
    "[ACP binary resource#{if mime, do: " (#{mime})"}#{uri(resource["uri"])}]"
  end

  defp placeholder(%{"type" => "resource_link"} = content) do
    label = meta(content["title"], nil) || meta(content["name"], nil) || "resource"
    description = meta(content["description"], nil)
    label = if description, do: "#{label}: #{description}", else: label

    case uri(content["uri"]) do
      "" -> label
      ": " <> uri -> label <> "\n" <> uri
    end
  end

  defp placeholder(_), do: "[Unsupported ACP content]"

  defp meta(value, fallback) when is_binary(value) do
    case value |> String.trim() |> String.slice(0, 256) do
      "" -> fallback
      value -> value
    end
  end

  defp meta(_, fallback), do: fallback

  # A data URI would carry the content itself; only real addresses are shown.
  defp uri(value) do
    uri = meta(value, "")

    if uri == "" or String.starts_with?(String.downcase(uri), "data:"),
      do: "",
      else: ": " <> uri
  end

  defp tool_shape(call, state) do
    cond do
      HalC2.Acp.Antigravity.subagent?(call) ->
        subagent_shape(call)

      # An Antigravity tool carrying a command line and no kind is a command.
      antigravity_turn?(state) && call["kind"] in [nil, ""] &&
          HalC2.Acp.Antigravity.Protocol.native_fields(call)[:command] ->
        native = HalC2.Acp.Antigravity.Protocol.native_fields(call)

        {:command,
         %{"input" => native.command, "output" => ""}
         |> then(&if(native[:cwd], do: Map.put(&1, "cwd", native.cwd), else: &1))}

      GrokWork.monitor?(call) and grok?(state) ->
        {:tool, %{"toolName" => monitor_name(call["title"]), "input" => call["rawInput"] || %{}}}

      true ->
        tool_kind(call)
    end
  end

  # A monitor keeps a name that says what it watches (`grok_title/1`).
  defp monitor_name(name), do: if(BackgroundWork.monitor_name?(name), do: name, else: "Monitor")

  defp antigravity_turn?(%{agent: agent}) when not is_nil(agent),
    do: Antigravity.antigravity?(agent)

  defp antigravity_turn?(_state), do: false

  # Antigravity's `start_subagent` tool starts a batch of subagents. The
  # batch shows its own output, or else its detail, or else its title.
  defp subagent_shape(call) do
    prompt =
      subagent_output(call) || ClientDisplay.text(call["content"]) || call["title"] ||
        "Antigravity subagent batch"

    {:subagent,
     %{
       "subagentId" => call["toolCallId"],
       "origin" => "provider_native",
       "title" => "Antigravity subagent batch",
       "prompt" => prompt,
       "result" => nil
     }}
  end

  defp subagent_output(call) do
    case call["rawOutput"] do
      output when is_binary(output) ->
        case String.trim(output) do
          "" -> nil
          text -> HalC2.Acp.Antigravity.Protocol.bound(text)
        end

      _ ->
        nil
    end
  end

  # An Antigravity subagent batch of this turn (not another agent's subagent).
  defp batch?(state, id) do
    antigravity_turn?(state) and match?(%{kind: :subagent}, state.items[id]) and
      not Map.get(state.items[id] || %{}, :batch_done, false)
  end

  # A batch Antigravity reports started is not finished until its turn is;
  # only its failure ends it sooner, with its output as its result.
  defp batch_update(state, id, call) do
    if call["status"] == "failed" do
      output = subagent_output(call) || ClientDisplay.text(call["content"])

      state =
        finish_item(state, id, "failed", fn entity ->
          entity
          |> then(&if(output, do: Map.put(&1, "prompt", output), else: &1))
          |> Map.put("result", output)
        end)

      %{state | items: Map.update!(state.items, id, &Map.put(&1, :batch_done, true))}
    else
      case subagent_output(call) || ClientDisplay.text(call["content"]) do
        nil ->
          state

        prompt ->
          item = state.items[id]

          commit(state, fn stream ->
            [Orchestration.upsert(stream, "turn-item", item.id, &Map.put(&1, "prompt", prompt))]
          end)

          state
      end
    end
  end

  # Batches still open when their turn ends take the turn's ending: idle for
  # a completed turn, interrupted or failed with it.
  defp close_batches(state, status) do
    if antigravity_turn?(state) do
      batch_status =
        case status do
          "completed" -> "idle"
          other -> other
        end

      Enum.reduce(state.items, state, fn
        {id, %{kind: :subagent} = item}, state ->
          if Map.get(item, :batch_done, false),
            do: state,
            else: finish_item(state, id, batch_status, & &1)

        _, state ->
          state
      end)
    else
      state
    end
  end

  defp tool_kind(call) do
    input = call["rawInput"] || %{}
    name = call["title"]
    path = get_in(call, ["locations", Access.at(0), "path"])

    case call["kind"] do
      "execute" ->
        {:command,
         %{"input" => non_empty(command_text(input, call["title"]), "Command"), "output" => ""}}

      kind when kind in ["edit", "delete", "move"] ->
        {:file, %{"fileName" => path || non_empty(call["title"], "File change")}}

      # A read names its file; a search names what it looked for. Their output stays
      # out of the timeline: a file's whole text is too much to send to every client.
      "read" ->
        {:search, file_search(path, path)}

      "search" ->
        {:search, search_fields(call)}

      "fetch" ->
        {:web, web_fields(call)}

      # OpenCode announces its web search and language-server tools by name, as
      # `other`.
      _ when name in ["websearch", "codesearch"] ->
        {:web, web_fields(call)}

      _ when name == "lsp" ->
        {:search, file_search(input["query"] || input["operation"] || path, path)}

      kind ->
        plain = if GrokWork.monitor?(call), do: "Monitor", else: kind || "tool"
        {:tool, %{"toolName" => non_empty(call["title"], plain), "input" => input}}
    end
  end

  # What a web call looked for, from whatever the call says so far.
  defp web_fields(call) do
    input = call["rawInput"] || %{}
    %{"patterns" => Enum.filter([input["url"], input["query"]], &is_binary/1)}
  end

  # What a search or read looked for, from whatever the call says so far.
  defp search_fields(call) do
    input = call["rawInput"] || %{}
    path = get_in(call, ["locations", Access.at(0), "path"])
    file_search(input["pattern"] || input["query"] || path, path)
  end

  defp file_search(pattern, path) do
    Map.reject(
      %{"pattern" => pattern, "results" => path && [%{"fileName" => path}]},
      fn {_key, value} -> not (is_binary(value) or is_list(value)) end
    )
  end

  # The command a tool ran, wherever the agent put it: as text, as a list, as a
  # program and its arguments, or only between backticks in the tool's title.
  defp command_text(%{"command" => command, "args" => [_ | _] = args}, _title)
       when is_binary(command),
       do: Enum.join([command | Enum.filter(args, &is_binary/1)], " ")

  defp command_text(%{"command" => command}, _title) when is_binary(command), do: command
  defp command_text(%{"command" => [_ | _] = argv}, _title), do: Enum.join(argv, " ")

  defp command_text(_input, title) when is_binary(title) do
    case Regex.run(~r/`([^`]+)`/, title) do
      [_, command] -> command
      nil -> title
    end
  end

  defp command_text(_input, _title), do: ""

  defp finish_tool(state, id, call) do
    %{kind: kind} = state.items[id]
    # What it printed last is part of what it leaves, and must not follow its end.
    state = if is_map_key(state.buffer, {id, "output"}), do: flush(state), else: state

    # A command's reported exit code is shown either way; whether it failed
    # the tool depends on who reported it. OpenCode reports a shell command's
    # exit in its metadata alone, where a non-zero one failed the command,
    # and other agents' plain non-zero `exitCode` with no failed status of
    # their own failed it too. Antigravity reports a plain `exitCode` on a
    # completed call: the command ran, and its exit code is not a failed tool
    # by itself.
    exit_code = kind == :command && reported_exit(call["rawOutput"])

    failed_exit? =
      match?(
        %{"metadata" => %{"exit" => code}} when is_integer(code) and code != 0,
        call["rawOutput"]
      ) or
        (is_integer(exit_code) and exit_code != 0 and not antigravity_turn?(state))

    status =
      cond do
        # A tool the user's stop cut off was stopped: OpenCode 1 rewrites it as an
        # error, and agents report a stopped command done like any other.
        stopped?(state, call) -> "interrupted"
        # A tool the agent itself closed as never finished when its run ended.
        get_in(call, ["_meta", "interrupted"]) == true -> "interrupted"
        # A tool the agent cancelled did not complete (upstream #25559).
        call["status"] in ["failed", "cancelled"] -> "failed"
        kind == :command and state.interrupted -> "interrupted"
        failed_exit? -> "failed"
        true -> "completed"
      end

    diff = if kind == :file, do: file_diff(state.items[id])
    content = if diff, do: FilePatch.rest(call["content"]), else: call["content"]

    # The stop's error ("Tool execution aborted") is no output: what ran so far stays.
    output =
      unless stopped?(state, call),
        do:
          (grok?(state) && GrokWork.output(call)) || ClientDisplay.text(content) ||
            raw_output(call["rawOutput"])

    {output, state} = last_output(state, id, output)

    # Antigravity's native command fields and local image previews, under
    # whichever names the call used.
    native =
      if antigravity_turn?(state),
        do: HalC2.Acp.Antigravity.Protocol.native_fields(call),
        else: %{}

    # Saved here, before the thread's stream takes the item.
    images =
      if kind == :tool,
        do: ToolImages.store(%{}, ClientDisplay.images(call["content"]), state.thread_id),
        else: %{}

    # The item keeps the diff, so the texts it was made from can go.
    state = update_in(state.items, &drop_blocks(&1, id))

    finish_item(state, id, status, fn entity ->
      case kind do
        :command ->
          entity
          |> Map.put("output", native[:output] || output || entity["output"] || "")
          |> then(fn entity ->
            cond do
              native[:command] ->
                Map.put(entity, "input", native.command)

              call["rawInput"] ->
                Map.put(entity, "input", command_text(call["rawInput"], entity["input"]))

              true ->
                entity
            end
          end)
          |> then(&if(native[:cwd], do: Map.put(&1, "cwd", native.cwd), else: &1))
          |> then(fn entity ->
            # A command that was cut off did not end by itself: its code says nothing.
            case status != "interrupted" && (native[:exit_code] || exit_code) do
              code when is_integer(code) -> Map.put(entity, "exitCode", code)
              _ -> entity
            end
          end)

        :file ->
          entity
          # A file named only once the call completes (a generated image's path).
          |> then(fn entity ->
            case call do
              %{"locations" => [%{"path" => path} | _]} when is_binary(path) ->
                Map.put(entity, "fileName", path)

              _ ->
                entity
            end
          end)
          |> then(&Map.merge(&1, FileDiff.ended(status, output, diff, &1["fileName"])))
          |> then(fn entity ->
            case call["rawOutput"] do
              %{"linesAdded" => added, "linesRemoved" => removed}
              when is_integer(added) and is_integer(removed) ->
                Map.merge(entity, %{"additions" => added, "deletions" => removed})

              _ ->
                entity
            end
          end)

        :tool ->
          entity
          |> Map.put("output", native[:output] || output || entity["output"] || "")
          |> Map.merge(images)
          |> then(&if(call["rawInput"], do: Map.put(&1, "input", call["rawInput"]), else: &1))
          |> then(
            &if(native[:image_path], do: Map.put(&1, "imagePath", native.image_path), else: &1)
          )

        # What the call named when it was announced stays; the end fills in the rest.
        # Structured results the agent reports at the end (Cursor's searches)
        # are the results, replacing what the announcement could only name.
        :search ->
          case call["rawOutput"] do
            %{"results" => [_ | _] = results} = raw ->
              entity
              |> Map.put("results", results)
              |> then(
                &if(is_binary(raw["pattern"]),
                  do: Map.put(&1, "pattern", raw["pattern"]),
                  else: &1
                )
              )

            _ ->
              Map.merge(search_fields(call), entity)
          end

        # OpenCode announces a web call before its input.
        :web ->
          if entity["patterns"] in [nil, []],
            do: Map.merge(entity, web_fields(call)),
            else: entity

        _ ->
          entity
      end
    end)
  end

  # What a registry agent's tool ends with: the output the end reports, else the last it
  # reported before.
  defp last_output(state, id, output) do
    item = state.items[id]

    if registry?(state) and item.kind in [:command, :tool] do
      output = if is_binary(output), do: Progress.tail(kept_as(item), output), else: output
      state = put_in(state.items[id], Map.delete(item, :progress))
      {output || Progress.held(item[:progress]), state}
    else
      {output, state}
    end
  end

  # The result of one of HAL-C2's own tools is data that clients read, so it is cut only
  # as a command's output is.
  defp kept_as(%{own: true}), do: :command
  defp kept_as(%{kind: kind}), do: kind

  defp stopped?(state, call), do: state.interrupted and call["status"] == "failed"

  defp reported_exit(%{"metadata" => %{"exit" => code}}) when is_integer(code), do: code
  defp reported_exit(%{"exitCode" => code}) when is_integer(code), do: code
  defp reported_exit(_), do: nil

  defp raw_output({:mcp, result}), do: result

  defp raw_output(%{"output" => output}) when is_binary(output) or is_list(output),
    do: raw_output(output)

  defp raw_output(%{"combinedOutput" => output}) when is_binary(output), do: output
  defp raw_output(%{"combined_output" => output}) when is_binary(output), do: output
  defp raw_output(output) when is_binary(output), do: output

  # Output sent as the list of its bytes is the text they spell.
  defp raw_output([_ | _] = bytes) do
    if Enum.all?(bytes, &(is_integer(&1) and &1 in 0..255)),
      do: bytes |> :erlang.list_to_binary() |> String.replace_invalid()
  end

  defp raw_output(_), do: nil

  # The commands and skills a session offers reach the composer as the agent
  # advertises them, which it may do before or between turns.
  defp available_commands(%{
         "sessionUpdate" => "available_commands_update",
         "availableCommands" => commands
       })
       when is_list(commands),
       do: commands

  defp available_commands(_update), do: nil

  # An update HAL-C2 cannot use is left out of the turn, which goes on. The log says what
  # was wrong with it, once for each agent process, and never what the agent sent.
  defp dropped_update(state, flaw) do
    if flaw in state.warned do
      state
    else
      Logger.warning(
        ~s(#{state.agent} sent an update that was dropped: #{flaw} for ) <>
          ~s(method "session/update")
      )

      %{state | warned: [flaw | state.warned]}
    end
  end

  defp offer(state, commands) do
    HalC2.Acp.put_commands(state.agent, commands)
    state
  end

  # --- files ---------------------------------------------------------------------

  # Larger files are not text an agent should take whole.
  @max_read_bytes 10 * 1024 * 1024

  defp unsupported(method),
    do: {:error, %{"code" => -32601, "message" => "#{method} is not supported"}}

  defp turn_trusted(context, fallback) do
    if Map.get(context, :review_sandbox, false) or Map.get(context, :sandbox, false),
      do: false,
      else: HalC2.Projects.trusted?(context[:project_id], fallback)
  end

  # ACP's `fs/read_text_file`: an absolute path that stays, once symlinks resolve,
  # in the workspace or among the uploads, from `line` (1-based) for `limit` lines.
  defp read_text_file(cwd, %{"path" => path} = params) when is_binary(path) do
    if Path.type(path) == :absolute,
      do: read_absolute(cwd, path, params),
      else:
        {:error,
         %{
           "code" => -32602,
           "message" => "ACP fs requests require an absolute path, received '#{path}'."
         }}
  end

  defp read_text_file(_cwd, _params),
    do: {:error, %{"code" => -32602, "message" => "fs/read_text_file needs a path"}}

  defp read_absolute(cwd, path, params) do
    roots = [cwd, HalC2.Attachments.dir()]

    with {:ok, real} <- ClientPolicy.resolve(path, cwd),
         {:inside, true} <- {:inside, Enum.any?(roots, &inside?(real, &1))},
         {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_read_bytes <-
           File.stat(real),
         {:ok, text} <- File.read(real),
         true <- String.valid?(text) do
      {:ok, %{"content" => lines(text, params["line"], params["limit"])}}
    else
      {:inside, false} ->
        refusal = ClientPolicy.refusal(:deny, "fs/read_text_file", path)
        {:error, %{refusal | "code" => -32002}}

      _ ->
        {:error, %{"code" => -32002, "message" => "Could not read text file '#{path}'."}}
    end
  end

  defp inside?(real, root) do
    case HalC2.Paths.real(root) do
      {:ok, root} -> real == root or String.starts_with?(real, root <> "/")
      {:error, _} -> false
    end
  end

  defp lines(text, line, limit) when is_integer(line) or is_integer(limit) do
    text
    |> String.split("\n")
    |> Enum.drop(max((line || 1) - 1, 0))
    |> then(&if(is_integer(limit) and limit >= 0, do: Enum.take(&1, limit), else: &1))
    |> Enum.join("\n")
  end

  defp lines(text, _line, _limit), do: text

  # --- permissions ---------------------------------------------------------------

  # Full-access threads allow without asking; others ask the user. What a reply OpenCode
  # makes unasked asks waits for the run that shows it.
  defp permission(conn, id, params, %{turn: nil} = state) do
    if OpenCode.Replies.running?(replies(state)) do
      keep_reply(state, {:permission, id, params})
    else
      Connection.respond(conn, id, {:ok, %{"outcome" => %{"outcome" => "cancelled"}}})
      state
    end
  end

  defp permission(conn, id, params, state) do
    if Antigravity.antigravity?(state.agent) &&
         HalC2.Acp.Antigravity.Protocol.user_input?(params) do
      antigravity_question(conn, id, params, state)
    else
      permission_request(conn, id, params, state)
    end
  end

  # Antigravity asks its questions on the permission method: one to pick
  # exactly one of its options from, never an approval. A request whose
  # options cannot be told apart is shown as no question at all.
  defp antigravity_question(conn, id, params, state) do
    case HalC2.Acp.Antigravity.Protocol.question(params) do
      nil ->
        Connection.respond(conn, id, {:ok, %{"outcome" => %{"outcome" => "cancelled"}}})
        state

      question ->
        native = params["toolCall"]["toolCallId"]
        {state, request_id} = open_question(flush(state), native, [question])

        %{
          state
          | requests: Map.put(state.requests, request_id, {:antigravity_question, id, params})
        }
    end
  end

  defp permission_request(conn, id, params, state) do
    options = params["options"] || []
    call = params["toolCall"] || %{}

    # A subagent's session keeps its own limit of not delegating further:
    # its ask to start a subagent is refused where it stands, never raised
    # to the user (its other asks follow the thread's access mode as usual).
    # OpenCode 2 asks for a child on the thread's own session and names the
    # child in `_meta` (only past its default depth limit, which fails the
    # call without asking).
    if HalC2.Acp.driver(state.agent) == "opencode" and
         is_map(get_in(call, ["_meta", "opencode/child-session"])) and
         String.downcase(call["name"] || "") == "subagent" do
      Connection.respond(conn, id, {:ok, %{"outcome" => outcome(options, "decline")}})
      state
    else
      permission_ask(conn, id, params, state, options, call)
    end
  end

  defp permission_ask(conn, id, params, state, options, call) do
    state = state |> announce_edit(id, call) |> place_edit(call)
    announced = announced_ask(state, call)

    {kind, prompt} =
      announced || {request_kind(HalC2.Acp.driver(state.agent), call), permission_prompt(call)}

    prompt = if prompt in [nil, ""], do: "Session #{params["sessionId"]}", else: prompt

    # An Antigravity approval offers only the choices Antigravity gives.
    choices =
      if Antigravity.antigravity?(state.agent),
        do: HalC2.Acp.Antigravity.Protocol.approval_options(params)

    approval(
      state,
      {conn, id, options},
      call,
      {kind, prompt},
      &open_request(&1, "#{id}", kind, prompt, choices, asked_diff(state, call)),
      ClientPolicy.covers(announced || call)
    )
  end

  # Goes ahead with a tool the thread's mode or the user's earlier answer allows, and asks
  # about any other with `open`. `covers` is what approving it lets the agent do through the
  # client (`HalC2.Acp.ClientAccess`).
  defp approval(state, {conn, id, options}, call, tool, open, covers \\ nil) do
    if goes_ahead?(state, call, tool, covers) do
      # The mode's answer is a lasting one, so that a registry agent need not ask again. A
      # form is answered once, since the user did not ask for it to be remembered.
      full? = state.turn.runtime_mode == "full-access"
      lasting? = full? and is_list(options) and registry?(state)
      decision = if lasting?, do: "acceptForSession", else: "accept"
      answer = decided(state, options, decision)
      Connection.respond(conn, id, {:ok, answer})
      refuse_edit(state, id, decision, answer)
    else
      {state, request_id} = state |> flush() |> open.()
      request = {:permission, id, options, tool}
      state = %{state | requests: Map.put(state.requests, request_id, request)}
      ClientAccess.asked(state, request_id, covers)
    end
  end

  defp goes_ahead?(state, call, {kind, prompt}, covers) do
    case ClientAccess.approved(state, covers) do
      :yes -> true
      :no -> state.turn.runtime_mode == "full-access"
      :unknown -> allowed?(state, kind, call, prompt)
    end
  end

  # What the agent is told of a `ProviderApprovalDecision`: one of the options it gave, or
  # for a form that asks for approval, what became of the form.
  defp decided(_state, {:form, params}, decision),
    do: HalC2.Codex.Elicitation.response(params, decision)

  defp decided(state, options, decision) do
    outcome =
      if Antigravity.antigravity?(state.agent),
        do: antigravity_outcome(options, decision),
        else: outcome(options, decision)

    %{"outcome" => outcome}
  end

  # Devin asks by tool call id alone (upstream #26647): what is asked is then what the
  # agent announced under that id, as the thread's item for it says.
  defp announced_ask(state, call) do
    with true <- Enum.all?(~w(kind title rawInput), &(call[&1] == nil)),
         %{id: item_id} <- state.items[call["toolCallId"]] do
      item =
        HalC2.Streams.read(
          state.thread_id,
          &HalC2.StreamState.get(&1, "turn-item")[item_id]
        )

      case item do
        %{"type" => "command_execution", "input" => input} -> {"command", input}
        %{"type" => "file_change", "fileName" => file} -> {"file-change", file}
        %{"type" => "file_search", "pattern" => pattern} -> {"file-read", pattern}
        %{"type" => "dynamic_tool", "toolName" => name} -> {"permission", name}
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  # The approval an ACP permission asks for. OpenCode 1 names its permission in the
  # title, OpenCode 2 in `name`: work outside the project (`external_directory`) is a
  # read, and the rest it files under no ACP kind (web fetches, subagents, skills) is
  # approved as a command, as T3 Code's OpenCode adapter did. So is what a registry agent
  # does not name, and its web fetches are reads.
  defp request_kind(driver, call) do
    case {call["kind"], driver} do
      {"execute", _} -> "command"
      {k, _} when k in ["edit", "delete", "move"] -> "file-change"
      {k, _} when k in ["read", "search"] -> "file-read"
      {_, "opencode"} -> if external?(call), do: "file-read", else: "command"
      {"fetch", "acpRegistry"} -> "file-read"
      {_, "acpRegistry"} -> "command"
      _ -> "permission"
    end
  end

  defp external?(call), do: "external_directory" in [call["name"], call["title"]]

  # What an approval says: the command it runs, or — an OpenCode 1 permission,
  # which names the permission and the patterns it covers — the permission's
  # name with each pattern on its own line.
  defp permission_prompt(call) do
    input = call["rawInput"] || %{}

    patterns =
      case input["patterns"] do
        [_ | _] = patterns -> Enum.filter(patterns, &(is_binary(&1) and &1 != ""))
        _ -> []
      end

    case patterns do
      [] -> command_text(input, call["title"])
      _ -> Enum.join([call["title"] || call["name"] || "permission" | patterns], "\n")
    end
  end

  # OpenCode tools that only read, organise or ask: they never wait on an
  # approval, in any access mode (work outside the project and `.env` reads
  # still ask first, below).
  @opencode_free_tools ~w(question glob grep lsp todowrite task skill)

  defp free_tool?("opencode", call) do
    name = call["name"] || call["title"]
    is_binary(name) and String.downcase(name) in @opencode_free_tools
  end

  defp free_tool?(_driver, _call), do: false

  # Full access allows everything. OpenCode and Pi ask about every tool, so HAL-C2
  # applies the mode for them: reads go ahead (OpenCode keeps asking about .env
  # files and anything outside the project), edits go ahead in auto-accept-edits, and what the user allowed for the
  # session goes ahead again. Pi has no auto; its old auto threads ask as approval
  # required does. Antigravity runs full access as its own mode (`yolo`), so what it
  # still asks about there is its own question for the user; its `agy` CLI has no such
  # mode, so HAL-C2 applies full access and auto-accept-edits for it.
  defp allowed?(state, kind, call, prompt) do
    driver = HalC2.Acp.driver(state.agent)
    mode = state.turn.runtime_mode

    cond do
      mode == "full-access" and driver != "antigravity" -> true
      MapSet.member?(state.allowed, {kind, prompt}) -> true
      driver == "antigravity" -> cli_allowed?(state, mode, kind, call)
      driver not in @gated -> false
      driver == "opencode" and outside?(state.turn.cwd, call) -> false
      driver == "opencode" and env_file?(call) -> false
      free_tool?(driver, call) -> true
      kind == "file-read" -> not (driver == "opencode" and env_file?(call))
      kind == "file-change" -> mode == "auto-accept-edits"
      true -> false
    end
  end

  defp cli_allowed?(state, mode, kind, call) do
    (mode == "full-access" or
       (mode == "auto-accept-edits" and kind == "file-change" and
          not outside?(state.turn.cwd, call))) and Antigravity.gated?(state.agent)
  end

  # OpenCode 2 asks about work outside the project as the tool doing it (a read, an
  # edit), with the paths it reaches as locations.
  defp outside?(cwd, call) do
    root = Path.expand(cwd)

    external?(call) or
      Enum.any?(call["locations"] || [], fn
        %{"path" => path} when is_binary(path) ->
          path = Path.expand(path, root)
          path != root and not String.starts_with?(path, root <> "/")

        _ ->
          false
      end)
  end

  # `.env` and `.env.local`, not `.env.example` or `.env.sample`.
  defp env_file?(call) do
    paths =
      [get_in(call, ["rawInput", "path"]), get_in(call, ["rawInput", "filePath"])] ++
        for(%{"path" => path} <- call["locations"] || [], do: path)

    Enum.any?(paths, fn
      path when is_binary(path) ->
        base = Path.basename(path)

        base == ".env" or
          (String.starts_with?(base, ".env.") and
             base not in [".env.example", ".env.sample", ".env.template"])

      _ ->
        false
    end)
  end

  defp remember_allowed(state, tool, decision)
       when decision in ["acceptForSession", "acceptAlways"],
       do: %{state | allowed: MapSet.put(state.allowed, tool)}

  defp remember_allowed(state, _tool, _decision), do: state

  # Antigravity honors only the option of the decision's own kind: accept is
  # allow-once, never an allow-always it did not ask for.
  defp antigravity_outcome(options, decision) do
    kind =
      case decision do
        "accept" -> "allow_once"
        "decline" -> "reject_once"
        d when d in ["acceptForSession", "acceptAlways"] -> "allow_always"
        _ -> nil
      end

    case kind &&
           Enum.find(options, &(&1["kind"] == kind and filled_option?(&1["optionId"]))) do
      %{"optionId" => option} -> %{"outcome" => "selected", "optionId" => option}
      _ -> %{"outcome" => "cancelled"}
    end
  end

  defp filled_option?(value), do: is_binary(value) and String.trim(value) != ""

  # The agent's option for a `ProviderApprovalDecision`, or a cancellation. An option
  # that bypasses the agent's own permission checks (Devin's plan exit offers
  # `plan_bypass` beside `plan_accept_edits`, both allow_once and in no promised
  # order) is never the answer, whether the user approved or the access mode did.
  defp outcome(options, decision) do
    options = Enum.reject(options, &bypass_option?/1)

    wanted =
      case decision do
        "accept" -> ["allow_once", "allow_always"]
        d when d in ["acceptForSession", "acceptAlways"] -> ["allow_always", "allow_once"]
        "decline" -> ["reject_once", "reject_always"]
        _ -> []
      end

    case Enum.find_value(wanted, fn kind -> Enum.find(options, &(&1["kind"] == kind)) end) do
      %{"optionId" => option} -> %{"outcome" => "selected", "optionId" => option}
      nil -> %{"outcome" => "cancelled"}
    end
  end

  defp bypass_option?(%{"optionId" => id}) when is_binary(id),
    do: id |> String.downcase() |> String.contains?("bypass")

  defp bypass_option?(_option), do: false

  defp cancel_requests(state) do
    Enum.reduce(state.requests, %{state | requests: %{}}, fn {request_id, request}, state ->
      answer =
        case request do
          {:form, rpc_id, _params, _ids} ->
            {rpc_id, %{"action" => "cancel"}}

          {:question, rpc_id, _params} ->
            {rpc_id, %{"outcome" => "cancelled"}}

          {:antigravity_question, rpc_id, _params} ->
            {rpc_id, %{"outcome" => %{"outcome" => "cancelled"}}}

          {:permission, rpc_id, options, _tool} ->
            {rpc_id, decided(state, options, "cancel")}

          {rpc_id, _options} ->
            {rpc_id, %{"outcome" => %{"outcome" => "cancelled"}}}
        end

      {rpc_id, result} = answer
      Connection.respond(state.conn, rpc_id, {:ok, result})

      ids = if match?({:form, _, _, _}, request), do: elem(request, 3), else: state.turn.ids
      shown_with(state, ids, &resolve_request(&1, request_id, nil, "cancelled"))
    end)
  end

  # An agent's questions for the user. OpenCode 2 also asks between HAL-C2's turns, in a
  # turn its own background work woke it for; nothing marks where that one starts, so the
  # question is shown with the thread's last turn. A stopped turn asks nothing more, and a
  # form no question can show is declined. A form may also ask for approval.
  defp ask_form(conn, id, params, state) do
    ids =
      cond do
        state.turn == nil -> if opencode?(state), do: state.last_ids
        not state.interrupted -> state.turn.ids
        true -> nil
      end

    approval = Form.approval(id, params)
    questions = if approval == nil, do: Form.questions(params)

    cond do
      ids == nil or (approval != nil and state.turn == nil) ->
        Connection.respond(conn, id, {:ok, %{"action" => "cancel"}})
        state

      approval != nil ->
        approve_form(conn, id, params, approval, state)

      questions == nil ->
        Connection.respond(conn, id, {:ok, %{"action" => "decline"}})
        state

      true ->
        state = if state.turn, do: state |> flush() |> went_on(), else: state

        # OpenCode's tool call that asks says nothing the question does not.
        state =
          if state.turn && opencode?(state),
            do: asked(state, params["toolCallId"]),
            else: state

        {state, request_id} =
          shown_with(state, ids, &open_question(&1, "form:#{ids.run}:#{id}", questions))

        request = {:form, id, params, ids}
        %{state | requests: Map.put(state.requests, request_id, request)}
    end
  end

  # An approval like any other (`permission/4`), answered as the form it came in.
  defp approve_form(conn, id, params, {prompt, message}, state) do
    native = "form:#{state.turn.ids.run}:#{id}"

    approval(
      state,
      {conn, id, {:form, params}},
      %{},
      {"permission", message},
      &open_request(&1, native, "permission", prompt)
    )
  end

  # An OpenCode with a server (1.x) is to have its subagents' permission asks answered:
  # nothing else would (`HalC2.Acp.OpenCode.Asks`). The thread's own session is known by
  # now, so none of the main agent's is. The mode is the one `launch/4` started this
  # connection in, not the thread's or a turn's, and an adopted connection keeps it.
  defp answer_children(%{server: server, conn: conn, session_id: session, mode: mode} = state)
       when server != nil and conn != nil and session != nil do
    OpenCode.Asks.watch(server, conn, session, mode)
    state
  end

  defp answer_children(state), do: state

  # A refused ask is told of once, with the last turn if none runs any more. Asks that
  # cannot be answered matter only while a subagent may be waiting on one, once a run.
  defp child_ask({:refused, ask} = event, state),
    do: child_notice(state, "opencode-ask:#{ask["id"]}", event)

  defp child_ask({:failed, _reason} = event, state) do
    if state.turn != nil and Enum.any?(state.subagents, fn {_, e} -> not e.done end),
      do: child_notice(state, "opencode-asks:#{state.turn.ids.run}", event),
      else: state
  end

  defp child_ask({:woken, message}, state), do: reply_begun(state, message)

  defp child_ask({:busy, session}, state),
    do: %{state | early_ends: Map.delete(state.early_ends, session)}

  defp child_ask({:idle, session, outcome, said}, %{session_id: session} = state),
    do: reply_ended(state, {outcome, said})

  defp child_ask({:idle, session, outcome, said}, state) do
    status = subagent_status(outcome)

    if background_session?(state, session),
      do: end_task(state, session, status, & &1, said && said.text),
      else: put_in(state.early_ends[session], {status, said && said.text})
  end

  # What ended while the server's events were not followed. A subagent launched after the
  # server was asked is not among the sessions, though it works.
  defp child_ask({:working, sessions, asked_at}, state) do
    over =
      for {_, %{done: false, session: session} = e} <- state.subagents,
          background?(e) and e[:since] < asked_at and session != nil and session not in sessions,
          uniq: true,
          do: session

    state = Enum.reduce(over, state, &end_task(&2, &1, "completed"))

    replying? = OpenCode.Replies.running?(replies(state))

    cond do
      replying? and state.session_id not in sessions ->
        reply_ended(state, {:completed, nil})

      # What OpenCode says of a subagent that ended may have begun unseen as well. No run
      # is sure to show it, so the caller of a delegated thread hears now.
      not replying? and state.turn == nil and state.finished != [] ->
        Orchestration.Delegation.work_ended(state.thread_id)
        state

      true ->
        state
    end
  end

  defp background_session?(state, session),
    do:
      Enum.any?(state.subagents, fn {_, e} ->
        background?(e) and not e.done and e.session == session
      end)

  defp subagent_status({:failed, _error}), do: "failed"
  defp subagent_status(outcome), do: Atom.to_string(outcome)

  defp child_notice(%{turn: nil, last_ids: nil} = state, _native, _event), do: state

  defp child_notice(state, native, event) do
    items = state.items

    if Map.has_key?(items, native) do
      state
    else
      write = fn state ->
        state
        |> flush()
        |> ensure_item(native, :notice, OpenCode.Asks.notice(event), confirms: false)
        |> finish_item(native, "completed", & &1)
      end

      shown = shown_with(state, state.last_ids, write)
      if state.turn, do: shown, else: %{shown | items: items}
    end
  end

  # Runs a write that goes by the turn's ids, also when that turn is over.
  defp shown_with(%{turn: nil} = state, ids, write) do
    case write.(%{state | turn: %{ids: ids}}) do
      {state, result} -> {%{state | turn: nil}, result}
      state -> %{state | turn: nil}
    end
  end

  defp shown_with(state, _ids, write), do: write.(state)

  # `/compact` alone in an OpenCode 1, Cursor or Grok thread compacts its
  # conversation, and none of them says so; the work log does, when the turn completes.
  defp compacted(state, "completed") do
    turn = state.turn

    cond do
      turn == nil or not compact?(turn) ->
        state

      Entities.driver(turn.ids) in ["opencode", "cursor", "grok"] or kiro_compacts?(state, turn) ->
        compaction(state)

      true ->
        forgotten(state)
    end
  end

  defp compacted(state, _status), do: state

  defp compacted?(update),
    do: update["sessionUpdate"] == "compaction_update" and update["status"] == "completed"

  # A compacted conversation no longer holds HAL-C2's instructions, so the next prompt
  # carries them again (`prompt/2`; upstream #21053).
  defp forgotten(state), do: %{state | announced: nil}

  # "Context compacted" in the work log, once a turn however often it happens.
  defp compaction(state) do
    native = "compaction:#{state.turn.ids.run}"

    if Map.has_key?(state.items, native) do
      state
    else
      state
      |> flush()
      |> ensure_item(native, :compaction, %{
        "driver" => Entities.driver(state.turn.ids),
        "title" => "Context compacted"
      })
      |> finish_item(native, "completed", & &1)
      |> forgotten()
    end
  end

  # --- the replies OpenCode 1 makes unasked ----------------------------------------

  # Those of the session the agent has open: another agent, or another session, has
  # nothing left of them, and the runs that were to show them ask it instead.
  defp replies(state), do: OpenCode.Replies.of(state.replies, {state.conn, state.session_id})

  defp keep_reply(%{server: nil} = state, _kept), do: state

  defp keep_reply(state, kept),
    do: %{state | replies: OpenCode.Replies.keep(replies(state), kept)}

  # While a turn runs, its prompt is in the session too and the reply is part of it.
  defp reply_begun(%{turn: nil} = state, message) do
    id = Entities.new_id("message")
    state = drop_ended_replies(state)
    replies = OpenCode.Replies.woken(replies(state), message, id)
    wake(%{state | replies: replies}, message_id: id)
  end

  defp reply_begun(state, _message), do: state

  # The run of the reply `id` will not start. What the reply asked is turned down, as the
  # agent waits for the answer.
  defp drop_reply(state, id) do
    {asked, replies} = OpenCode.Replies.drop(replies(state), id)

    for request <- asked,
        do:
          Connection.respond(
            state.conn,
            request,
            {:ok, %{"outcome" => %{"outcome" => "cancelled"}}}
          )

    %{state | replies: replies}
  end

  # A run can also end before this runtime was asked for it (its provider was turned off,
  # its checkout failed), of which nothing is sent here.
  defp drop_ended_replies(state) do
    case replies(state).waiting do
      [] ->
        state

      waiting ->
        runs = HalC2.StreamState.list(HalC2.Streams.state(state.thread_id), "run")
        over = for %{"completedAt" => at} = run when at != nil <- runs, do: run["userMessageId"]
        for(%{id: id} <- waiting, id in over, do: id) |> Enum.reduce(state, &drop_reply(&2, &1))
    end
  end

  defp reply_ended(state, ending) do
    showing? = state.turn != nil

    case OpenCode.Replies.ended(replies(state), ending) do
      {:show, rest, replies} when showing? ->
        state = Enum.reduce(rest, %{state | replies: replies}, &turn_update/2)
        {:noreply, state} = answer(state, :prompt, prompt_answer(elem(ending, 0)))
        state

      # `:kept`, or a turn that was ended before its reply was.
      over ->
        %{state | replies: elem(over, tuple_size(over) - 1)}
    end
  end

  # How ACP would have answered a prompt that ended so.
  defp prompt_answer(:completed), do: {:ok, %{"stopReason" => "end_turn"}}
  defp prompt_answer(:interrupted), do: {:ok, %{"stopReason" => "cancelled"}}

  defp prompt_answer({:failed, error}) do
    data = if is_map(error["data"]), do: error["data"], else: %{}

    {:error,
     %{
       "message" => data["message"] || error["name"] || "OpenCode failed.",
       "data" => %{"errorName" => error["name"], "statusCode" => data["statusCode"]}
     }}
  end

  # A turn that shows a reply of OpenCode's own sends it no prompt. One that starts while
  # a reply runs has its prompt read by it.
  defp begin_turn(%{server: nil} = state, turn), do: prompt(state, turn)

  defp begin_turn(state, turn) do
    state = drop_ended_replies(state)

    case OpenCode.Replies.begin(replies(state), turn.ids[:message]) do
      {:show, reply, replies} ->
        turn = Map.delete(turn, :resend)

        state =
          %{state | replies: replies, turn: turn, prompt: true}
          |> began_with(reply.message)
          |> Silence.watch()
          |> show_kept(reply.kept)

        if reply.ending, do: reply_ended(state, reply.ending), else: state

      {:joined, replies} ->
        complete_turn(%{state | replies: replies})

      {:join, kept, replies} ->
        %{state | replies: replies} |> prompt(turn) |> show_kept(kept)

      {:none, replies} ->
        prompt(%{state | replies: replies}, turn)
    end
  end

  defp show_kept(%{turn: nil} = state, _kept), do: state

  defp show_kept(state, kept) do
    Enum.reduce(kept, state, fn
      {:update, update}, state -> turn_update(update, state)
      {:permission, id, params}, state -> permission(state.conn, id, params, state)
    end)
  end

  # The turn's background tasks go on without it.
  defp keep_work(state) do
    state = state |> flush() |> show_held() |> antigravity_open_commands()

    {tasks, items} =
      Enum.reduce(state.tasks, {state.tasks, state.items}, fn
        {task, id}, {tasks, items} when is_binary(id) and is_map_key(items, id) ->
          {Map.put(tasks, task, Map.take(items[id], [:id, :node])), Map.delete(items, id)}

        _, acc ->
          acc
      end)

    %{state | tasks: tasks, items: items}
  end

  defp complete_turn(state), do: state |> keep_work() |> end_turn("completed", nil)

  # A turn whose background work goes on has had `keep_work/1` first.
  defp end_turn(state, status, failure) do
    state =
      state
      |> ClientAccess.end_turn()
      |> flush()
      |> show_held()
      |> close_batches(status)
      |> close_open_items(status)
      |> end_turn_subagents(status)
      |> cancel_requests()

    finish(state, status, failure)

    %{
      Map.delete(state, :busy)
      | turn: nil,
        last_ids: state.turn.ids,
        grok_work: state.grok_work |> GrokWork.handle(:over) |> elem(0),
        items: %{},
        prompts: :gen_server.reqids_new(),
        answer: nil,
        grok_prompt: nil,
        grok_done:
          if(state.grok_prompt,
            do: Enum.take(state.grok_done ++ [state.grok_prompt], -128),
            else: state.grok_done
          )
    }
  end

  # What may invoke a skill: a `$name`, or a `/name` the message starts with.
  @skill_mention ~r/(^|\s)\p{Sc}[a-zA-Z0-9]|\A\s*\/[a-zA-Z0-9]/u

  # The message, with where its files are; images inline when the agent takes them.
  # Reads only this turn's own attachment files, already stored by the MC.
  # sobelow_skip ["Traversal.FileModule"]
  defp acp_prompt(turn, capabilities, instructions, trusted) do
    attachments = Map.get(turn, :attachments, [])
    said = HalC2.Pi.said(turn.text, turn[:history]) || ""
    message = HalC2.Attachments.prompt_text(turn.text, attachments)

    # Cursor invokes a skill by its slash name; HAL-C2's composer mentions one as `$name`.
    message =
      if turn.ids.driver == "cursor" and (message =~ @skill_mention or said =~ @skill_mention),
        do:
          HalC2.Acp.cursor_skill_mentions(
            message,
            HalC2.Orchestration.Entities.instance(turn.ids),
            turn.cwd,
            said: said,
            trusted: trusted
          ),
        else: message

    message =
      if instructions,
        do:
          "<hal_c2_orchestration_instructions>#{instructions}</hal_c2_orchestration_instructions>\n\n<user_request>\n#{message}\n</user_request>",
        else: message

    text = [%{"type" => "text", "text" => message}]

    cond do
      Antigravity.antigravity?(turn.ids.driver) ->
        video? = get_in(capabilities || %{}, ["promptCapabilities", "video"]) == true

        case HalC2.Acp.Antigravity.attachment_blocks(attachments, video?) do
          {:ok, blocks} -> {:ok, text ++ blocks}
          {:error, _} = error -> error
        end

      true ->
        images =
          if get_in(capabilities || %{}, ["promptCapabilities", "image"]) == true do
            for {mime, data} <- HalC2.Attachments.native_images(attachments),
                do: %{"type" => "image", "mimeType" => mime, "data" => data}
          else
            []
          end

        # Plain text rides as embedded context for OpenCode, whose model APIs
        # refuse other text files (a page, a sheet, a stylesheet): those stay
        # the path the prompt names. So does a plain file past the bytes a
        # thread keeps of text (`CommandTail.kept/0`), which the agent can
        # still read selectively by path instead of taking it all into its
        # context at once. Other agents keep path-only text.
        embedded =
          if HalC2.Acp.driver(Entities.instance(turn.ids)) == "opencode" and
               get_in(capabilities || %{}, ["promptCapabilities", "embeddedContext"]) == true do
            for %{mime_type: "text/plain", path: path} <- attachments,
                is_binary(path),
                {:ok, body} <- [File.read(path)],
                byte_size(body) <= HalC2.Orchestration.CommandTail.kept(),
                String.valid?(body) do
              %{
                "type" => "resource",
                "resource" => %{
                  "uri" => "file://" <> path,
                  "mimeType" => "text/plain",
                  "text" => body
                }
              }
            end
          else
            []
          end

        {:ok, text ++ images ++ embedded}
    end
  end

  # Asked of every tool update, so the settings are read only for a driver that is neither:
  # an MC without its provider plugins names an instance as its own driver.
  defp registry?(%{turn: %{ids: %{driver: driver}}} = state) do
    driver == "acpRegistry" or
      (not HalC2.Acp.built_in?(driver) and HalC2.Acp.driver(state.agent) == "acpRegistry")
  end

  defp registry?(_state), do: false

  defp grok?(state), do: HalC2.Acp.driver(state.agent) == "grok"

  # An OpenCode instance of any id: its driver, never the id, says it is OpenCode.
  defp opencode?(state), do: HalC2.Acp.driver(state.agent) == "opencode"

  # Grok reports at start-up that it takes no images, but it does. ACP has no word for
  # video: whether Antigravity takes one is known from its release and model.
  defp prompt_capabilities(state) do
    cond do
      grok?(state) ->
        prompt_capability(state.capabilities, "image", true)

      antigravity_turn?(state) ->
        video? = HalC2.Acp.Antigravity.takes_video?(state[:release], state.model, state.options)
        prompt_capability(state.capabilities, "video", video?)

      true ->
        state.capabilities
    end
  end

  defp prompt_capability(capabilities, name, value) do
    capabilities = capabilities || %{}
    prompt = Map.put(capabilities["promptCapabilities"] || %{}, name, value)
    Map.put(capabilities, "promptCapabilities", prompt)
  end

  # Sends the turn's prompt; its answer ends the turn (`answer/3`). It is in the
  # connection's mailbox before this returns, and a steer or a cancel this process sends
  # the same connection later lands behind it, so the agent reads the prompt first.
  defp prompt(state, turn) do
    turn = if grok?(state), do: grok_skill(turn), else: turn
    state = %{titled(state) | leaf: leaf(state)} |> watch_wire()
    current = instruction_state(state, turn)
    slash? = String.starts_with?(String.trim_leading(turn.text || ""), "/")

    # ACP prompts carry HAL-C2's instructions only when they change: first
    # with the tools, then again when the mode or the tools do — and never
    # in front of a slash command, which stays at the start.
    # A resume says nothing (`goes_on/2`), so they wait for the next message.
    resume? = Handoff.bare_resume?(turn)
    announce? = current.has_mcp and current != state.announced and not slash? and not resume?
    text = if announce?, do: HalC2.Mcp.Instructions.acp_instructions(current)

    text =
      if text &&
           ((state.kimi && HalC2.Mcp.workers_only?(%{})) or
              (grok?(state) and state[:workers_only] == true)),
         do: text <> HalC2.Mcp.workers_only_note(),
         else: text

    prompt =
      if resume?,
        do: {:ok, []},
        else: acp_prompt(turn, prompt_capabilities(state), text, state.trusted)

    case prompt do
      {:ok, prompt} ->
        # Grok's prompt carries an id of its own, which its completion notice
        # names when the prompt request itself is never answered. The
        # previous turn's id is already retired: every turn ends through
        # `end_turn/3`, which moves it to `grok_done`.
        {params, state} =
          if grok?(state) do
            id = "hal-c2-xai-prompt-#{state.grok_seq + 1}"

            {%{
               "sessionId" => state.session_id,
               "prompt" => prompt,
               "_meta" => %{"promptId" => id, "requestId" => id}
             }, %{state | grok_prompt: id, grok_seq: state.grok_seq + 1}}
          else
            {%{"sessionId" => state.session_id, "prompt" => prompt}, state}
          end

        state = recorded_from(state)
        drop_idle_errors(state.conn, state.session_id)

        {method, params} =
          if kiro_compacts?(state, turn),
            do: {@kiro_compact, %{"sessionId" => state.session_id}},
            else: {"session/prompt", params}

        prompts = Connection.request(state.conn, method, params, :prompt, state.prompts)
        state = state |> Map.delete(:busy) |> Map.put(:told_before, state.announced)
        state = Map.put(state, :copilot_started, false)

        Silence.watch(%{
          handed_fresh(state, turn)
          | announce: false,
            announced: if(announce?, do: current, else: state.announced),
            prompt: true,
            prompts: prompts
        })

      # An attachment changed under the turn since it was checked; the typed
      # text is not sent without it, nor is the thread a new session was to be handed.
      {:error, message} ->
        end_turn(never_got(state), "failed", message)
    end
  end

  # A Grok message that starts by naming a skill, as Grok's own command for it.
  defp grok_skill(%{text: text} = turn) when is_binary(text) do
    instance = HalC2.Orchestration.Entities.instance(turn.ids)
    %{turn | text: GrokSkills.command(text, instance, turn.cwd, turn[:project_id])}
  end

  defp grok_skill(turn), do: turn

  # Where Antigravity's record of the session stands before the prompt (`TurnRecord`).
  defp recorded_from(state) do
    if antigravity_turn?(state),
      do: put_in(state.turn[:record], TurnRecord.mark(state.agent, state.session_id)),
      else: state
  end

  # A read, never a preparation: a prompt must not rotate the credential the
  # live session's header, environment and bridge still carry. A flipped
  # access setting relaunches at the next `ensure_session/2` instead.
  defp instruction_state(state, turn) do
    instance = Entities.instance(turn.ids)
    server = HalC2.Mcp.current(state.thread_id, instance)

    %{
      interaction_mode: Map.get(turn, :interaction_mode) || "default",
      # A server kept to its plugin's tools has nothing of orchestration to announce.
      has_mcp: server != nil and not Map.has_key?(server, :report),
      capabilities:
        HalC2.Mcp.capabilities(state.thread_id, instance) ||
          HalC2.Mcp.agent_access(state.thread_id),
      runtime: %{
        harness: HalC2.Acp.label(instance),
        model: Map.get(turn, :model),
        effort: nil
      }
    }
  end

  # The thread no longer holds an agent session (`HalC2.Acp.Antigravity.sessions/1`).
  defp released(state) do
    Registry.update_value(@registry, state.thread_id, fn _ -> nil end)
    release_temp(state)
    # The session's MCP-over-ACP connections and terminals end with it, not at the next
    # launch.
    state = state |> ClientAccess.stop() |> close_mcp_bridge()
    %{state | temp_dir: nil}
  end

  defp release_temp(%{temp_dir: dir}) when is_binary(dir),
    do: HalC2.Acp.Antigravity.SessionFiles.release(dir)

  defp release_temp(_state), do: :ok

  # --- Grok's own requests --------------------------------------------------------

  defp xai_params(%{"params" => %{} = params}), do: params
  defp xai_params(params), do: params || %{}

  # Keyed by question text, as Grok keys its answers; a question with no choices
  # gets an OK.
  defp xai_questions(params) do
    for question <- params["questions"] || [], is_binary(question["question"]) do
      %{
        "id" => question["id"] || question["question"],
        "header" => "Question",
        "question" => question["question"],
        "multiSelect" => question["multiSelect"] == true,
        "options" =>
          case question["options"] || [] do
            [] ->
              [%{"label" => "OK", "description" => "Continue"}]

            options ->
              for option <- options,
                  do: %{
                    "label" => option["label"],
                    "description" => option["description"] || option["label"]
                  }
          end
      }
    end
  end

  defp xai_refusal(params, reason),
    do: xai_answers(params, Map.new(params["questions"] || [], &{&1["question"], reason}))

  # The labels chosen for each question, by question text, in the order Grok asked;
  # free text is "Other" with the text as a note. The chosen option's preview goes
  # back too, for a question that takes a single answer.
  defp xai_answers(params, answers) do
    answered =
      for question <- params["questions"] || [],
          values =
            answer_values(
              answers[question["id"] || question["question"]] || answers[question["question"]]
            ),
          values != [] do
        options = Map.new(question["options"] || [], &{&1["label"], &1})
        {chosen, notes} = Enum.split_with(values, &Map.has_key?(options, &1))

        preview =
          if question["multiSelect"] != true,
            do:
              Enum.find_value(chosen, fn label ->
                case String.trim(options[label]["preview"] || "") do
                  "" -> nil
                  text -> text
                end
              end)

        annotation =
          %{}
          |> then(&if(preview, do: Map.put(&1, "preview", preview), else: &1))
          |> then(&if(notes != [], do: Map.put(&1, "notes", Enum.join(notes, "\n")), else: &1))

        {question["question"], if(chosen == [], do: ["Other"], else: chosen), annotation}
      end

    annotations =
      for {text, _chosen, annotation} <- answered, annotation != %{}, do: {text, annotation}

    %{
      "outcome" => "accepted",
      "answers" => HalC2.Acp.Ordered.new(for {text, chosen, _} <- answered, do: {text, chosen})
    }
    |> then(
      &if(annotations == [],
        do: &1,
        else: Map.put(&1, "annotations", HalC2.Acp.Ordered.new(annotations))
      )
    )
  end

  defp answer_values(values) when is_list(values),
    do: for(value <- values, is_binary(value), value = String.trim(value), value != "", do: value)

  defp answer_values(value) when is_binary(value), do: answer_values([value])
  defp answer_values(_value), do: []

  defp format(reason) when is_binary(reason), do: reason
  defp format(%{"message" => message}), do: message
  defp format(reason), do: ProviderEnding.words(reason)
end
