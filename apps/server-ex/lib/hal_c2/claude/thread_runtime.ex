defmodule HalC2.Claude.ThreadRuntime do
  @moduledoc """
  Runs one thread's Claude turns through the `claude` CLI (`HalC2.Claude.Session`) and
  writes them into the thread's log.

  One CLI process serves every turn of the thread: each message is another user
  message on its stream-json input. If the process has gone, or the turn is on
  another model or other model options, the next turn starts a new one with
  `--resume` on the recorded session id. Text and thinking stream from partial
  messages and are written as appends; tool calls become command, file-change,
  web-search, or generic tool items, finished by their tool results.

  Work Claude runs in the background outlives the turn that started it: a subagent
  (the `Agent` tool) is a provider-native subagent (`NativeSubagent`), and a
  background Bash call's command item stays running after its tool result, which
  only acknowledges the launch. Both end on the task's `task_notification`, and with
  the turn when it is interrupted or fails, or with the process. While they run, the
  thread lists them as background work (`HalC2.Projection.BackgroundWork`), which
  keeps the idle reaper from stopping the process.

  When background work ends between the MC's turns, Claude answers its notification
  with a turn of its own (a "wake"). Its messages wait for a run of their own, which
  the runtime asks the thread for (`wake/2`); that run replays them and follows the
  rest to Claude's `result`.
  """

  use GenServer, restart: :temporary

  require Logger

  import HalC2.Orchestration.TurnWriter

  alias HalC2.Claude.{AgentFiles, Budget, ConversationLoad, FilePatch}
  alias HalC2.Claude.LiveSettings
  alias HalC2.Claude.Provider
  alias HalC2.Subprocess.Durable
  alias HalC2.Claude.Session
  alias HalC2.Claude.{SubagentTranscript, TaskOutput, WorkflowMembers}
  alias HalC2.Claude.TurnUsage
  alias HalC2.Orchestration

  alias HalC2.Orchestration.{
    AppliedModel,
    Compact,
    ContinuationRetry,
    Entities,
    Handoff,
    NativeSubagent,
    ToolImages,
    UnreadSteers,
    UserFacingErrors
  }

  alias HalC2.Projection.BackgroundWork
  alias HalC2.ProviderEnding
  alias HalC2.StreamState

  @state_version 17
  @no_owner "Claude subagent has no live owning query with task stopping support."

  # Claude 5's task tools (`task_tools/2`).
  @task_tools ["TaskCreate", "TaskUpdate", "TaskList"]

  # How to sign in, naming where when this instance runs under its own config
  # directory: the login has to land in the directory Claude will be pointed at.
  defp signed_out_message(turn) do
    where =
      case HalC2.Claude.Provider.home_path(Entities.instance(turn.ids)) do
        nil ->
          ""

        home ->
          " from #{JSON.encode!(Map.get(turn, :cwd) || "")}, with CLAUDE_CONFIG_DIR " <>
            "set to #{JSON.encode!(HalC2.Claude.Provider.expand_home(home))}"
      end

    "Claude could not authenticate. For subscription login, run `claude auth login` " <>
      "on this environment's machine#{where}, then start a new thread. For API-key " <>
      "authentication, check this instance's configured credentials."
  end

  # runtimeMode -> the CLI's permission mode; prompts it raises become approval
  # requests the user answers in the client. In auto, Claude Code's classifier
  # decides what it would otherwise ask.
  @permission_modes %{
    "full-access" => "bypassPermissions",
    "auto-accept-edits" => "acceptEdits",
    "auto" => "auto",
    "approval-required" => "default"
  }

  @file_tools ~w(Edit Write MultiEdit NotebookEdit)
  @web_tools ~w(WebSearch WebFetch)
  # Claude's subagent tool; "Task" before Claude Code 2.1.
  @agent_tools ~w(Agent Task)
  # HAL-C2's `send_to_user`, as Claude names it (`HalC2.Mcp.Tools`).
  @send_to_user ~w(mcp__hal-c2__send_to_user mcp__hal_c2__send_to_user)
  # What an MCP tool's elicitation card offers (`ask_elicitation/4`).
  @elicitation_decisions ~w(accept acceptForSession decline cancel)
  # The turn item types of `tool_kind/2`'s kinds.
  @item_types %{
    command: "command_execution",
    file: "file_change",
    web: "web_search",
    tool: "dynamic_tool"
  }
  # The messages a subagent sends under its tool call (`parent_tool_use_id`).
  @sidechain ~w(assistant user stream_event)
  # Upstream's `WORKFLOW_MEMBER_TRANSCRIPT_FLUSH_MS`.
  @transcript_flush_ms 500
  @task_status %{"completed" => "completed", "failed" => "failed", "stopped" => "cancelled"}

  # Why Claude ended a turn, in the user's words, by the `terminal_reason` its
  # `result` carries. A known reason fails even a result Claude calls a success.
  @terminal_errors %{
    "api_error" => "Claude gave up after repeated API errors.",
    "malformed_tool_use_exhausted" => "Claude gave up after repeated malformed tool calls.",
    "budget_exhausted" => "Claude stopped: the turn's token budget was exhausted.",
    "structured_output_retry_exhausted" =>
      "Claude could not produce the requested structured output.",
    "tool_deferred_unavailable" =>
      "Claude could not resume a deferred tool call: the tool is no longer available.",
    "turn_setup_failed" => "Claude could not start the turn.",
    "blocking_limit" =>
      "Claude's context window is full. Run /compact or start a new thread to continue.",
    "rapid_refill_breaker" =>
      "Claude stopped: the context refilled too quickly after compaction.",
    "prompt_too_long" => "Claude stopped: the prompt exceeds the model's context window.",
    "image_error" => "Claude stopped: an image in the conversation could not be processed.",
    "model_error" => "Claude stopped: the model returned an error."
  }

  # The windows a usage-limit pause names, by Claude's `rateLimitType`.
  @limit_labels %{
    "five_hour" => "5-hour",
    "seven_day" => "7-day",
    "seven_day_opus" => "7-day Opus",
    "seven_day_sonnet" => "7-day Sonnet",
    "seven_day_overage_included" => "7-day model",
    "overage" => "overage"
  }

  # The subagent tool, taken from the CLI for a session kept to HAL-C2's workers
  # (`HalC2.Mcp.workers_only?/1`, read once into the launch's `:workers_only`). Part of
  # the launch, so a change restarts the CLI when the next turn starts.
  # So are the tools plugins turned off for the conversation (`HalC2.Orchestration.RunShape`),
  # the same on every turn of it.
  defp disallowed_tools(workers_only, turn) do
    workers = if workers_only, do: @agent_tools, else: []
    Enum.uniq(workers ++ Map.get(turn, :denied_tools, []))
  end

  # A sandboxed review's agent gets the report broker, never HAL-C2's MCP server, and
  # has no HAL-C2 workers to hand work to, so it keeps its own subagent tool.
  defp mcp(_state, %{sandbox: true} = turn), do: HalC2.OpenShell.Review.mcp(turn)
  defp mcp(state, turn), do: HalC2.Mcp.for_agent(state.thread_id, Entities.instance(turn.ids))

  # The user's own MCP connectors (`HalC2.Mcp.Connectors`), read at launch like
  # HAL-C2's server: an edit restarts the CLI with the next turn. A sandboxed
  # review's agent gets none. The launch keeps only their fingerprint, since this
  # state is snapshotted to disk; the CLI is handed the values as it starts.
  # Claude reads a trusted project's `.mcp.json` itself (`--strict-mcp-config` keeps
  # it out of an untrusted one), so HAL-C2 does not hand those servers over again.
  defp mcp_connectors(_state, %{sandbox: true}), do: []

  defp mcp_connectors(state, _turn),
    do: HalC2.Mcp.Connectors.for_thread(state.thread_id, project: false)

  defp workers_only?(%{sandbox: true}, _mcp), do: false
  defp workers_only?(_turn, mcp), do: HalC2.Mcp.workers_only?(mcp)

  def driver, do: "claudeAgent"

  @spec start_turn(String.t(), map) :: :ok | :provider_updating
  def start_turn(thread_id, turn),
    do: thread_id |> ensure() |> GenServer.call({:start_turn, turn}, 60_000)

  @spec interrupt(String.t(), String.t() | nil) :: :ok | :held | {:error, String.t()}
  def interrupt(thread_id, run_id) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> HalC2.RuntimeStop.call(pid, {:interrupt, run_id}, 15_000)
      [] -> {:error, "no active Claude turn in this thread"}
    end
  end

  @doc """
  Adds a message (`%{text, attachments}`) to the running turn of `run_id`; Claude takes it at once.
  `:held` when the runtime did not answer in time and may still take it. Non-timeout
  exits propagate and must be treated as a refusal; see `HalC2.RuntimeSteer`.
  """
  @spec steer(String.t(), String.t(), map) :: :ok | :held | {:error, String.t()}
  def steer(thread_id, run_id, message) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> steer_call(pid, run_id, message)
      [] -> {:error, "no running turn"}
    end
  end

  # The handler only notifies the session, so the explicit budget waits on mailbox
  # backlog alone; `HalC2.RuntimeSteer` owns which timeout means held.
  defp steer_call(pid, run_id, message) do
    timeout = Application.get_env(:hal_c2, :claude_steer_timeout_ms, 30_000)
    HalC2.RuntimeSteer.call(pid, run_id, message, timeout)
  end

  @doc """
  Whether `tool_use_id` (an MCP call's `_meta["claudecode/toolUseId"]`) is a tool call
  of one of the thread's running subagents rather than of Claude itself. A call the
  runtime has not seen yet counts as Claude's own.
  """
  @spec subagent_tool?(String.t(), String.t()) :: boolean
  def subagent_tool?(thread_id, tool_use_id) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> GenServer.call(pid, {:subagent_tool?, tool_use_id}, 15_000)
      [] -> false
    end
  catch
    # A runtime that stopped has no subagents running.
    :exit, _ -> false
  end

  @doc false
  @spec mcp_origin_run_id(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:candidates, [String.t()]} | :none
  def mcp_origin_run_id(thread_id, tool_use_id) do
    if Process.whereis(HalC2.Claude.Registry) do
      case Registry.lookup(HalC2.Claude.Registry, thread_id) do
        [{pid, _}] -> GenServer.call(pid, {:mcp_origin_run_id, tool_use_id}, 15_000)
        [] -> :none
      end
    else
      :none
    end
  catch
    :exit, _ -> :none
  end

  @doc "The thread's live `Session`, or nil. Never starts one."
  def session(thread_id) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] ->
        Orchestration.session_call(fn -> GenServer.call(pid, :session, 5_000) end, nil)

      [] ->
        nil
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  Marks (`awaited`) or clears the mark on background work Claude runs, named by the
  task ids Claude showed it (or its tool use ids): work it waits on holds the thread
  Working until it ends (`HalC2.Projection.BackgroundWork`). Answers the ids that
  name running background work; the others change nothing.
  """
  @spec await_background(String.t(), [String.t()], boolean) :: {:ok, [String.t()]}
  def await_background(thread_id, task_ids, awaited) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> GenServer.call(pid, {:await_background, task_ids, awaited}, 15_000)
      [] -> {:ok, []}
    end
  catch
    # A runtime that stopped runs no background work.
    :exit, _ -> {:ok, []}
  end

  @doc """
  Asks Claude to stop the thread's subagent `id`, a workflow with all its agents, and
  nothing else: what runs beside it goes on. `:ok` once Claude said how it ended, which
  is how it reads, finished when Claude had finished it. One Claude does not say ended
  within `:claude_stop_outcome_ms` is left as it was.
  """
  @spec stop_subagent(String.t(), String.t()) :: :ok | {:error, String.t()}
  def stop_subagent(thread_id, id) do
    # A task of its own, for the stream's messages it waits on.
    fn -> ask_stop(thread_id, id) end |> Task.async() |> Task.await(:infinity)
  end

  defp ask_stop(thread_id, id) do
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    with [{pid, _}] <- Registry.lookup(HalC2.Claude.Registry, thread_id),
         {:ok, session, task_id} <- GenServer.call(pid, {:stop_subagent, id}, 15_000) do
      try do
        with {:ok, _} <- Session.control(session, "stop_task", %{"task_id" => task_id}, 15_000),
             wait = Application.get_env(:hal_c2, :claude_stop_outcome_ms, 2_000),
             true <- subagent_ended?(thread_id, id, System.monotonic_time(:millisecond) + wait) do
          :ok
        else
          _ -> {:error, "Claude subagent Stop was not confirmed by a native outcome."}
        end
      after
        send(pid, {:stop_answered, task_id})
      end
    else
      :ended -> :ok
      _ -> {:error, @no_owner}
    end
  catch
    # The runtime or its session went, and its work with it.
    :exit, _ -> {:error, @no_owner}
  end

  defp subagent_ended?(thread_id, id, deadline) do
    case HalC2.Streams.get(thread_id, "subagent", id) do
      %{"status" => status} when status in ~w(pending running waiting) ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> subagent_ended?(thread_id, id, deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> false
        end

      _ ->
        true
    end
  end

  @doc """
  Answers a prompt: a permission's `%{"decision" => ProviderApprovalDecision}`,
  AskUserQuestion's `%{"answers" => answers}`, or `%{"dismissed" => true}`.
  """
  @spec respond(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def respond(thread_id, request_id, response) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> HalC2.RuntimeRespond.call(pid, request_id, response)
      [] -> {:error, "no pending request"}
    end
  end

  @doc """
  The thread's access changed. A running turn's session takes Claude's permission mode
  for it at once, and when that is bypassing permissions the tool approvals Claude
  asked only for its old mode are allowed. Sent without waiting: the thread record already holds the change,
  and a busy Claude must not hold up the user's switch. Between turns the next turn
  takes the mode as it starts (`ensure_session/2`).
  """
  @spec set_runtime_mode(String.t(), String.t()) :: :ok
  def set_runtime_mode(thread_id, mode) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> send(pid, {:runtime_mode, mode})
      [] -> :ok
    end

    :ok
  end

  @doc """
  The queue cancelled the run of `message_id` before it started. When that message is
  the wake the runtime holds, its messages go back as a refused delivery's do: no run
  will tell Claude, and a later wake must not join them (Upstream #30114).
  """
  @spec queued_run_cancelled(String.t(), String.t()) :: :ok
  def queued_run_cancelled(thread_id, message_id) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> send(pid, {:wake_refused, message_id})
      [] -> :ok
    end

    :ok
  end

  @doc """
  The thread's model selection changed. A running turn's session takes the model,
  effort and fast mode at once (`HalC2.Claude.LiveSettings`), so the turn goes on with
  them; a change that needs a new session waits for the next turn, which starts with
  it. Sent without waiting, as `set_runtime_mode/2` is.
  """
  @spec apply_selection(String.t(), map) :: :ok
  def apply_selection(thread_id, selection) do
    case Registry.lookup(HalC2.Claude.Registry, thread_id) do
      [{pid, _}] -> send(pid, {:selection, selection})
      [] -> :ok
    end

    :ok
  end

  @doc """
  Rewinds the conversation: drops the live session, so the next turn resumes the
  recorded session at the new head (`nativeConversationHeadRef`), or starts a new
  one when the rollback goes back to the thread's start. The head's own session
  (`head_thread`), which the thread left if it went on in another since (a native
  `/clear`, a fresh start), is the one resumed; a turn that did not record its
  session leaves the thread's (#3396).
  """
  @spec rollback(String.t(), map) :: {:ok, map} | {:error, String.t()}
  def rollback(thread_id, %{head: head} = plan) do
    reply =
      case Registry.lookup(HalC2.Claude.Registry, thread_id) do
        # One that stops as it is asked is as gone as one not found.
        [{pid, _}] ->
          HalC2.Orchestration.session_call(fn -> GenServer.call(pid, :rollback, 30_000) end, :ok)

        [] ->
          :ok
      end

    with :ok <- reply do
      {:ok, rewound(head, plan[:head_thread])}
    end
  end

  defp rewound(nil, _session), do: %{"nativeThreadRef" => nil, "nativeConversationHeadRef" => nil}

  defp rewound(head, nil),
    do: %{"nativeConversationHeadRef" => Entities.provider_ref(head, "claudeAgent")}

  defp rewound(head, session),
    do:
      Map.put(
        rewound(head, nil),
        "nativeThreadRef",
        Entities.provider_ref(session, "claudeAgent")
      )

  # A deleted thread gets no runtime, not even one asked for just before the delete
  # (#612): whatever asked for it gets `:noproc` (`ensure/1`).
  def start_link(thread_id) do
    if Orchestration.thread_deleted?(thread_id), do: :ignore, else: start_runtime(thread_id)
  end

  defp start_runtime(thread_id),
    do:
      GenServer.start_link(__MODULE__, thread_id,
        name: {:via, Registry, {HalC2.Claude.Registry, thread_id}},
        # A turn's large provider messages would otherwise sit on the heap of a
        # runtime idle between turns, which never GCs on its own.
        hibernate_after: 15_000
      )

  defp ensure(thread_id) do
    # Under its provider plugin, so a crash there stays with this provider.
    case DynamicSupervisor.start_child(
           HalC2.Plugins.sessions("claudeAgent"),
           {__MODULE__, thread_id}
         ) do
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

    {:ok,
     %{
       v: @state_version,
       thread_id: thread_id,
       session: nil,
       session_id: nil,
       turn: nil,
       items: %{},
       buffer: %{},
       flush_timer: nil,
       # Streamed content blocks of the message in flight: index -> native item key.
       blocks: %{},
       message_id: nil,
       # The complete message in flight and how many of its blocks arrived (`placed/3`).
       placed: nil,
       interrupted: false,
       # Open prompts: request id -> `{:permission, control id, tool, suggested rules}`
       # (`:once` for rules when Claude forbids remembering the answer) or
       # `{:question, control id, input}`.
       requests: %{},
       # The MCP servers allowed for the session (`grant_elicitations/2`).
       elicit_grants: nil,
       # The open tool approvals Claude asked only because of its permission mode,
       # which a switch to Full access approves (`allow_mode_asks/1`).
       mode_asks: MapSet.new(),
       # A switch to Full access Claude took, until the marker it sent itself arrives
       # (`{:mode_switched, ref}`): an ask for its mode before then was written before
       # Claude read the switch.
       switching: nil,
       # The session's permission mode, switched before a turn that needs another.
       permission_mode: nil,
       # How the session's CLI was started (`Provider.launch/3`); a turn on another model
       # or other model options restarts it.
       launch: nil,
       # A steer ends the turn's current part with an "aborted" result; that one
       # result is not the end of the turn.
       steered: 0,
       # Subagents and background commands still running, by tool use id:
       # `%{sub: NativeSubagent handle | nil, item: command item | nil, background: bool}`.
       work: %{},
       # Claude's task ids -> the tool use id of their work, or nil for a task that is
       # not work (ambient, a foreground command) or has ended.
       tasks: %{},
       # Task ids that already ended, so late progress cannot reopen them.
       finished_tasks: MapSet.new(),
       # The ids of the tasks a user's stop is out for (`stop_subagent/2`), each `true`.
       stopping: %{},
       # The workflows Claude runs, by tool call, and those that ended with a member whose
       # thread does not show its end yet (`put_workflows/2`), each a `WorkflowMembers`.
       workflows: %{},
       # The uuids of the task starts handled: Claude sending one again starts nothing.
       started_frames: MapSet.new(),
       # The notices of awaited commands that ended between turns, newest first, held
       # until Claude answers them (`hold_notice?/2`).
       notices: [],
       # What Claude says of itself (`activity/2`): `%{running: bool, notice_due: bool}`,
       # `notice_due` while a notice waits for a turn of its own. Nil for a CLI that
       # has not said.
       activity: nil,
       # Originating run ids of background tasks that finished between turns, FIFO, so
       # the follow-up wake inherits the task's origin even after an ordinary turn ran.
       wake_origins: [],
       # The latest turn's ids, which work Claude starts between turns joins.
       last_ids: nil,
       # The run the latest turn ran as, also one that failed to start: the run a
       # client names to stop the work left running between turns.
       last_run: nil,
       # The instance the latest turn's quota is published under, resolved
       # against settings once when the turn starts (or its ids are recovered).
       usage_instance: nil,
       # A turn Claude runs by itself (`wake/2`) that no run follows yet:
       # `%{open: bool, buffer: [message] | nil, message_id: id}`, `open` until its
       # `result`, `buffer` its messages newest first, nil once the thread refused it a
       # run, `message_id` its delivery's (`deliver_wake/2`); `refused: true` when that
       # refusal came while a turn ran, to be handled when the turn ends.
       wake: nil,
       # Why the thread was last told Full access asks (`announce_bypass/2`), if it was.
       bypass_notice: nil,
       # The goal Claude works on (`goal/2`), as the provider thread shows it, and whether
       # Claude worked on it in the running turn.
       goal: nil,
       goal_checked: false,
       # Claude's task tools' list (`task_tools/2`): `{list id, [{task id, step}]}`, the
       # list id nil once Claude's own copy turned out unreadable; nil before any change
       # of this runtime's. And the task tool calls still to report back, by tool use id.
       task_list: nil,
       task_calls: %{},
       # The title the session was last given (`name_session/1`), and the one Claude says
       # it has, until the `/rename` that set it is confirmed (`renamed/2`).
       title: nil,
       session_title: nil,
       # The wakeup Claude scheduled for itself (`wakeup/2`): `%{at: ms, firing: nil | :early | :due}`.
       wakeup: nil,
       # What a sandboxed review's CLI spent (#1412), a `Budget`; nil outside a sandbox.
       sandbox_spent: nil
     }}
  end

  # A program an earlier MC left running: this runtime goes on from its checkpoint.
  @impl true
  def handle_call({:adopt, %{dir: dir, snapshot: snapshot}}, _from, state) do
    Process.flag(:trap_exit, true)

    with {:ok, session} <-
           Session.start_link(
             adopt: %{dir: dir, offset: snapshot.offset, channel: snapshot.channel},
             handler: self(),
             log: snapshot.state.thread_id
           ),
         :ok <- answering(session),
         {:ok, restored} <- code_change(nil, snapshot.state, nil) do
      # A stop that was out when the MC went keeps its deadline.
      if restored.turn != nil and restored.interrupted do
        settle = Application.get_env(:hal_c2, :claude_interrupt_timeout_ms, 10_000)
        Process.send_after(self(), {:settle_interrupt, restored.turn.ids.run}, settle)
      end

      # So does a hold on notices Claude has not answered yet.
      hold_notices(restored.notices)

      # And a wake waiting for its run, whose delivery went with the old MC (#3108).
      owned_wake(restored)

      # What followed its commands' output went with the old MC too.
      state =
        restored |> Map.delete(:outputs) |> Durable.restored(:session, session, snapshot)

      {:reply, :ok, state |> forget_stops() |> refollow_members() |> resend_stop()}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The run of a wake: nothing is sent to Claude. What it said so far is replayed into
  # the run, which then follows it to its `result`.
  @impl true
  def handle_call({:start_turn, %{wake: true} = turn}, _from, state) do
    ids = Map.put(turn.ids, :provider_turn, "provider-turn:claudeAgent:#{turn.ids.run}")

    launch =
      state.launch ||
        Provider.launch(turn.model, Map.get(turn, :options, %{}), Entities.instance(ids))

    turn =
      turn
      |> Map.put(:ids, ids)
      |> Map.put(:launch, launch)
      |> Map.put(:own_compaction, own_compaction(launch, Map.put(turn, :ids, ids)))
      |> Map.put(:spent, TurnUsage.new())

    wake = state.wake || %{open: false, buffer: nil}
    buffer = Enum.reverse(wake.buffer || [])
    last_ids = state.last_ids

    state = %{
      state
      | turn: turn,
        items: %{},
        blocks: %{},
        interrupted: false,
        last_ids: ids,
        last_run: ids.run,
        usage_instance: resolved_instance(Entities.instance(ids)),
        wake: nil
    }

    case started(state) do
      :ok -> {:reply, :ok, replay_wake(state, wake, buffer)}
      # The run ended before it started: Claude stops the turn it began, and its
      # messages go on as between turns.
      :ended -> {:reply, :ok, drop_wake(state, wake, buffer, last_ids)}
    end
  end

  def handle_call({:start_turn, turn}, from, state) do
    turn = HalC2.OpenShell.Review.in_sandbox(turn)
    ids = Map.put(turn.ids, :provider_turn, "provider-turn:claudeAgent:#{turn.ids.run}")
    # The CLI also takes its MCP server at launch: a credential renewed since (the old
    # one lapsed, or the project's agent access changed) needs a new process to reach it.
    # So does another instance of Claude, which runs with its own variables and home,
    # and a change of the project's trust, which sets the setting sources it loads.
    launch =
      turn.model
      |> Provider.launch(Map.get(turn, :options, %{}), Entities.instance(ids))
      |> auto_compact(Entities.instance(ids))
      |> with_launch_args(turn, Entities.instance(ids))
      |> Map.put(:mcp, mcp(state, turn))
      |> Map.put(:mcp_connectors, HalC2.Mcp.Connectors.fingerprint(mcp_connectors(state, turn)))
      |> then(&Map.put(&1, :workers_only, workers_only?(turn, &1.mcp)))
      |> then(&Map.put(&1, :disallowed_tools, disallowed_tools(&1.workers_only, turn)))
      |> Map.put(:instance, Entities.instance(ids))
      |> Map.put(:trusted, trust(state, turn))

    # Where the turn resumes the conversation, until Claude writes (`kept_head/3`).
    turn =
      turn
      |> Map.put(:ids, ids)
      |> Map.put(:launch, launch)
      |> Map.put(:own_compaction, own_compaction(launch, turn))
      |> Map.put(:resumed_at, Map.get(turn, :head))
      |> bypass_policy()

    # A turn that needs a new process while an update replaces Claude Code is not taken;
    # the caller waits and sends it again (`HalC2.ProviderUpdates.running?/1`).
    if HalC2.ProviderUpdates.running?(driver()) and not keeps_session?(state, turn),
      do: {:reply, :provider_updating, state},
      else: handle_call({:take_turn, turn}, from, state)
  end

  def handle_call({:take_turn, %{ids: ids} = turn}, _from, state) do
    turn = Map.put(turn, :spent, TurnUsage.new())
    # The user's run holds the thread working now.
    state = release_notices(state)
    last_ids = state.last_ids

    state = %{
      state
      | turn: turn,
        items: %{},
        blocks: %{},
        interrupted: false,
        last_ids: ids,
        last_run: ids.run,
        usage_instance: resolved_instance(Entities.instance(ids)),
        # A runtime started since the goal was set knows it from the provider thread.
        goal: state.goal || provider_goal(state, ids)
    }

    session = state.session

    # A model the installed CLI is too old for is refused here, naming the version,
    # as are launch arguments that cannot be read.
    opened =
      cond do
        # A fork point Claude cannot honour (`HalC2.Orchestration.Handoff.fork_boundary/3`).
        message = get_in(turn, [:fork, :error]) ->
          {:error, {:refused, message}}

        message = turn.launch[:launch_error] ->
          {:error, {:refused, message}}

        message = too_old(turn, Entities.instance(ids)) ->
          {:error, {:refused, message}}

        message = background_change(state, turn) ->
          {:error, {:refused, message}}

        message = resume_refusal(state, turn) ->
          {:error, {:refused, message}}

        # Claude takes up a stopped turn only as its process starts (`session_env/1`).
        state.session != nil and Handoff.bare_resume?(turn) ->
          state |> end_session() |> open_session(turn)

        true ->
          open_session(state, turn)
      end

    case opened do
      {:error, {:refused, message}} ->
        unsent(state, turn)
        finish(ContinuationRetry.refused(state), "failed", message)
        {:reply, :ok, %{state | turn: nil, last_ids: last_ids}}

      # The session kept, with what it now knows of its launch (`retune/2`).
      {:error, {:refused, message, kept}} ->
        unsent(kept, turn)
        finish(ContinuationRetry.refused(kept), "failed", message)
        {:reply, :ok, %{kept | turn: nil, last_ids: last_ids}}

      {:ok, state, turn} ->
        # A session Claude could not resume starts afresh with the whole thread, in a
        # conversation that holds no message of the old one: a turn stopped before
        # Claude writes leaves it to be resumed whole (`kept_head/3`).
        fresh? = Map.get(state, :fresh_start, false)

        turn =
          if fresh?,
            do: turn |> new_conversation() |> Map.delete(:resumed_at),
            else: turn

        {state, turn} = HalC2.Orchestration.Handoff.fresh_start(state, turn)

        # A resume says nothing new: Claude goes on with the stopped turn.
        {content, turn} =
          if Handoff.bare_resume?(turn),
            do: {[], loaded(turn, state.thread_id)},
            else: claude_content(turn, :prompt, loaded(turn, state.thread_id))

        state = %{state | turn: turn}

        # Claude's goal (`goal/2`) lived in the conversation it could not resume, and the
        # new one has none: shown as still active, any turn's end would read as meeting it.
        state = if fresh?, do: %{put_goal(state, nil) | goal_checked: false}, else: state

        # A run that ended while the session opened never reaches Claude.
        case started(state) do
          :ok ->
            {state, opts} = take_wake(state, session)
            # Fresh for every prompt: Claude finishes one whose uuid its transcript
            # already holds without running a turn for it (Upstream #16897).
            uuid = HalC2.Environment.uuid4()
            state = announce_bypass(state, turn)
            state = put_in(state.turn[:prompt], %{uuid: uuid, started: false})
            state = Map.put(state, :wake_origins, [])
            Session.send_message(state.session, content, [uuid: uuid] ++ opts)
            {:reply, :ok, state}

          :ended ->
            unsent(state, turn)
            {:reply, :ok, %{state | turn: nil, last_ids: last_ids}}
        end

      {:error, reason} ->
        Logger.warning(
          "claude #{state.thread_id}: the turn failed to start: #{ProviderEnding.summary(reason)}"
        )

        unsent(state, turn)
        finish(state, "failed", start_refused(reason))
        {:reply, :ok, %{state | turn: nil, last_ids: last_ids}}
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
  #
  # A runtime holding a wake whose run is queued (`wake/2`) leaves only its session:
  # stopped, the wake's messages would be gone before its run replays them. The next
  # turn opens a new session (`:kept`, a new conversation's `leave_conversation`), and
  # the wake's run replays what Claude said, cut short as at the session's exit: work
  # the wake started went with the session (`cut`).
  def handle_call(:release, _from, %{turn: nil, wake: %{buffer: [_ | _]} = wake} = state) do
    state = end_work(state, "interrupted")
    if state.session, do: GenServer.stop(state.session)

    {:reply, :kept,
     %{
       state
       | session: nil,
         session_id: nil,
         permission_mode: nil,
         wake: Map.merge(wake, %{open: false, cut: "interrupted"})
     }}
  end

  def handle_call(:release, _from, %{turn: nil} = state) do
    Registry.unregister(HalC2.Claude.Registry, state.thread_id)
    {:stop, {:shutdown, :released}, :ok, state}
  end

  def handle_call(:release, _from, state), do: {:reply, :busy, state}

  # Pinned to a run, the interrupt stops only that run's turn: a different
  # turn that began since the caller read the run is not the caller's to stop.
  def handle_call({:interrupt, run_id}, _from, %{turn: %{ids: %{run: other}}} = state)
      when is_binary(run_id) and run_id != other,
      do: {:reply, {:error, "no running turn"}, state}

  # Between turns a stop naming a run that started before the latest turn's (a
  # restart that read it as active) leaves the work that later run left, nor its session
  # (#474); one naming that run or a later one, on another provider, ends it.
  def handle_call({:interrupt, run_id}, from, %{turn: nil, last_run: last} = state)
      when is_binary(run_id) and is_binary(last) and run_id != last do
    if HalC2.Orchestration.earlier_run?(state.thread_id, run_id, last),
      do: {:reply, {:error, "no running turn"}, state},
      else: handle_call(:interrupt, from, state)
  end

  def handle_call({:interrupt, _run_id}, from, state), do: handle_call(:interrupt, from, state)

  # The task to have Claude stop for `stop_subagent/2`, whose end is then taken as soon as
  # Claude says it (`stopping?/2`). One whose end already waits for a turn ends now.
  def handle_call({:stop_subagent, id}, _from, state) do
    tool =
      Enum.find_value(state.work, fn {tool, work} -> match?(%{sub: %{id: ^id}}, work) && tool end)

    task_id = tool && Enum.find_value(state.tasks, fn {task, of} -> of == tool && task end)

    cond do
      task_id == nil or state.session == nil ->
        {:reply, {:error, :unknown}, state}

      Enum.any?(state.notices, &(&1["task_id"] == task_id)) ->
        {:reply, :ended, release_restarted(state, task_id)}

      true ->
        {:reply, {:ok, state.session, task_id}, mark_stop(state, task_id, true)}
    end
  end

  def handle_call(:interrupt, _from, %{turn: turn, session: session} = state)
      when turn != nil and session != nil do
    {:reply, :ok, interrupt_now(state)}
  end

  # Between turns, stopping the thread stops the work it left running in the background,
  # with the process that runs it; the next turn resumes the conversation. A subagent ends
  # cancelled, as Claude reports a task it stopped; a command ends interrupted.
  def handle_call(:interrupt, _from, %{turn: nil, session: session} = state)
      when session != nil and (state.work != %{} or state.wakeup != nil) do
    ended =
      state
      |> end_each(&match?(%{sub: %{}}, &1), "cancelled", cut_off: true)
      |> end_work("interrupted")

    Orchestration.Delegation.work_ended(state.thread_id)
    GenServer.stop(session)
    {:reply, :ok, %{ended | session: nil, permission_mode: nil}}
  end

  def handle_call(:interrupt, _from, state), do: {:reply, {:error, "no running turn"}, state}

  # The message reads like the turn's own: its effort prefix, files and images. The
  # user's steer goes in at once (`now`), cutting short the part it lands in: `steered`
  # counts the parts still to be cut, whose results it swallows. Another agent's or the
  # MC's waits for the next tool boundary (`next`) and cuts nothing: the tools Claude has
  # pending keep running (Upstream #15892). One the turn ends before reaching runs as
  # Claude's own turn after it, which the thread takes as a wake.
  def handle_call({:steer, run_id, message}, _from, %{turn: %{ids: %{run: run_id}}} = state)
      when state.session != nil do
    # A steer sent on another model or effort is answered with it (Upstream #34564).
    selection = Map.get(message, :selection)

    state =
      case take_selection(state, selection) do
        {:taken, state} ->
          commit(state, &Orchestration.selection_steered(&1, run_id, message[:id], selection))
          state

        {:left, state} ->
          state
      end

    # Its uuid is one the turn's result may name (`other_turn?/2`).
    uuid = HalC2.Environment.uuid4()
    message = Map.put(message, :launch, state.turn.launch)
    {content, turn} = claude_content(message, uuid, loaded_so_far(state, message[:id]))
    state = record_load(%{state | turn: turn})
    urgent = Map.get(message, :priority, :now) != :next
    priority = if urgent, do: "now", else: "next"
    state = if urgent, do: background_subagents(state), else: state
    Session.send_message(state.session, content, priority: priority, uuid: uuid)

    state =
      if state.turn[:prompt],
        do:
          update_in(
            state.turn.prompt,
            &Map.update(&1, :steers, [uuid], fn ids -> [uuid | ids] end)
          ),
        else: state

    # Unheard until Claude says it took the steer in (`steer_heard/2`).
    steer = {uuid, Map.get(message, :text, "")}

    state =
      update_in(state.turn, &Map.update(&1, :unheard_steers, [steer], fn s -> [steer | s] end))

    # The compaction Claude is at gives way to the user's steer, and ends stopped
    # whenever Claude reports it, also after the part the steer cut short. One that
    # waits for the next tool boundary cuts it once Claude takes it in (`command_lifecycle`).
    state =
      if urgent and state.turn[:compacting],
        do: put_in(state.turn[:compaction_cut], true),
        else: state

    {:reply, :ok, if(urgent, do: Map.update!(state, :steered, &(&1 + 1)), else: state)}
  end

  def handle_call(:rollback, _from, %{turn: nil} = state) do
    state = end_work(state, "interrupted")
    if state.session, do: GenServer.stop(state.session)
    {:reply, :ok, %{state | session: nil, session_id: nil, permission_mode: nil, wake: nil}}
  end

  def handle_call(:rollback, _from, state),
    do: {:reply, {:error, "Interrupt the current turn before rewinding."}, state}

  def handle_call({:steer, _run_id, _message}, _from, state),
    do: {:reply, {:error, "no running turn"}, state}

  def handle_call({:subagent_tool?, tool_use_id}, _from, state) do
    reply =
      Enum.any?(state.work, fn
        {_, %{sub: %{} = sub}} -> is_map_key(Map.get(sub, :tools, %{}), tool_use_id)
        _ -> false
      end) or buffered_subagent_tool?(state.wake, tool_use_id)

    {:reply, reply, state}
  end

  def handle_call({:mcp_origin_run_id, tool_use_id}, _from, state) do
    reply =
      subagent_tool_origin(state, tool_use_id) ||
        case state.turn do
          nil when state.work != %{} ->
            origins =
              state.work
              |> Map.values()
              |> Enum.map(&work_origin/1)
              |> Enum.filter(&is_binary/1)
              |> Enum.uniq()

            if origins == [], do: :none, else: {:candidates, origins}

          _ ->
            :none
        end

    {:reply, reply, state}
  end

  # `hal_c2_background_wait`: the mark lives on the work's item, so it ends with the work.
  def handle_call({:await_background, task_ids, awaited}, _from, state) do
    matched =
      for id <- Enum.uniq(task_ids),
          tool = state.tasks[id] || id,
          match?(%{background: true}, state.work[tool]),
          do: {id, tool}

    items =
      for {_id, tool} <- matched,
          %{id: item_id} <- [state.work[tool].item || state.items[tool]],
          uniq: true,
          do: item_id

    state =
      Enum.reduce(matched, state, fn {_id, tool}, state ->
        put_in(state.work[tool], Map.put(state.work[tool], :awaited, awaited))
      end)

    if items != [] do
      commit(state, fn stream ->
        for item_id <- items do
          # Cleared as false: a patch only sets fields.
          Orchestration.upsert(stream, "turn-item", item_id, fn
            nil -> nil
            item -> Map.put(item, "awaited", awaited)
          end)
        end
      end)
    end

    {:reply, {:ok, Enum.map(matched, &elem(&1, 0))}, state}
  end

  def handle_call(:session, _from, state), do: {:reply, state.session, state}

  def handle_call({:respond, request_id, response}, _from, state) do
    case Map.pop(state.requests, request_id) do
      {nil, _} ->
        {:reply, {:error, "no pending request #{request_id}"}, state}

      # The answers go back as the tool's input, keyed by question text.
      {{:question, control_id, input}, requests} ->
        {answer, status} =
          if response["dismissed"],
            do: {{:deny, response["reason"] || "The user dismissed the question."}, "cancelled"},
            else:
              {{:allow, Map.put(input, "answers", claude_answers(response["answers"]))},
               "resolved"}

        Session.answer_permission(state.session, control_id, answer)
        state = resolve_request(%{state | requests: requests}, request_id, response, status)
        {:reply, :ok, state}

      # A dismissed dialog is cancelled, and Claude does what it does without an answer.
      {{:dialog, control_id, question}, requests} ->
        {answer, status} =
          if response["dismissed"],
            do: {:cancelled, "cancelled"},
            else:
              {{:completed, resume_choice(claude_answers(response["answers"])[question])},
               "resolved"}

        Session.answer_dialog(state.session, control_id, answer)
        state = resolve_request(%{state | requests: requests}, request_id, response, status)
        {:reply, :ok, state}

      # An MCP tool's elicitation: an approval is for this one request, and
      # "acceptForSession" also lets the same server's later requests in this
      # Claude session through without asking (`elicit_grants`). A decision the card
      # does not offer ("acceptAlways") declines.
      {{:elicitation, control_id, params}, requests} ->
        decision =
          cond do
            response["dismissed"] -> "cancel"
            response["decision"] in @elicitation_decisions -> response["decision"]
            true -> "decline"
          end

        answer =
          HalC2.Codex.Elicitation.response(
            params,
            if(decision == "acceptForSession", do: "accept", else: decision)
          )

        Session.answer_elicitation(state.session, control_id, answer)

        state =
          if decision == "acceptForSession",
            do: grant_elicitations(state, params["serverName"]),
            else: state

        state =
          resolve_request(
            %{state | requests: requests},
            request_id,
            decision,
            if(decision == "cancel", do: "cancelled", else: "resolved")
          )

        {:reply, :ok, state}

      {{:permission, control_id, tool, suggestions}, requests} ->
        # Claude forbade remembering this one (`suppress_always_allow_rule`): a session
        # grant the card did not offer declines.
        decision =
          case response["decision"] || "decline" do
            session
            when session in ["acceptForSession", "acceptAlways"] and suggestions == :once ->
              "decline"

            decision ->
              decision
          end

        cancelled? = decision == "cancel" or response["dismissed"] == true
        feedback = if not cancelled? and decision == "decline", do: response["feedback"]

        answer =
          case decision do
            _ when cancelled? ->
              :cancel

            # The user's own words go to whoever asked: the subagent, for a
            # subagent's request.
            _ when is_binary(feedback) ->
              {:deny, "The user declined this and said: " <> feedback}

            "accept" ->
              :allow

            session when session in ["acceptForSession", "acceptAlways"] ->
              {:allow_session, session_rules(tool, suggestions)}

            _ ->
              {:deny, "The user declined."}
          end

        Session.answer_permission(state.session, control_id, answer)

        state =
          resolve_request(
            %{state | requests: requests},
            request_id,
            if(feedback, do: %{"decision" => decision, "feedback" => feedback}, else: decision),
            if(cancelled?, do: "cancelled", else: "resolved")
          )

        # Cancelling an approval stops the turn instead of carrying on without
        # the tool.
        state = if cancelled?, do: interrupt_now(state), else: state
        {:reply, :ok, state}
    end
  end

  # A CLI that takes what the helper passes on and never answers (stopped, or wedged) would
  # hold its turn running for good: it is asked something any CLI answers, at once, and
  # an error is an answer too. One that stays quiet goes, for `Recovery` to kill.
  defp answering(session) do
    timeout = Application.get_env(:hal_c2, :claude_reattach_timeout_ms, 10_000)
    _reply = Session.control(session, "mcp_status", %{}, timeout)
    :ok
  catch
    :exit, _ ->
      Process.unlink(session)
      Process.exit(session, :kill)
      {:error, :no_answer}
  end

  # Claude gets ten seconds to end the turn itself after an interrupt; after that
  # the run is settled as interrupted here (`:settle_interrupt`).
  defp interrupt_now(%{turn: turn, session: session} = state)
       when turn != nil and session != nil do
    ask_interrupt(session)
    settle = Application.get_env(:hal_c2, :claude_interrupt_timeout_ms, 10_000)
    Process.send_after(self(), {:settle_interrupt, turn.ids.run}, settle)
    %{state | interrupted: true}
  end

  # A session that closed before the interrupt reached it has no turn left to end: its
  # exit, on its way here, settles the run (upstream #25159). One that is up and does not
  # answer still fails the call.
  defp ask_interrupt(session) do
    Session.control(session, "interrupt")
  catch
    :exit, {reason, {GenServer, :call, _}} when reason != :timeout -> {:error, :closed}
  end

  # The user's steer cuts what Claude is at, the subagents it waits on with it. Each is
  # asked to go on in the background first (Upstream #19210), its own subagents staying
  # with it. One Claude does not move, or not in time, leaves the steer to go out as it
  # is: `:claude_background_timeout_ms` bounds the wait for them all.
  defp background_subagents(state) do
    timeout = Application.get_env(:hal_c2, :claude_background_timeout_ms, 5_000)
    deadline = System.monotonic_time(:millisecond) + timeout

    for {tool, %{sub: %{}, background: false} = work} <- state.work,
        not nested?(work),
        background_subagent?(state.session, tool, deadline),
        reduce: state do
      state -> put_in(state.work[tool].background, true)
    end
  end

  defp background_subagent?(session, tool, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case Session.control(session, "background_tasks", %{"tool_use_id" => tool}, left) do
      {:ok, answer} -> Map.get(answer, "backgrounded", true)
      _held_or_refused -> false
    end
  catch
    :exit, _ -> false
  end

  # A Stop the thread recorded that the save does not hold as sent: the MC went between
  # the two, before this runtime asked Claude to stop or before it saved that it had.
  # The interrupt goes out now, or the turn would run on (hal-c2#3375).
  defp resend_stop(%{turn: turn, session: session, interrupted: false} = state)
       when turn != nil and session != nil do
    if stop_requested?(state), do: interrupt_now(state), else: state
  end

  defp resend_stop(state), do: state

  # What a CLI stopped for another instance's (`ensure_session/2`), or one killed for
  # not answering on reattaching, had already sent belongs to no turn of this one, and
  # its checkpoints would save this state over its dir.
  @impl true
  def handle_info({:claude, session, _message}, %{session: current} = state)
      when session != current,
      do: {:noreply, state}

  def handle_info({:claude, _session, {:checkpoint, checkpoint}}, state),
    do: {:noreply, Durable.checkpoint(checkpoint, __MODULE__, state, &flush(&1, :timer))}

  def handle_info(:durable_save, state),
    do: {:noreply, Durable.save_due(state, &flush(&1, :timer))}

  def handle_info({:claude, _session, {:message, message}}, state) do
    stopped = state.turn != nil and state.interrupted
    message = message |> FilePatch.mark() |> result_meta(stopped) |> arrived()
    message = owing(message, state)
    state = state |> budget(message) |> steer_heard(message) |> activity(message)
    {:noreply, receive_message(message, state)}
  end

  # The thread will not run the wake (`wake/2`) whose message is `id`: every try of its
  # delivery failed, or its queued run was cancelled before it started
  # (`HalC2.Orchestration`'s `queued-run.cancel`). Its messages go on as between turns.
  def handle_info(
        {:wake_refused, id},
        %{turn: nil, wake: %{message_id: id, buffer: [_ | _] = buffer} = wake} = state
      ) do
    state = %{state | wake: if(wake.open, do: %{wake | buffer: nil})}
    {:noreply, replay(state, wake, Enum.reverse(buffer))}
  end

  # A wake Claude ended before a user's turn started waits through that turn for its
  # run (`take_wake/2`); refused meanwhile, it goes on as between turns once the turn
  # ends (`end_turn/4`). Dropped here, it would wait for good, every later wake joining it
  # (Upstream #28173, #30114).
  def handle_info(
        {:wake_refused, id},
        %{wake: %{message_id: id, buffer: [_ | _]} = wake} = state
      ),
      do: {:noreply, %{state | wake: Map.put(wake, :refused, true)}}

  # From a delivery an earlier release of this module started, which named no wake.
  def handle_info(:wake_refused, %{wake: %{message_id: id}} = state),
    do: handle_info({:wake_refused, id}, state)

  def handle_info(:wake_refused, state), do: {:noreply, state}

  # A refusal of a wake this runtime no longer holds is nobody's.
  def handle_info({:wake_refused, _id}, state), do: {:noreply, state}

  def handle_info({:stop_answered, task_id}, state),
    do: {:noreply, mark_stop(state, task_id, false)}

  def handle_info({:subagent_transcript, report}, state) do
    read_transcript(report)
    {:noreply, state}
  end

  def handle_info(:look_at_members, state) do
    looked = &WorkflowMembers.look(&1, member_writer())
    workflows = Map.new(state.workflows, fn {tool, flow} -> {tool, looked.(flow)} end)
    {:noreply, state |> Map.delete(:looking) |> put_workflows(workflows)}
  end

  def handle_info({:settle_member, tool, index, attempt}, state) do
    case state.workflows do
      %{^tool => flow} = workflows ->
        flow = WorkflowMembers.settle(flow, index, attempt, member_writer())
        {:noreply, put_workflows(state, %{workflows | tool => flow})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:release_notices, task_id}, state) do
    cond do
      not Enum.any?(state.notices, &(&1["task_id"] == task_id)) ->
        {:noreply, state}

      # Claude is at the turn that answers them and has said nothing yet.
      match?(%{running: true}, state.activity) ->
        hold_notices(state.notices)
        {:noreply, state}

      true ->
        {:noreply, unanswered(state, state.notices)}
    end
  end

  def handle_info(
        {:claude, session, {:permission, id, _tool, _input, _context}},
        %{turn: nil} = state
      ) do
    Session.answer_permission(session, id, {:deny, "No turn is running."})
    {:noreply, state}
  end

  # Plan mode's plan: captured for the user, and Claude stops to wait for them.
  def handle_info({:claude, session, {:permission, id, "ExitPlanMode", input, _}}, state) do
    state =
      state
      |> flush()
      |> ensure_item("plan:#{id}", :plan)
      |> finish_plan("plan:#{id}", input["plan"] || "")

    Session.answer_permission(
      session,
      id,
      {:deny,
       "The client captured your proposed plan. Stop here and wait for the user's feedback or implementation request in a later turn."}
    )

    {:noreply, state}
  end

  def handle_info({:claude, _session, {:permission, id, "AskUserQuestion", input, _}}, state) do
    {state, request_id} = open_question(flush(state), id, claude_questions(input))
    request = {:question, id, input}
    {:noreply, %{state | requests: Map.put(state.requests, request_id, request)}}
  end

  # A command Claude's own check names the safe spelling of goes back to Claude to write
  # that way, without waiting on the user.
  def handle_info({:claude, session, {:permission, id, tool, input, context}}, state) do
    case hand_back(state, input, context) do
      {message, state} ->
        Session.answer_permission(session, id, {:deny, message})
        {:noreply, state}

      nil ->
        ask_permission(state, id, tool, input, context)
    end
  end

  # Nobody can be asked without a turn, so the request is cancelled rather than
  # declined in the user's name (Upstream #33575).
  def handle_info({:claude, session, {:elicitation, id, _request}}, %{turn: nil} = state) do
    Session.answer_elicitation(session, id, %{"action" => "cancel"})
    {:noreply, state}
  end

  # An MCP tool asks the user to confirm before it goes on: an approval naming
  # its server, offering approve, decline or cancel for that one request, or
  # approving the server's requests for the rest of the session. A server the user
  # allowed for this session is approved without asking. A request the card cannot
  # answer (a web sign-in, form values it cannot fill, input it does not describe)
  # is cancelled without asking: the user refused nothing (Upstream #33575).
  def handle_info({:claude, _session, {:elicitation, id, request}}, state) do
    params = %{
      "mode" => request["mode"],
      "message" => request["message"],
      "serverName" => request["mcp_server_name"],
      "requestedSchema" => request["requested_schema"]
    }

    answerable? =
      request["mode"] != "url" and is_map(request["requested_schema"]) and
        HalC2.Codex.Elicitation.response(params, "accept")["action"] == "accept"

    cond do
      not answerable? ->
        Session.answer_elicitation(state.session, id, %{"action" => "cancel"})
        {:noreply, state}

      elicitations_granted?(state, params["serverName"]) ->
        answer = HalC2.Codex.Elicitation.response(params, "accept")
        Session.answer_elicitation(state.session, id, answer)
        {:noreply, state}

      true ->
        ask_elicitation(state, id, request, params)
    end
  end

  # Claude stopped waiting for an answer (it withdrew the request): the prompt
  # closes as cancelled. One the user already answered is no longer open, and
  # stays answered.
  def handle_info({:claude, _session, {:permission_cancelled, control_id}}, state) do
    case Enum.find(state.requests, fn {_id, request} -> elem(request, 1) == control_id end) do
      nil ->
        {:noreply, state}

      {request_id, request} ->
        state = %{state | requests: Map.delete(state.requests, request_id)}

        state =
          if state.turn,
            do: resolve_request(state, request_id, cancelled_decision(request), "cancelled"),
            else: state

        {:noreply, state}
    end
  end

  # A turn of a goal is over. While a task the thread delegated is still to wake it, the
  # goal's check could only find it running and prompt Claude again, so the turn ends here
  # and the goal waits for that wake (upstream #30646; `Delegation.goal_waits?/1`).
  def handle_info({:claude, session, {:stop_hook, id}}, state) do
    held? =
      match?(%{"status" => "active"}, state.goal) and
        Orchestration.Delegation.wake_due?(state.thread_id)

    Session.answer_stop_hook(session, id, if(held?, do: :stop, else: :go_on))
    {:noreply, Map.put(state, :goal_held, held?)}
  end

  def handle_info({:claude, session, {:dialog, id, _kind, _payload}}, %{turn: nil} = state) do
    Session.answer_dialog(session, id, :cancelled)
    {:noreply, state}
  end

  # Claude asks before it continues a long, old conversation (`resume_return`). An
  # instance set never to compact idle threads continues without asking.
  def handle_info({:claude, session, {:dialog, id, "resume_return", payload}}, state) do
    if HalC2.Claude.IdleCompaction.mode(
         HalC2.Settings.settings(),
         Entities.instance(state.turn.ids)
       ) ==
         "off" do
      Session.answer_dialog(session, id, {:completed, "continue"})
      {:noreply, state}
    else
      question = resume_question(payload)
      {state, request_id} = open_question(flush(state), id, [question])
      request = {:dialog, id, question["id"]}
      {:noreply, %{state | requests: Map.put(state.requests, request_id, request)}}
    end
  end

  # A turn Claude has not ended ten seconds after it was stopped is settled as
  # interrupted; its CLI is stopped, so the next turn resumes the conversation.
  def handle_info({:settle_interrupt, run_id}, state) do
    if state.turn && state.turn.ids.run == run_id && state.interrupted do
      state = end_turn(state, "interrupted", nil)
      if state.session, do: GenServer.stop(state.session)
      {:noreply, %{state | session: nil, interrupted: false}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:EXIT, session, reason}, %{session: session} = state) do
    stopped? = state.turn != nil and state.interrupted

    if not stopped?,
      do: ProviderEnding.log("claude", state.thread_id, state.turn != nil, reason)

    session_ended(state, :failed)

    state =
      cond do
        # Stopped before the CLI took its prompt, which went with the CLI.
        state.turn && state.interrupted && prompt_unstarted?(state) ->
          state = unsent_load(state)
          unsent(state, state.turn)
          end_turn(put_in(state.turn[:unsent], true), "interrupted", nil)

        state.turn && state.interrupted ->
          end_turn(state, "interrupted", nil)

        # The MC ending its CLI on the way down leaves the run and its work for the
        # next boot's recovery (`HalC2.Orchestration.Recovery.stopping?/0`).
        HalC2.Orchestration.Recovery.stopping?() ->
          state

        # The CLI went down before it took the turn's prompt (it cannot be started,
        # say): the prompt never reached it, so the run leaves the provider thread as
        # it found it, as a refused turn does (`unsent/2`), and the next run resumes
        # the conversation.
        state.turn && prompt_unstarted?(state) ->
          HalC2.ProviderCli.failover(Map.get(state, :started), reason)
          state = unsent_load(state)
          unsent(state, state.turn)
          finish(state, "failed", unstarted_failure(reason))
          %{state | turn: nil, items: %{}, blocks: %{}, requests: %{}}

        state.turn ->
          end_turn(state, "failed", ProviderEnding.failure("Claude", reason))

        # Between turns the exit cut off the background work it ran, as a release does,
        # and the turn that would have answered a held notice. A wake with something to
        # say still gets its run, whose end reports.
        true ->
          ended = end_work(state, "interrupted")

          if state.work != %{} and not match?(%{buffer: [_ | _]}, state.wake),
            do: Orchestration.Delegation.work_ended(state.thread_id)

          ended
      end

    # A wake waiting for its run ends there, cut short, and the work it started with it.
    wake =
      if match?(%{buffer: [_ | _]}, state.wake),
        do:
          Map.merge(state.wake, %{
            open: false,
            cut: "failed",
            failure: ProviderEnding.failure("Claude", reason)
          })

    {:noreply, %{state | session: nil, wake: wake}}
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

  # `apply_selection/2`.
  def handle_info({:selection, selection}, %{turn: turn, session: session} = state)
      when turn != nil and session != nil,
      do: {:noreply, state |> take_selection(selection) |> elem(1)}

  def handle_info({:selection, _selection}, state), do: {:noreply, state}

  # `set_runtime_mode/2`. The turn is judged again as it was at its start
  # (`bypass_policy/1`), so Full access where Claude's settings forbid bypassing runs as
  # they allow and says why. Plan mode, a read-only run and a launch argument's
  # permission flag keep their mode, as they would on the next turn.
  def handle_info({:runtime_mode, mode}, %{turn: turn, session: session} = state)
      when turn != nil and session != nil do
    turn = turn |> Map.delete(:bypass_limited) |> Map.put(:runtime_mode, mode) |> bypass_policy()
    permission = permission_mode(turn)

    case set_permission_mode(state, permission) do
      :ok ->
        state = announce_bypass(%{state | turn: turn, permission_mode: permission}, turn)

        # The session hands on what Claude wrote before its answer to the switch ahead
        # of that answer, so those asks are already in the mailbox, ahead of this marker.
        state =
          if permission == "bypassPermissions" do
            ref = make_ref()
            send(self(), {:mode_switched, ref})
            allow_mode_asks(%{state | switching: ref})
          else
            %{state | switching: nil}
          end

        {:noreply, state}

      {:error, reason} ->
        require Logger
        Logger.warning("a running Claude turn kept its permission mode: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  def handle_info({:runtime_mode, _mode}, state), do: {:noreply, state}

  def handle_info({:mode_switched, ref}, %{switching: ref} = state),
    do: {:noreply, %{state | switching: nil}}

  def handle_info(_other, state), do: {:noreply, state}

  defp set_permission_mode(%{permission_mode: mode}, mode), do: :ok

  defp set_permission_mode(state, mode) do
    timeout = Application.get_env(:hal_c2, :claude_reattach_timeout_ms, 10_000)

    case Session.control(state.session, "set_permission_mode", %{"mode" => mode}, timeout) do
      {:error, reason} -> {:error, reason}
      # Answered, or held for a CLI still taking its MCP servers, which sends it next.
      _ -> :ok
    end
  catch
    :exit, reason -> {:error, reason}
  end

  # Whether Claude would not have asked had it been bypassing permissions. HAL-C2 does
  # not pin the Claude CLI, so this is an allowlist (#1536): only the reasons that
  # name the mode itself count — no reason, the mode, its classifier, a compound
  # command (`subcommandResults`), a path outside the working directories
  # (`workingDir`), or `other` — and only with no reason code (each code Claude Code
  # adds, such as `org_ask_ceiling` or `memory_paused`, names an ask a host must
  # leave to the user), no matched ask rule, no safety check anywhere in it
  # (`classifier_approvable`), and no tool that needs the user. Every other reason —
  # ask rules, hooks, safety checks, sandbox overrides, and any kind a newer Claude
  # Code adds — waits on the user.
  @mode_only_reasons [nil, "mode", "classifier", "subcommandResults", "workingDir", "other"]
  defp mode_ask?(context) do
    context["decision_reason_type"] in @mode_only_reasons and
      context["decision_reason_code"] == nil and context["matched_ask_rule"] == nil and
      context["classifier_approvable"] == nil and context["requires_user_interaction"] != true
  end

  defp ask_permission(state, id, tool, input, context) do
    kind =
      cond do
        tool in @file_tools -> "file-change"
        tool in ["Read", "Glob", "Grep", "LS"] -> "file-read"
        # Bash, the subagent and web tools, and any tool HAL-C2 does not know.
        true -> "command"
      end

    # The user approves what will actually run: a request carrying a command
    # shows that command, and Claude's description of it only stands in when
    # there is no command to show.
    prompt =
      context["title"] ||
        if(command?(input),
          do: summarize_tool(tool, input),
          else:
            context["description"] || context["decision_reason"] || summarize_tool(tool, input)
        )

    # When Claude forbids an always-allow rule, the approval offers only decline and
    # approve (Upstream #22546).
    # The CLI writes it snake_case; the SDKs' camelCase spelling stays read.
    once? =
      context["suppress_always_allow_rule"] == true or context["suppressAlwaysAllowRule"] == true

    options =
      if once?,
        do: [
          %{"decision" => "decline", "label" => "Decline"},
          %{"decision" => "accept", "label" => "Approve"}
        ]

    {state, request_id} =
      open_request(
        flush(state),
        id,
        kind,
        prompt,
        options,
        request_reason(state, prompt, context)
      )

    request =
      {:permission, id, tool, if(once?, do: :once, else: context["permission_suggestions"])}

    state = %{state | requests: Map.put(state.requests, request_id, request)}

    # Claude reuses an answered request's id, so each ask sets its own id's place.
    mode_ask? = not once? and mode_ask?(context)

    mode_asks =
      if mode_ask?,
        do: MapSet.put(state.mode_asks, request_id),
        else: MapSet.delete(state.mode_asks, request_id)

    state = %{state | mode_asks: mode_asks}

    # Claude wrote it before it read the switch to Full access, so it goes as the
    # switch's others did.
    state = if mode_ask? and state.switching, do: allow_mode_asks(state), else: state

    {:noreply, state}
  end

  # Claude's check on a delete whose variable may be empty names the spelling it would
  # let through (`rewrite it as "${DIR:?}"/*`). The command is not edited and approved
  # here: an approval covers the whole command, and the check names only the first thing
  # wrong with it, so Claude writes it again and its checks read it again. The same
  # command sent twice in a turn is the user's to answer.
  @rm_rewrite ~r/\ADangerous rm operation .*\(rewrite it as ./s
  defp hand_back(%{turn: turn} = state, %{"command" => command}, %{"decision_reason" => reason})
       when is_binary(command) and is_binary(reason) do
    reason = plain_reason(reason)
    # In the turn's map, which a turn of an earlier MC's has no key for.
    handed_back = Map.get(turn, :handed_back, [])
    hash = :erlang.phash2(command, 4_294_967_296)

    if reason =~ @rm_rewrite and hash not in handed_back do
      message =
        "HAL-C2 did not run this command. The user was not asked and did not decline it: " <>
          "Claude Code's own check stops it only for how it is written. " <>
          "#{bounded(reason, 2000)}. Make that change and run the whole command again."

      {message, %{state | turn: Map.put(turn, :handed_back, [hash | handed_back])}}
    end
  end

  defp hand_back(_state, _input, _context), do: nil

  # The tool approvals Claude asked only for its mode (`mode_asks`), which a session
  # bypassing permissions would not have asked, answered as the user's "Approve" would
  # be. What Claude asks in every mode (ask rules, safety checks, hooks), its
  # questions, dialogs and MCP confirmations still wait on the user.
  defp allow_mode_asks(state) do
    state =
      Enum.reduce(state.requests, state, fn
        {request_id, {:permission, control_id, _tool, _suggestions}}, state ->
          if MapSet.member?(state.mode_asks, request_id) do
            Session.answer_permission(state.session, control_id, :allow)

            resolve_request(
              %{state | requests: Map.delete(state.requests, request_id)},
              request_id,
              "accept"
            )
          else
            state
          end

        _other, state ->
          state
      end)

    # The prompts closed since they were asked are forgotten here.
    %{state | mode_asks: MapSet.filter(state.mode_asks, &Map.has_key?(state.requests, &1))}
  end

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

  defp cancelled_decision({:permission, _id, _tool, _suggestions}), do: "cancel"
  defp cancelled_decision({:elicitation, _id, _params}), do: "cancel"
  defp cancelled_decision(_request), do: %{"dismissed" => true}

  defp command?(input),
    do: Enum.any?(["command", "cmd", "script"], &(is_binary(input[&1]) and input[&1] != ""))

  # What an approval reads: the tool and what it would act on — its command or
  # its file, else its input — with the summary cut at 400 characters.
  defp summarize_tool(tool, input) do
    first = fn keys ->
      Enum.find_value(keys, fn key ->
        case input[key] do
          value when is_binary(value) and value != "" -> value
          _ -> nil
        end
      end)
    end

    cond do
      command = first.(["command", "cmd", "script"]) ->
        "#{tool}: #{String.slice(command, 0, 400)}"

      path = first.(["file_path", "path", "filename", "fileName"]) ->
        "#{tool}: #{String.slice(path, 0, 400)}"

      true ->
        serialized = JSON.encode!(input)

        if String.length(serialized) <= 400,
          do: "#{tool}: #{serialized}",
          else: "#{tool}: #{String.slice(serialized, 0, 397)}..."
    end
  end

  # The process runs the background work, so it ends with it: released when idle, or
  # stopped with its thread. Its writes may fail when the MC itself is stopping; the
  # next boot ends what is left (`HalC2.Orchestration.Recovery`).
  @impl true
  def terminate(_reason, state) do
    Durable.leaving(state, &flush(&1, :timer))
    unless HalC2.Orchestration.Recovery.stopping?(), do: end_work(state, "interrupted")
    :ok
  catch
    _, _ -> :ok
  after
    # The CLI goes before the runtime does, helpers and all (`Subprocess.stop/2`): left
    # to its link, its stop would race the MC's own.
    stop_session(state)
  end

  defp stop_session(%{session: session}) when is_pid(session) do
    GenServer.stop(session)
  catch
    :exit, _ -> :ok
  end

  defp stop_session(_state), do: :ok

  # Runs on a live runtime as its MC updates in place, whose timers, session and callers
  # all go on, and on the checkpoint `adopt` restores, whose went with the old MC: what
  # only the second needs is `adopt`'s to do.
  @impl true
  def code_change(_old, state, _extra),
    do:
      {:ok,
       state
       |> Map.put_new(:work, %{})
       |> Map.put_new(:tasks, %{})
       |> Map.put_new(:finished_tasks, MapSet.new())
       |> Map.put_new(:started_frames, MapSet.new())
       |> Map.put_new(:stopping, %{})
       |> Map.put_new(:workflows, %{})
       |> Map.put_new(:notices, [])
       |> Map.put_new(:activity, nil)
       |> Map.put_new(:wake_origins, [])
       |> Map.put_new(:last_ids, nil)
       |> Map.put_new_lazy(:last_run, fn -> state[:last_ids][:run] end)
       |> Map.put_new(:usage_instance, nil)
       |> Map.put_new(:wake, nil)
       |> Map.put_new(:permission_mode, nil)
       |> Map.put_new(:mode_asks, MapSet.new())
       |> Map.put_new(:switching, nil)
       # Before v16 it only said whether one was to come.
       |> Map.update(:steered, 0, &if(is_boolean(&1), do: if(&1, do: 1, else: 0), else: &1))
       |> Map.put_new(:launch, nil)
       |> Map.put_new(:placed, nil)
       |> Map.put_new(:bypass_notice, nil)
       |> Map.put_new(:goal, nil)
       |> Map.put_new(:goal_checked, false)
       |> Map.put_new(:task_list, nil)
       |> Map.put_new(:task_calls, %{})
       |> Map.put_new(:title, nil)
       |> Map.put_new(:session_title, nil)
       |> Map.put_new(:wakeup, nil)
       |> Map.put_new(:sandbox_spent, nil)
       |> Map.put_new(:elicit_grants, nil)
       |> Map.update!(:launch, &(&1 |> upgrade_launch(state) |> fingerprinted()))
       |> Map.update!(:requests, &upgrade_requests/1)
       |> Map.update!(:wake, &upgrade_wake/1)
       |> upgrade_turn(Map.get(state, :v, 0))
       |> upgrade_mode_asks(Map.get(state, :v, 0))
       |> fingerprint_turn()
       |> Map.put(:v, @state_version)}

  # A wake from before its delivery's message id was kept gets one: `adopt` delivers
  # it again under that id, and a refusal names it (`{:wake_refused, id}`).
  defp upgrade_wake(%{buffer: _} = wake),
    do: Map.put_new_lazy(wake, :message_id, fn -> Entities.new_id("message") end)

  defp upgrade_wake(wake), do: wake

  # A turn from before v13 did not record whether Claude answered in it, so it may
  # have: its run keeps room for an answer (`answerless?/1`). One from before v15 did
  # not count the parts a steer had ended, so its usage may lack some.
  defp upgrade_turn(%{turn: %{}} = state, v) when v < 15 do
    state = if v < 13, do: answered(state), else: state
    put_in(state.turn[:spent], TurnUsage.new(false))
  end

  defp upgrade_turn(state, _v), do: state

  # Asks from before v14 were sorted into `mode_asks` by a list of the reasons that
  # are not the mode's, so one of a kind a newer Claude Code added may be there
  # (#1536). The ask that sorted them is not kept, so they wait on the user now, as
  # any ask the allowlist rejects would; the user still answers them.
  defp upgrade_mode_asks(state, v) when v < 14, do: %{state | mode_asks: MapSet.new()}
  defp upgrade_mode_asks(state, _v), do: state

  # A launch that recorded its connectors' values (before they were fingerprinted)
  # keeps only their fingerprint, the session's and the running turn's copy alike:
  # either would be snapshotted again. Connectors are read afresh at session start.
  defp fingerprinted(%{mcp_connectors: connectors} = launch),
    do: %{launch | mcp_connectors: HalC2.Mcp.Connectors.fingerprint(connectors)}

  defp fingerprinted(launch), do: launch

  defp fingerprint_turn(%{turn: %{launch: %{} = launch} = turn} = state),
    do: %{state | turn: %{turn | launch: fingerprinted(launch)}}

  defp fingerprint_turn(state), do: state

  # A session started before launches recorded their MCP server has the thread's own,
  # and one from before they recorded connectors was started without any.
  # One from before they recorded their instance cannot be told from the latest
  # turn's ids: a start that failed on another instance left those naming it while
  # this CLI still runs on the earlier one (restoring them now cannot repair a
  # state the old runtime already kept). Like Codex's `:unknown`, it is stamped
  # what no turn launches with, so the next turn starts its own CLI once.
  defp upgrade_launch(%{} = launch, %{last_ids: %{} = ids, thread_id: thread_id}) do
    launch
    |> Map.put_new_lazy(:mcp, fn -> HalC2.Mcp.for_agent(thread_id, Entities.instance(ids)) end)
    |> Map.put_new(:mcp_connectors, [])
    |> Map.put_new(:disallowed_tools, [])
    |> then(&Map.put_new(&1, :workers_only, kept_to_workers?(&1.disallowed_tools)))
    |> Map.put_new(:context_window, 200_000)
    |> Map.put_new(:instance, :unknown)
    # A session started before workspace trust was started trusted.
    |> Map.put_new(:trusted, true)
  end

  defp upgrade_launch(launch, _state), do: launch

  # A launch from before `:workers_only` was kept: such a session had the subagent tool
  # taken away.
  defp kept_to_workers?(disallowed), do: Enum.any?(@agent_tools, &(&1 in disallowed))

  # Allowing for the session keeps the CLI's own suggested rules, scoped to this
  # session, or allows the whole tool when it suggested none. A suggested mode, which would
  # take the session past the cap a policy sets, is left out under one.
  defp session_rules(tool, suggestions) do
    capped? = HalC2.ManagedPolicy.Limits.max_mode() != nil

    case Enum.reject(List.wrap(suggestions), &(capped? and &1["type"] == "setMode")) do
      [_ | _] = suggestions ->
        Enum.map(suggestions, &Map.put(&1, "destination", "session"))

      _ ->
        [
          %{
            "type" => "addRules",
            "rules" => [%{"toolName" => tool}],
            "behavior" => "allow",
            "destination" => "session"
          }
        ]
    end
  end

  # The elicitation as an approval naming its server. Claude's own answer has no
  # session grant, so "Always allow this session" is offered here and kept by the
  # runtime (`grant_elicitations/2`).
  defp ask_elicitation(state, id, request, params) do
    %{app: app, options: options} = HalC2.Codex.Elicitation.describe(params)
    options = Enum.filter(options, &(&1["decision"] in ["accept", "decline", "cancel"]))

    options =
      if is_binary(params["serverName"]) do
        {once, approve} = Enum.split(options, -1)

        once ++
          [%{"decision" => "acceptForSession", "label" => "Always allow this session"}] ++ approve
      else
        options
      end

    {state, request_id} =
      open_request(
        flush(state),
        "mcp-elicitation:#{id}",
        "mcp-elicitation",
        request["message"],
        options,
        %{"appName" => app}
      )

    request = {:elicitation, id, params}
    {:noreply, %{state | requests: Map.put(state.requests, request_id, request)}}
  end

  # The MCP servers whose requests the user allowed for one Claude session, kept as
  # `{session_id, servers}`: a new session (a rollback, a release, a fork) asks again.
  defp grant_elicitations(%{session_id: session_id} = state, server)
       when is_binary(session_id) and is_binary(server) do
    servers =
      case state.elicit_grants do
        {^session_id, servers} -> servers
        _ -> MapSet.new()
      end

    %{state | elicit_grants: {session_id, MapSet.put(servers, server)}}
  end

  defp grant_elicitations(state, _server), do: state

  defp elicitations_granted?(
         %{session_id: session_id, elicit_grants: {session_id, servers}},
         server
       )
       when is_binary(session_id),
       do: MapSet.member?(servers, server)

  defp elicitations_granted?(_state, _server), do: false

  # Before session approvals, a pending permission held only its control id.
  defp upgrade_requests(requests),
    do:
      Map.new(requests, fn
        {id, control_id} when is_binary(control_id) -> {id, {:permission, control_id, nil, nil}}
        other -> other
      end)

  # AskUserQuestion's questions; each is keyed by its text, as Claude keys answers.
  defp claude_questions(input) do
    for {question, index} <- Enum.with_index(input["questions"] || [], 1),
        text = String.trim(question["question"] || ""),
        text != "" do
      %{
        "id" => text,
        "header" => non_empty(question["header"], "Question #{index}"),
        "question" => text,
        "options" =>
          for option <- question["options"] || [],
              label = String.trim(option["label"] || ""),
              label != "" do
            %{"label" => label, "description" => non_empty(option["description"], label)}
            |> with_preview(option["preview"])
          end,
        "multiSelect" => question["multiSelect"] == true
      }
    end
  end

  # An option's preview, kept verbatim (Upstream #21932); an option without one keeps its
  # shape.
  defp with_preview(option, preview) when is_binary(preview) and preview != "",
    do: Map.put(option, "preview", preview)

  defp with_preview(option, _preview), do: option

  @resume_compact "Compact and continue"
  @resume_never "Don't ask again"

  # The question of Claude's resume dialog: how old and how large the conversation is,
  # and what to do about it. Clients recognize the question and its "never" answer by
  # these words.
  defp resume_question(payload) do
    minutes = whole(payload["sessionAgeMinutes"])

    age =
      if minutes >= 60, do: "#{div(minutes, 60)}h #{rem(minutes, 60)}m", else: "#{minutes}m"

    tokens =
      payload["estimatedTokens"]
      |> whole()
      |> Integer.to_string()
      |> String.replace(~r/\B(?=(\d{3})+$)/, ",")

    text = "This session is #{age} old and uses #{tokens} tokens. Compact it before continuing?"

    %{
      "id" => text,
      "header" => "Resume session",
      "question" => text,
      "options" => [
        %{
          "label" => @resume_compact,
          "description" => "Resume with a summary and use fewer tokens."
        },
        %{
          "label" => "Keep full history",
          "description" => "Resume without changing the conversation."
        },
        %{
          "label" => @resume_never,
          "description" => "Keep full history and skip future resume prompts."
        }
      ],
      "multiSelect" => false
    }
  end

  defp whole(number) when is_number(number), do: max(0, trunc(number))
  defp whole(_other), do: 0

  # What Claude does with the answer: compacts first, continues as it is, or continues
  # and never asks again.
  defp resume_choice(@resume_compact), do: "compact"
  defp resume_choice(@resume_never), do: "never"
  defp resume_choice(_answer), do: "continue"

  defp claude_answers(answers) do
    for {question, value} <- answers || %{}, into: %{} do
      {question, if(is_list(value), do: Enum.join(value, ", "), else: to_string(value || ""))}
    end
  end

  defp non_empty(value, default) when is_binary(value),
    do: if(String.trim(value) == "", do: default, else: String.trim(value))

  defp non_empty(_value, default), do: default

  # A message sent in `turn`, which its files count in (`HalC2.Claude.ConversationLoad`):
  # the turn's own prompt, or the steer `sent` names.
  defp claude_content(message, sent, %{load: load} = turn) do
    {media, added} =
      ConversationLoad.media(
        message.text,
        Map.get(message, :attachments) || [],
        ConversationLoad.total(load)
      )

    {claude_content(Map.put(message, :media, media)),
     %{turn | load: %{load | sent: [{sent, added} | load.sent]}}}
  end

  # The message, with where its files are; images and PDFs go inline as content blocks. The
  # history a turn hands over (`HalC2.Orchestration.Handoff.ahead/2`) goes in front of
  # what the user wrote, and in a block of its own when that is a command: Claude runs
  # a slash command only from the last block (#1342). The user's text is read on its
  # own either way, so a `$skill` someone mentioned earlier in the thread does not run.
  defp claude_content(%{history: history} = turn) when is_binary(history) do
    said = String.replace_prefix(turn.text, history <> "\n\n", "")

    case claude_content(%{turn | history: nil, text: said}) do
      text when is_binary(text) ->
        if String.starts_with?(String.trim_leading(text), "/"),
          do: [
            %{"type" => "text", "text" => history <> "\n\n"},
            %{"type" => "text", "text" => text}
          ],
          else: history <> "\n\n" <> text

      blocks ->
        [%{"type" => "text", "text" => history <> "\n\n"} | blocks]
    end
  end

  defp claude_content(turn) do
    attachments = Map.get(turn, :attachments, [])
    media = turn.media

    # A `$skill` mention runs as Claude's own `/skill` command: the command is
    # the last block (where Claude expands it), after any leading text and the
    # message's files. Skills are re-read at each send, as they change
    # mid-session; one that may not run for the user stays plain text. A sandboxed
    # review's message (#1412) is sent as it is: this machine's skills, and their
    # paths, are not the sandbox's.
    skills =
      if Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true,
        do: %{},
        else:
          HalC2.Claude.Skills.user_invocable(
            turn.launch[:instance] || Entities.instance(turn[:ids] || %{}),
            Map.get(turn, :cwd)
          )

    case HalC2.Claude.Skills.dispatch(turn.text, skills) do
      nil ->
        text = Provider.prompt(turn.text, turn.launch.prompt_effort)

        cond do
          # Claude runs a command only from the last block, as typed: what came with
          # it (where its files are, and the files) goes ahead of it.
          attachments != [] and String.starts_with?(String.trim_leading(text), "/") ->
            notes = HalC2.Attachments.prompt_text("", attachments)

            ([if(notes != "", do: %{"type" => "text", "text" => notes})] ++
               media ++ [%{"type" => "text", "text" => text}])
            |> Enum.reject(&is_nil/1)

          media == [] ->
            HalC2.Attachments.prompt_text(text, attachments)

          true ->
            [%{"type" => "text", "text" => HalC2.Attachments.prompt_text(text, attachments)}] ++
              media
        end

      {leading, command} ->
        leading =
          (leading || "")
          |> Provider.prompt(turn.launch.prompt_effort)
          |> HalC2.Attachments.prompt_text(attachments)

        Enum.reject(
          [
            if(leading != "", do: %{"type" => "text", "text" => leading})
          ] ++
            media ++ [%{"type" => "text", "text" => command}],
          &is_nil/1
        )
    end
  end

  # The instance's configured launch arguments reach the CLI, less the ones
  # HAL-C2 sets itself: a permission flag there wins over the thread's mode
  # instead of going to the CLI twice (below), `--settings` is merged under
  # HAL-C2's settings (HAL-C2's value wins where both set a key), and
  # `--append-system-prompt[-file]` follows HAL-C2's own instructions in the
  # one flag the CLI reads. A settings or instructions value that cannot be
  # read fails the turn before Claude starts, naming no value from it. The words
  # after a lone `--` are none of these: they are passed on as they are. Claude
  # is asked for summaries of its thinking unless thinking is off or the
  # launch arguments already say how thinking is shown.
  #
  # A sandboxed review's CLI (#1412) takes none of the instance's launch arguments:
  # they are this machine's, and may carry settings, keys, headers, MCP servers or
  # paths that must not reach the sandbox or the agent's argv.
  defp with_launch_args(launch, %{sandbox: true}, _instance),
    do: launch |> apply_launch_args({:ok, []}, nil) |> Map.put(:sandbox, true)

  defp with_launch_args(launch, %{review_sandbox: true}, _instance),
    do: launch |> apply_launch_args({:ok, []}, nil) |> Map.put(:review_sandbox, true)

  defp with_launch_args(launch, turn, instance) do
    launch
    |> Map.update!(:settings, &Provider.with_policy/1)
    |> apply_launch_args(Provider.launch_args(instance), Map.get(turn, :cwd))
  end

  defp apply_launch_args(launch, args, cwd) do
    case args do
      {:ok, args} ->
        {args, words} = Provider.split_words(args)
        {override, rest} = take_permission_flag(args)

        with {:ok, user_settings, rest} <- take_settings(rest, cwd),
             {:ok, appended, rest} <- take_appended(rest, cwd) do
          summaries? =
            launch.settings["alwaysThinkingEnabled"] != false and
              not Enum.any?(rest, &String.starts_with?(&1, "--thinking-display"))

          own =
            if summaries?,
              do: Map.put(launch.settings, "showThinkingSummaries", true),
              else: launch.settings

          launch
          |> Map.put(:settings, deep_merge(user_settings, own))
          |> Map.put(:extra_args, rest ++ words)
          |> Map.put(:appended, appended)
          |> Map.put(:permission_override, override)
          |> Map.put(:thinking_summaries, summaries?)
        else
          {:error, message} ->
            launch
            |> Map.put(:extra_args, [])
            |> Map.put(:appended, [])
            |> Map.put(:launch_error, message)
        end

      {:error, message} ->
        launch
        |> Map.put(:extra_args, [])
        |> Map.put(:appended, [])
        |> Map.put(:launch_error, "Claude could not start: #{message}")
    end
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn _key, a, b ->
      if is_map(a) and is_map(b), do: deep_merge(a, b), else: b
    end)
  end

  # Every `--settings` value in `args`, read and merged in order: a value
  # starting with `{` is JSON, any other names a settings file (relative to
  # the thread's folder). The flags leave `args`; HAL-C2's own `--settings`
  # carries the merged result.
  defp take_settings(args, cwd), do: take_settings(args, cwd, %{}, [])

  defp take_settings([], _cwd, settings, kept), do: {:ok, settings, Enum.reverse(kept)}

  defp take_settings(["--settings", value | rest], cwd, settings, kept),
    do: merge_settings_value(value, rest, cwd, settings, kept)

  defp take_settings(["--settings=" <> value | rest], cwd, settings, kept),
    do: merge_settings_value(value, rest, cwd, settings, kept)

  defp take_settings(["--settings"], _cwd, _settings, _kept),
    do: {:error, settings_error()}

  defp take_settings([arg | rest], cwd, settings, kept),
    do: take_settings(rest, cwd, settings, [arg | kept])

  defp merge_settings_value(value, rest, cwd, settings, kept) do
    case read_settings_value(value, cwd) do
      {:ok, decoded} -> take_settings(rest, cwd, deep_merge(settings, decoded), kept)
      :error -> {:error, settings_error()}
    end
  end

  defp settings_error,
    do: "Claude could not start: its --settings launch argument could not be read."

  # A file the user's own launch arguments name, in the thread's folder: the
  # same file Claude itself would read for --settings.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_settings_value(value, cwd) do
    if String.starts_with?(String.trim(value), "{") do
      case JSON.decode(value) do
        {:ok, %{} = settings} -> {:ok, settings}
        _ -> :error
      end
    else
      with path when is_binary(path) <- cwd && launch_path(value, cwd),
           {:ok, text} <- File.read(path),
           {:ok, %{} = settings} <- HalC2.Claude.Skills.decode_lenient(text) do
        {:ok, settings}
      else
        _ -> :error
      end
    end
  end

  # A file named in the launch arguments: `~` is the user's home, as a shell would have
  # it, and a relative path is the thread's folder's. `~name` stays a file's own name.
  defp launch_path("~", _cwd), do: Provider.expand_home("~")
  defp launch_path("~/" <> _ = path, _cwd), do: Provider.expand_home(path)
  defp launch_path(path, cwd), do: Path.absname(path, cwd)

  # Every `--append-system-prompt[-file]` value in `args`, in order; a file is
  # read from the thread's folder, and one that cannot be read stops the turn
  # saying which.
  defp take_appended(args, cwd), do: take_appended(args, cwd, [], [])

  defp take_appended([], _cwd, appended, kept),
    do: {:ok, Enum.reverse(appended), Enum.reverse(kept)}

  defp take_appended(["--append-system-prompt", text | rest], cwd, appended, kept),
    do: take_appended(rest, cwd, [text | appended], kept)

  defp take_appended(["--append-system-prompt=" <> text | rest], cwd, appended, kept),
    do: take_appended(rest, cwd, [text | appended], kept)

  defp take_appended(["--append-system-prompt"], _cwd, _appended, _kept),
    do:
      {:error,
       "Claude could not start: its --append-system-prompt launch argument could not be read."}

  defp take_appended(["--append-system-prompt-file", path | rest], cwd, appended, kept),
    do: read_appended_file(path, rest, cwd, appended, kept)

  defp take_appended(["--append-system-prompt-file=" <> path | rest], cwd, appended, kept),
    do: read_appended_file(path, rest, cwd, appended, kept)

  defp take_appended(["--append-system-prompt-file"], _cwd, _appended, _kept),
    do:
      {:error,
       "Claude could not start: its --append-system-prompt-file launch argument could not be read."}

  defp take_appended([arg | rest], cwd, appended, kept),
    do: take_appended(rest, cwd, appended, [arg | kept])

  # As above: a file the user's launch arguments name, in the thread's folder.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_appended_file(path, rest, cwd, appended, kept) do
    with true <- is_binary(cwd),
         {:ok, text} <- File.read(launch_path(path, cwd)) do
      take_appended(rest, cwd, [text | appended], kept)
    else
      _ -> {:error, ~s(Claude could not start: "#{path}" could not be read.)}
    end
  end

  defp take_permission_flag(args), do: take_permission_flag(args, nil, [])

  defp take_permission_flag([], override, rest), do: {override, Enum.reverse(rest)}

  defp take_permission_flag(["--permission-mode", mode | rest], _override, kept),
    do: take_permission_flag(rest, mode, kept)

  defp take_permission_flag(["--permission-mode=" <> mode | rest], _override, kept),
    do: take_permission_flag(rest, mode, kept)

  defp take_permission_flag(["--dangerously-skip-permissions" | rest], override, kept),
    do: take_permission_flag(rest, override || "bypassPermissions", kept)

  defp take_permission_flag(["--dangerously-skip-permissions=" <> value | rest], override, kept) do
    override = if value in ["true", ""], do: override || "bypassPermissions", else: override
    take_permission_flag(rest, override, kept)
  end

  defp take_permission_flag([arg | rest], override, kept),
    do: take_permission_flag(rest, override, [arg | kept])

  # A permission flag in the launch arguments, else plan mode, else a read-only
  # run's never-ask, else the thread's runtime mode: Full access asks as the default
  # mode does, or in Auto where that is allowed, when Claude's settings forbid
  # bypassing (`bypass_policy/1`).
  defp permission_mode(turn) do
    launch = Map.get(turn, :launch) || %{}

    cond do
      launch[:permission_override] -> launch[:permission_override]
      Map.get(turn, :interaction_mode) == "plan" -> "plan"
      Map.get(turn, :read_only) -> "dontAsk"
      Map.get(turn, :bypass_limited) == :auto -> "auto"
      Map.get(turn, :bypass_limited) -> "default"
      true -> Map.get(@permission_modes, turn.runtime_mode, "default")
    end
  end

  # Claude refuses bypass mode when its settings disable it, so a Full access turn
  # there runs in Auto (`:auto`), or in the default mode when they turn Auto off too
  # (`:disabled`), asking the user before the tools those settings guard. Settings
  # that cannot be read limit only this turn to the default mode: each turn reads
  # them again.
  #
  # Why the installed CLI cannot run `turn`'s model, or nil. A sandboxed review's CLI
  # is the review image's (#1412), not the one installed here, which it never needs.
  defp too_old(%{sandbox: true}, _instance), do: nil
  defp too_old(turn, instance), do: Provider.too_old(turn.model, instance)

  # A sandboxed review's CLI has a home of its own in the sandbox, so this machine's
  # Claude settings say nothing about it. The one of the built-in sandbox still sees the
  # organisation's policy, and nothing else: the checkout's settings are the pull request's.
  defp bypass_policy(%{sandbox: true} = turn), do: turn

  defp bypass_policy(turn) do
    if permission_mode(turn) == "bypassPermissions" and turn.launch[:permission_override] == nil do
      instance = Entities.instance(turn.ids)

      {config_dir, cwd} =
        if Map.get(turn, :review_sandbox) == true,
          do: {nil, nil},
          else: {HalC2.Claude.Provider.config_dir(instance, turn.cwd), turn.cwd}

      # The switches that turn bypass off are read from the `--settings` launch
      # argument too: it is merged into the settings the session runs with.
      bypass =
        if HalC2.Claude.Skills.bypass_disabled_in?(turn.launch.settings),
          do: :disabled,
          else: HalC2.Claude.Skills.bypass_permissions(config_dir, cwd)

      case bypass do
        :allowed ->
          turn

        :disabled ->
          auto_off =
            HalC2.Claude.Skills.auto_disabled_in?(turn.launch.settings) or
              HalC2.Claude.Skills.auto_mode(config_dir, cwd) != :allowed

          Map.put(turn, :bypass_limited, if(auto_off, do: :disabled, else: :auto))

        :unreadable ->
          Map.put(turn, :bypass_limited, :unreadable)
      end
    else
      turn
    end
  end

  @bypass_notices %{
    auto:
      "Claude's settings turn off bypassing permissions here, so this Full access thread runs in Auto mode and asks before the tools they guard run.",
    disabled:
      "Claude's settings turn off bypassing permissions here, so this Full access thread asks before the tools they guard run.",
    unreadable:
      "HAL-C2 could not read Claude's settings here, so this Full access turn asks before Claude's tools run."
  }

  # The thread says once why Full access asks, and again when the reason changes.
  defp announce_bypass(state, %{bypass_limited: limited} = turn)
       when limited != state.bypass_notice do
    text = @bypass_notices[limited]
    native = "bypass-limited:#{turn.ids.provider_turn}"

    state
    |> ensure_item(native, :notice, %{"title" => text, "message" => text})
    |> finish_item(native, "completed", & &1)
    |> Map.put(:bypass_notice, limited)
  end

  defp announce_bypass(state, %{bypass_limited: _}), do: state
  defp announce_bypass(state, _turn), do: %{state | bypass_notice: nil}

  # A session carried from another machine that this Claude cannot open (a newer
  # Claude Code wrote it, say) ends before it answers `initialize`. The turn then starts
  # a new session with the handoff instead, and the user is told.
  defp open_session(%{session: nil} = state, %{fork: %{carried: true} = fork} = turn) do
    case ensure_session(state, turn) do
      {:ok, state} ->
        if Map.get(state, :awaited) == state.session or opened?(state.session),
          do: {:ok, state, turn},
          else: handed_over(%{state | session: nil}, turn, fork)

      {:error, _reason} ->
        handed_over(state, turn, fork)
    end
  end

  defp open_session(state, turn) do
    with {:ok, state} <- ensure_session(state, turn), do: {:ok, state, turn}
  end

  defp opened?(session), do: not match?({:ended, _}, opening(session))

  # `:ok` once Claude answers `initialize`, `{:ended, reason}` for a process that ended
  # first, or `:waiting` for one that has done neither by the deadline: the turn goes on
  # with it, but it has not shown that it works.
  defp opening(session) do
    receive do
      {:claude, ^session, {:initialized, _reply}} -> :ok
      {:EXIT, ^session, reason} -> {:ended, reason}
    after
      Application.get_env(:hal_c2, :claude_opening_ms, 20_000) -> :waiting
    end
  end

  defp handed_over(state, turn, fork) do
    turn = HalC2.Orchestration.Handoff.not_carried(turn)

    with {:ok, state} <- ensure_session(state, turn) do
      not_carried(state, turn, fork)
      {:ok, state, turn}
    end
  end

  defp not_carried(state, turn, fork) do
    at = Entities.now()
    id = "turn-item:claudeAgent:session-not-carried:#{turn.ids.run}"
    here = HalC2.ThreadArchive.label()
    mine = claude_version(turn)
    written = written_version(fork[:path])

    why =
      if mine && written && fork[:from] && Version.compare(mine, written) == :lt,
        do:
          ": Claude Code there (#{mine}) is older than on #{fork[:from]} (#{written}), which wrote it. It started a new session",
        else: ", so it started a new one"

    message =
      "Claude on #{here} could not continue its own session#{why} with a summary of the conversation."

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

  # The version `claude --version` reports here, as the turn would run it.
  defp claude_version(turn) do
    [command | args] = command(turn)
    instance_env = HalC2.Settings.instance_env(Entities.instance(turn.ids))

    env =
      [command | args]
      |> HalC2.ProviderCli.env(Enum.to_list(instance_env))
      |> HalC2.Subprocess.Env.overlay()

    case System.cmd(command, args ++ ["--version"], env: env, stderr_to_stdout: true) do
      {out, 0} -> out |> String.split() |> List.first() |> semver()
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The newest Claude Code version that wrote an entry of the transcript at `path`.
  defp written_version(path) when is_binary(path) do
    path
    |> File.stream!()
    |> Stream.map(&JSON.decode/1)
    |> Stream.flat_map(fn
      {:ok, %{"version" => version}} when is_binary(version) -> List.wrap(semver(version))
      _ -> []
    end)
    |> Enum.max(Version, fn -> nil end)
  rescue
    _ -> nil
  end

  defp written_version(_path), do: nil

  defp semver(text) when is_binary(text) do
    case Version.parse(text) do
      {:ok, version} -> version
      :error -> nil
    end
  end

  defp semver(_text), do: nil

  # Fast mode and Ultracode left off launch as they do unset.
  defp plain_launch(%{settings: settings} = launch) do
    off = for {key, false} <- settings, key in ["fastMode", "ultracode"], do: key
    %{launch | settings: Map.drop(settings, off)}
  end

  # A new process would end the background work Claude runs, so a turn on another model
  # or other options that the session cannot take live (`HalC2.Claude.LiveSettings`)
  # waits until the user stops that work, and so does one on the same selection after a
  # change Claude may have half taken: only a new process sets the session sure again.
  # A turn that needs a new process for the rest of the launch still gets one, and one
  # after a change of the project's trust does in another folder too. Any other turn in
  # another folder is refused before it gets here (`HalC2.Orchestration.Handoff`), but
  # for a session that started before the MC recorded what it runs with.
  defp background_change(%{session: session} = state, turn) when session != nil do
    picked = &Map.take(plain_launch(&1), [:model, :effort, :settings, :context_window])

    cond do
      not background?(state) ->
        nil

      moved?(state, turn) and state.launch[:trusted] == turn.launch[:trusted] ->
        HalC2.Orchestration.Handoff.left_busy_refusal()["message"]

      not LiveSettings.picked_restart?(state.launch, turn.launch) ->
        nil

      picked.(state.launch) != picked.(turn.launch) ->
        "Claude is still running background work, which a change of model or options would end. Stop it first, or send the message with the current selection."

      true ->
        "Claude may still run with options from a change it could not confirm, and only a new session, which would end the background work it is running, can set them. Stop that work first."
    end
  end

  defp background_change(_state, _turn), do: nil

  # A resume (`Handoff.bare_resume?/1`) continues Claude's saved session, in a new process,
  # which would end the background work Claude runs. A review's sandbox keeps the session
  # out of reach, and one carried from another machine has yet to be opened here.
  defp resume_refusal(state, turn) do
    cond do
      not Handoff.bare_resume?(turn) ->
        nil

      Map.get(turn, :native_thread_id) == nil or Map.get(turn, :fork) != nil or
        Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true ->
        "Claude has no saved session to resume. Send a message to continue."

      state.session != nil and background?(state) ->
        "Claude is still running background work, which resuming would end. Send a message to continue."

      true ->
        nil
    end
  end

  # Where a session takes the conversation up. A resumed turn goes on from the last entry
  # before the markers Claude left when the user stopped it (`resume_entry/2`): resumed
  # past them, Claude finds a turn the user ended and runs nothing (Claude Code 2.1.241).
  defp resume_at(turn) do
    head = Map.get(turn, :head)

    with true <- resumes_saved?(turn),
         path when is_binary(path) <-
           HalC2.PortableSessions.claude_transcript(
             Entities.instance(turn.ids),
             turn.native_thread_id,
             turn.cwd
           ),
         uuid when is_binary(uuid) <- path |> transcript_entries() |> resume_entry(head) do
      uuid
    else
      _ -> head
    end
  end

  defp resumes_saved?(turn),
    do: Handoff.bare_resume?(turn) and is_binary(Map.get(turn, :native_thread_id))

  defp transcript_entries(path) do
    path
    |> File.stream!()
    |> Enum.flat_map(fn line ->
      case JSON.decode(line) do
        {:ok, %{} = entry} -> [entry]
        _ -> []
      end
    end)
  rescue
    File.Error -> []
  end

  @interrupted ["[Request interrupted by user]", "[Request interrupted by user for tool use]"]
  @refused_tool "The user doesn't want to proceed with this tool use."

  @doc """
  The uuid a stopped turn resumes at, given a Claude transcript's entries in order: the
  last message of the conversation, or `head` where a rollback cut it, read back along
  each entry's `parentUuid` before the interruption markers that end it, and before the
  refused tool results a stop during a tool call leaves. Nil when no marker ends it. As
  Upstream's `claudeResumeSessionAt`.
  """
  @spec resume_entry([map], String.t() | nil) :: String.t() | nil
  def resume_entry(entries, head \\ nil) do
    messages =
      Enum.filter(
        entries,
        &(&1["type"] in ["user", "assistant"] and &1["isSidechain"] != true and
            is_binary(&1["uuid"]))
      )

    by_uuid = Map.new(messages, &{&1["uuid"], &1})
    leaf = if head, do: by_uuid[head], else: List.last(messages)
    chain = Stream.unfold(leaf, &(&1 && {&1, by_uuid[&1["parentUuid"]]}))

    {markers, rest} = Enum.split_while(chain, &marker?/1)
    for_tool? = Enum.any?(markers, &marker?(&1, ["[Request interrupted by user for tool use]"]))
    {refused, rest} = if for_tool?, do: Enum.split_while(rest, &refused_tool?/1), else: {[], rest}

    case {markers ++ refused, Enum.take(rest, 1)} do
      {[_ | _], [%{"uuid" => uuid}]} -> uuid
      _ -> nil
    end
  end

  defp marker?(entry, texts \\ @interrupted),
    do: user_blocks?(entry, &(&1["type"] == "text" and &1["text"] in texts))

  defp refused_tool?(entry),
    do:
      user_blocks?(
        entry,
        &(&1["type"] == "tool_result" and &1["is_error"] == true and
            refusal_text?(&1["content"]))
      )

  # A user entry whose content is blocks, each one `block?`.
  defp user_blocks?(%{"type" => "user", "message" => %{"content" => [_ | _] = blocks}}, block?),
    do: Enum.all?(blocks, &(is_map(&1) and block?.(&1)))

  defp user_blocks?(_entry, _block?), do: false

  defp refusal_text?(text) when is_binary(text), do: String.starts_with?(text, @refused_tool)

  defp refusal_text?([%{"text" => text} | _]) when is_binary(text),
    do: String.starts_with?(text, @refused_tool)

  defp refusal_text?(_content), do: false

  defp background?(state), do: Enum.any?(state.work, fn {_, work} -> work.background end)

  # Whether the turn runs in another folder than the process, which stays in the one it
  # started in. A runtime adopted from before an upgrade may not know its own.
  defp moved?(state, turn) do
    {from, to} = {state[:cwd], Map.get(turn, :cwd)}
    from != nil and to != nil and from != to
  end

  # The CLI takes its folder, options and MCP server at launch, so a turn on others resumes
  # the conversation in a new process. The model, effort and fast mode it takes live
  # (`retune/2`); a change it fails to take is refused while background work runs, which
  # a new process would end.
  defp ensure_session(%{session: session} = state, turn) when session != nil do
    case if(moved?(state, turn), do: :restart, else: retune(state, turn.launch)) do
      {:ok, state} ->
        mode = permission_mode(turn)

        if state.permission_mode != mode do
          _ = Session.control(session, "set_permission_mode", %{"mode" => mode})
        end

        {:ok, name_session(%{state | permission_mode: mode})}

      {:failed, state} ->
        if background?(state),
          do:
            {:error,
             {:refused,
              "Claude could not take the change of model or options, and a new session would end the background work it is running. Stop it first, or send the message with the current selection.",
              state}},
          else: restart_session(state, turn)

      :restart ->
        restart_session(state, turn)
    end
  end

  # Claude cannot resume a session it never saved a message to, as when the MC sent
  # a prompt and Claude went down before writing it (Upstream #19637): it exits, and
  # every later turn would too. Such a session is replaced by a new one, handed the
  # whole thread (`HalC2.Orchestration.Handoff.fresh_start/2`). Its transcript tells,
  # where this instance keeps them. Any other session is opened, and replaced the same
  # way if Claude ends before it answers saying it has no such conversation (its
  # transcript is not where this instance looks) or no message to resume at where the
  # turn asks (a subagent's). Ending for any other reason, the prompt never reached
  # Claude and the session may well be there: the turn fails and the thread keeps it,
  # for the next turn to resume (Upstream #34762). A fork is opened from its source's
  # session the same way, and once more when Claude ends for another reason: no later
  # turn forks again.
  defp ensure_session(state, turn) do
    Process.flag(:trap_exit, true)

    case saved_session(turn) do
      :new ->
        start_new(state, turn)

      :gone ->
        start_new(Map.put(state, :fresh_start, true), new_conversation(turn))

      :resume ->
        open_saved(state, turn, if(Map.get(turn, :fork), do: 1, else: 0))
    end
  end

  defp open_saved(state, turn, retries) do
    with {:ended, reason, state} <- start_opened(state, turn, fn _started -> true end) do
      cond do
        resume_gone?(reason) ->
          start_new(Map.put(state, :fresh_start, true), new_conversation(turn))

        HalC2.ProviderCli.failover(state.started, reason) == :next ->
          ensure_session(state, turn)

        retries > 0 and not HalC2.Subprocess.Priority.not_started?(reason) ->
          open_saved(state, turn, retries - 1)

        true ->
          {:error, reason}
      end
    end
  end

  # A new conversation's prompt goes to Claude without waiting for it to answer, unless
  # this copy of it has yet to open a session while another is installed: one that ends
  # first gives way to the next (`HalC2.ProviderCli`).
  defp start_new(state, turn) do
    with {:ended, reason, state} <-
           start_opened(state, turn, &HalC2.ProviderCli.unproven?/1) do
      if HalC2.ProviderCli.failover(state.started, reason) == :next,
        do: start_new(state, turn),
        else: {:error, reason}
    end
  end

  # Starts a session and, where `wait?` says so of the copy it runs, waits for it to
  # open. `{:ended, reason, state}` when the process ended first, while it was written to
  # or after. `awaited` is the session waited for, whose answer is not to be waited for again.
  defp start_opened(state, turn, wait?) do
    with {:ok, state} <- start_session(state, turn) do
      case wait?.(state.started) && opening(state.session) do
        :ok ->
          HalC2.ProviderCli.worked(state.started)
          {:ok, Map.put(state, :awaited, state.session)}

        {:ended, reason} ->
          {:ended, reason, %{state | session: nil}}

        :waiting ->
          {:ok, Map.put(state, :awaited, state.session)}

        false ->
          {:ok, state}
      end
    end
  end

  # Whether the turn's Claude runs on this machine as the user would run it, in no sandbox.
  defp here?(turn), do: Map.get(turn, :contain) == nil and Map.get(turn, :sandbox) != true

  # Claude Code's account of a resume it cannot make at all: the session, or the
  # message to resume it at, is not in its transcripts.
  defp resume_gone?({:shutdown, {:exited, _status, stderr}}) when is_binary(stderr),
    do: stderr =~ "No conversation found" or stderr =~ "No message found"

  defp resume_gone?(_reason), do: false

  # The running turn's session takes the selection's model, effort and fast mode live
  # (`retune/2`), and the turn goes on with them. A selection on another provider, one
  # whose launch cannot be read, one on a model the CLI is too old for, or one that
  # needs a new session is left to the next turn (`{:left, state}`), which starts with it or
  # says why not.
  defp take_selection(%{turn: turn} = state, %{"model" => model} = selection)
       when is_binary(model) do
    instance = Entities.instance(turn.ids)

    if selection["instanceId"] in [nil, instance] do
      options =
        for %{"id" => id, "value" => value} <- List.wrap(selection["options"]),
            into: %{},
            do: {id, value}

      picked =
        model
        |> Provider.launch(options, instance)
        |> auto_compact(instance)
        |> with_launch_args(turn, instance)

      wanted =
        Map.merge(
          turn.launch,
          Map.take(picked, [:model, :effort, :settings, :prompt_effort, :context_window])
        )

      with nil <- picked[:launch_error],
           nil <- too_old(%{turn | model: model}, instance),
           {:ok, state} <- retune(state, wanted) do
        {:taken, %{state | turn: %{state.turn | launch: wanted}}}
      else
        {:failed, state} -> {:left, state}
        _ -> {:left, state}
      end
    else
      {:left, state}
    end
  end

  defp take_selection(state, _selection), do: {:left, state}

  defp restart_session(state, turn), do: state |> end_session() |> ensure_session(turn)

  defp end_session(state) do
    state = end_work(state, "interrupted")
    GenServer.stop(state.session)
    %{state | session: nil}
  end

  # Whether the running session takes `turn`, unless it refuses the change (`retune/2`).
  defp keeps_session?(%{session: nil}, _turn), do: false

  defp keeps_session?(state, turn),
    do:
      not moved?(state, turn) and not Handoff.bare_resume?(turn) and
        LiveSettings.change(state.launch, turn.launch) != :restart

  # The running session takes what it can of `wanted` live: `{:ok, state}` once it has,
  # `{:failed, state}` when Claude refused or did not answer (the launch is then unsure,
  # so the next change sends the model, effort and toggles whole), `:restart` when it needs a
  # new process.
  defp retune(state, wanted) do
    case LiveSettings.change(state.launch, wanted) do
      :restart ->
        :restart

      {:live, flags} ->
        case apply_flags(state, flags) do
          :ok ->
            {:ok, %{state | launch: LiveSettings.applied(state.launch, wanted)}}

          {:error, reason} ->
            Logger.warning("claude did not take #{inspect(flags)}: #{inspect(reason)}")
            {:failed, %{state | launch: LiveSettings.unsure(state.launch)}}
        end
    end
  end

  defp apply_flags(_state, flags) when flags == %{}, do: :ok

  defp apply_flags(state, flags) do
    timeout = Application.get_env(:hal_c2, :claude_reattach_timeout_ms, 10_000)

    case Session.control(state.session, "apply_flag_settings", %{"settings" => flags}, timeout) do
      {:error, reason} -> {:error, reason}
      # Answered, or held for a CLI still taking its MCP servers, which sends it next.
      _ -> :ok
    end
  catch
    :exit, reason -> {:error, reason}
  end

  # A thread renamed since the session was named: Claude lists the session under the new
  # title (upstream #34775). A rename that fails costs the turn nothing, and the next
  # one sends it again.
  defp name_session(state) do
    case title(state.thread_id) do
      title when title in [nil, state.title] ->
        state

      title ->
        timeout = Application.get_env(:hal_c2, :claude_reattach_timeout_ms, 10_000)
        params = %{"title" => title, "source" => "host"}

        case Session.control(state.session, "rename_session", params, timeout) do
          {:error, reason} ->
            Logger.warning("claude session not renamed: #{inspect(reason)}")
            state

          _ ->
            %{state | title: title}
        end
    end
  catch
    :exit, _ ->
      Logger.warning("claude session not renamed: no answer")
      state
  end

  # A carried session is checked as it opens (`open_session/2`), and a fork's source by
  # Claude. A sandboxed review's transcripts are in its sandbox, so nothing here is read
  # for it.
  defp saved_session(%{fork: %{carried: true}}), do: :new
  defp saved_session(%{sandbox: true}), do: :new
  defp saved_session(%{review_sandbox: true}), do: :new
  defp saved_session(%{fork: %{}}), do: :resume

  defp saved_session(%{native_thread_id: id} = turn) when is_binary(id) do
    instance = Entities.instance(turn.ids)

    case HalC2.PortableSessions.claude_transcript(instance, id, turn.cwd) do
      nil -> :resume
      path -> if saved_message?(path), do: :resume, else: :gone
    end
  end

  defp saved_session(_turn), do: :new

  defp saved_message?(path) do
    path
    |> File.stream!()
    |> Enum.any?(
      &match?({:ok, %{"type" => type}} when type in ["user", "assistant"], JSON.decode(&1))
    )
  rescue
    # A transcript that cannot be read is Claude's to judge.
    File.Error -> true
  end

  # A fresh conversation resumes and forks nothing, but a run the provider never takes
  # puts the head back (`unsent/2`), so it is kept aside for that.
  defp new_conversation(turn),
    do:
      Map.merge(turn, %{native_thread_id: nil, fork: nil})
      |> Map.delete(:head)
      |> Map.put(:unsent_head, turn[:head])

  # The trust a turn's launch asks for: a live process keeps its own when the
  # project's cannot be read (`HalC2.Projects.trusted?/2`); a new one, `start_session/2`,
  # reads it again and fails closed.
  defp trust(state, turn) do
    if Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true,
      do: false,
      else:
        HalC2.Projects.trusted?(turn.project_id, if(state.session, do: state.launch[:trusted]))
  end

  defp start_session(state, turn) do
    connectors = mcp_connectors(state, turn)
    moved = moved_source(turn)

    trusted =
      if Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true,
        do: false,
        else: HalC2.Projects.trusted?(turn.project_id)

    launch =
      turn.launch
      |> Map.put(:mcp_connectors, HalC2.Mcp.Connectors.fingerprint(connectors))
      |> Map.put(:trusted, trusted)

    opts = [
      handler: self(),
      model: turn.launch.model,
      effort: turn.launch.effort,
      settings: turn.launch.settings,
      trusted: trusted,
      strict_mcp: strict_mcp(turn),
      title: title(state.thread_id),
      permission_mode: permission_mode(turn),
      resume: moved || fork_or(turn, :thread, turn.native_thread_id),
      resume_at: fork_or(turn, :turn, resume_at(turn)),
      fork_session: Map.get(turn, :fork) != nil or moved != nil,
      partial_messages: true,
      stop_hook: true,
      thinking_display: Map.get(turn.launch, :thinking_summaries, false),
      tools: if(Map.get(turn, :read_only), do: ["Read", "Glob", "Grep"]),
      mcp: turn.launch.mcp,
      # The sections of HAL-C2's instructions follow what the credential may reach.
      capabilities:
        HalC2.Mcp.capabilities(state.thread_id, Entities.instance(turn.ids)) ||
          HalC2.Mcp.agent_access(state.thread_id),
      mcp_connectors: connectors,
      mcp_allowed:
        if(Map.get(turn, :read_only) and turn.launch.mcp,
          do: HalC2.Mcp.Tools.read_only_allowed()
        ),
      workers_only: Map.get(turn.launch, :workers_only, false),
      disallowed_tools: Map.get(turn.launch, :disallowed_tools, []),
      appended: Map.get(turn.launch, :appended, []),
      extra_args: Map.get(turn.launch, :extra_args, []),
      log: state.thread_id
    ]

    # One read of the binary path, for both the check and the launch.
    claude = claude(turn)
    instance = Entities.instance(turn.ids)

    with {:ok, opts} <- in_sandbox(opts, turn, state, claude),
         :ok <- startable(claude, opts[:env], opts[:cd], turn),
         started = if(here?(turn), do: HalC2.ProviderCli.starting(instance, claude)),
         {:started, {:ok, session}, _} <-
           {:started, Session.start_link([cli: started] ++ opts), started} do
      spent =
        if Map.get(turn, :sandbox) == true or Map.get(turn, :review_sandbox) == true,
          do: Budget.new(opts[:resume] != nil)

      {:ok,
       %{
         state
         | session: session,
           activity: nil,
           permission_mode: permission_mode(turn),
           launch: launch,
           title: opts[:title],
           session_title: nil,
           sandbox_spent: spent
       }
       # Which `claude` it is, for what its end says of it. A runtime adopted from before
       # an upgrade has none.
       |> Map.put(:started, started)
       # The thread's session it copies, whose copy it reports as a new one (`copied/2`).
       |> Map.put(:copies, if(moved && Map.get(turn, :fork) == nil, do: turn.native_thread_id))
       # Where it reads the project's agent files (`subagent_model/2`).
       |> Map.put(:cwd, Map.get(turn, :cwd))
       # Where it writes what its commands print (`follow_output/3`).
       |> Map.put(:output_root, output_root(turn, opts))}
    else
      {:started, {:error, reason}, started} ->
        {:ended, reason, Map.put(state, :started, started)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A review's sandbox keeps its files to itself.
  defp output_root(turn, opts) do
    if Map.get(turn, :sandbox) != true and Map.get(turn, :review_sandbox) != true,
      do: TaskOutput.root(opts[:env], opts[:cd])
  end

  # A review in its own sandbox sees none of this machine's managed settings.
  defp strict_mcp(%{sandbox: true}), do: ["--strict-mcp-config"]
  defp strict_mcp(turn), do: Provider.strict_mcp(Map.get(turn, :contain))

  # The thread's title, which its session is listed under. Claude names the session of a
  # thread that has none yet.
  defp title(thread) do
    title = StreamState.get(HalC2.Streams.state(thread), "thread")[thread]["title"]
    if String.trim(title || "") not in ["", "New thread"], do: title
  end

  # The `claude` about to be started must be a file the spawner could exec: since
  # agent programs start through the nice prelude, a missing binary fails only
  # after the session opens, and the turn that never began reads as one whose
  # provider exited. Checked here, it fails the turn before its provider turn
  # begins, as a spawn failure did. Only existence is checked, never whether the
  # file would run: a wrong guess refuses a turn that would have started.
  # Skipped where the command does not run here (a sandboxed review, an agent
  # sandbox) and where the prelude does not wrap (Windows).
  # A bare name is looked for on the PATH the program starts with: the turn's
  # (the project's environment, the instance's variables) over the MC's. A relative
  # path, on PATH or as the command, is from the directory it starts in.
  defp startable(_command, _env, _cd, %{sandbox: true}), do: :ok
  defp startable(_command, _env, _cd, %{contain: contain}) when contain != nil, do: :ok

  defp startable([exe | _], env, cd, _turn) when is_binary(exe) do
    if elem(Application.get_env(:hal_c2, :os_type, :os.type()), 0) == :win32,
      do: :ok,
      else: startable_exe(exe, env, cd || File.cwd!())
  end

  defp startable(_command, _env, _cd, _turn), do: :ok

  defp startable_exe(exe, env, cd) do
    found =
      if String.contains?(exe, "/"),
        do: Path.expand(exe, cd),
        else: on_path(exe, spawn_path(env), cd)

    case found && File.stat(found) do
      {:ok, %{type: :regular}} -> :ok
      {:ok, _} -> {:error, "#{exe} is not a file. #{binary_hint()}"}
      _ when found == nil -> {:error, "#{exe} was not found on PATH. #{binary_hint()}"}
      _ -> {:error, "#{exe}: no such file or directory. #{binary_hint()}"}
    end
  end

  # The spawn starts with the MC's environment as `HalC2.Subprocess.Env` cleans it,
  # then the turn's on top, where `""` unsets a variable.
  defp spawn_path(env) do
    case for({"PATH", value} <- Enum.to_list(env || []), do: value) |> List.last() do
      nil -> HalC2.Subprocess.Env.clean()["PATH"]
      "" -> nil
      path -> path
    end
  end

  defp on_path(exe, path, cd) do
    (path || "/bin:/usr/bin")
    |> String.split(":")
    |> Enum.map(&Path.join(Path.expand(&1, cd), exe))
    |> Enum.find(&HalC2.Executable.regular?/1)
  end

  # A sandboxed review's CLI runs in its sandbox (#1412) with the sandbox's environment
  # only: no instance command, variables or home of this machine's, no project
  # environment (none is even loaded), no attachments directory, and nothing durable,
  # since an exec stream ends with the MC.
  defp in_sandbox(opts, %{sandbox: true} = turn, _state, _claude) do
    with {:ok, sandbox} <- HalC2.OpenShell.Review.for_turn(turn, Map.new(session_env(turn))) do
      {:ok,
       Keyword.merge(opts,
         add_dirs: [],
         sandbox: sandbox,
         command: HalC2.OpenShell.Review.command(turn, "claudeAgent")
       )}
    end
  end

  defp in_sandbox(opts, %{review_sandbox: true} = turn, state, claude) do
    # Hardened AgentSandbox review: never mount host Attachments.dir() and never
    # pass host CLAUDE_CONFIG_DIR / instance_env (ReviewSandbox injects the
    # per-review CLIProxyAPI gateway token and isolated review_home via contain).
    {:ok,
     Keyword.merge(opts,
       cd: turn.cwd,
       add_dirs: [],
       env: session_env(turn),
       durable: state.thread_id,
       contain: Map.get(turn, :contain),
       command: command(turn, claude)
     )}
  end

  defp in_sandbox(opts, turn, state, claude) do
    command = command(turn, claude)

    {:ok,
     Keyword.merge(opts,
       cd: turn.cwd,
       # Claude can open a message's attached files where the MC saved them.
       add_dirs: [HalC2.Attachments.dir()],
       # The instance's variables in settings (such as CLAUDE_CONFIG_DIR) reach Claude,
       # over the project's environment when the project loads it.
       env:
         turn
         |> HalC2.ProjectEnvironment.for_turn(session_env(turn), command)
         |> await_mcp(opts[:resume], Entities.instance(turn.ids)),
       durable: state.thread_id,
       # The agent sandbox the project asks for (`HalC2.AgentSandbox`), or nil.
       contain: Map.get(turn, :contain),
       command: command
     )}
  end

  # A resumed conversation may call at once the MCP tools it knows, so Claude connects its
  # servers first: "0" makes it wait for them at startup, five seconds at most (Claude
  # Code's environment variables reference). The user's own value stands, wherever they
  # set it (upstream #34822).
  @nonblocking "MCP_CONNECTION_NONBLOCKING"

  defp await_mcp(env, nil, _instance), do: env

  defp await_mcp(env, _resume, instance) do
    if List.keymember?(env, @nonblocking, 0) or Provider.env_value(instance, @nonblocking) != nil,
      do: env,
      else: env ++ [{@nonblocking, "0"}]
  end

  # The environment of the turn's `claude`. Its MCP client gives up on a tool after 60 s
  # unless told otherwise, which cuts HAL-C2's waiting tools short. It says when it has
  # nothing left to run only when asked to (`activity/2`), from Claude Code 2.1.83 on (the
  # Agent SDK's changelog, 0.2.83). A sandboxed review's gets only what is named here; its
  # sandbox lets through the model's requests alone.
  @doc false
  def session_env(%{sandbox: true}), do: review_env(HalC2.Mcp.tool_timeout_ms())
  def session_env(%{review_sandbox: true}), do: review_env(3_600_000)

  def session_env(turn) do
    instance = Entities.instance(turn.ids)

    # An instance with its own Claude home runs under it. Only the config
    # directory is pointed there, never HOME: on macOS the saved login lives in
    # the keychain under HOME, and Claude would not find it signed in.
    home =
      case HalC2.Claude.Provider.home_path(instance) do
        nil -> []
        path -> [{"CLAUDE_CONFIG_DIR", HalC2.Claude.Provider.expand_home(path)}]
      end

    # A resumed turn (`resume_at/1`) is the one Claude goes on with, as Upstream's
    # ClaudeAdapterV2 asks.
    resume =
      if resumes_saved?(turn),
        do: [
          {"CLAUDE_CODE_RESUME_INTERRUPTED_TURN", "1"},
          {"CLAUDE_CODE_RESUME_REASON", "user_resume"}
        ],
        else: []

    (Enum.to_list(HalC2.Settings.instance_env(instance)) ++
       home ++
       resume ++
       if(turn.launch.mcp,
         do: [{"MCP_TOOL_TIMEOUT", to_string(HalC2.Mcp.tool_timeout_ms())}],
         else: []
       ) ++
       child_cache_ttl(turn, instance) ++ [{"CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS", "1"}])
    |> then(&HalC2.Claude.Provider.spawn_env(instance, &1))
  end

  # Claude Code gives its subagents a prompt cache lifetime of their own. A delegated
  # child is the user's subagent but a main conversation to its own Claude, so it is
  # told that lifetime as its conversation's (upstream #22841).
  defp child_cache_ttl(%{ids: %{thread: thread}} = turn, instance) do
    # An untrusted project's settings are not read, as Claude does not read them.
    cwd = if turn.launch[:trusted], do: Map.get(turn, :cwd)

    with %{"lineage" => %{"relationshipToParent" => "subagent"}} <-
           StreamState.get(HalC2.Streams.state(thread), "thread")[thread],
         ttl when is_binary(ttl) <- Provider.subagent_cache_ttl(instance, cwd) do
      [{"CLAUDE_CODE_PROMPT_CACHE_TTL", ttl}]
    else
      _ -> []
    end
  end

  defp child_cache_ttl(_turn, _instance), do: []

  defp review_env(tool_timeout_ms) do
    [
      {"MCP_TOOL_TIMEOUT", to_string(tool_timeout_ms)},
      {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"},
      {"CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS", "1"}
    ]
  end

  # The `claude` the turn's instance runs: its binary path in settings, else the one on PATH.
  # Session variables of a Claude session the MC was started from do not reach it.
  defp command(turn), do: command(turn, claude(turn))

  defp command(turn, claude),
    do: HalC2.Claude.Provider.scrubbed_command(claude, Entities.instance(turn.ids))

  # That `claude` itself, which `startable/4` checks: not the `env` it may run through.
  defp claude(turn) do
    turn.ids |> Entities.instance() |> HalC2.Claude.Provider.command()
  end

  # A fork's first turn resumes the source session at the fork point, as a new session.
  defp fork_or(%{fork: %{} = fork}, key, _default), do: Map.fetch!(fork, key)
  defp fork_or(_turn, _key, default), do: default

  # The transcript of the session a turn goes on from, the thread's own or its fork's
  # source, when that ran in another folder than the turn does, as when the project moved.
  # Claude looks a session's id up among those of the folder it runs in, and takes a
  # transcript's path from anywhere: it copies that one to its own folder, as a new
  # session. Nil for any other turn; a sandboxed review keeps its transcripts to itself.
  defp moved_source(%{fork: %{carried: _}}), do: nil
  defp moved_source(%{fork: %{thread: id}} = turn), do: moved_transcript(turn, id)
  defp moved_source(turn), do: moved_transcript(turn, turn.native_thread_id)

  defp moved_transcript(turn, id) when is_binary(id) do
    if Map.get(turn, :sandbox) != true and Map.get(turn, :review_sandbox) != true do
      path = HalC2.PortableSessions.claude_transcript(Entities.instance(turn.ids), id, turn.cwd)
      folder = HalC2.PortableSessions.claude_folder(turn.cwd)
      if path && path |> Path.dirname() |> Path.basename() != folder, do: path
    end
  end

  defp moved_transcript(_turn, _id), do: nil

  # --- messages ------------------------------------------------------------------

  # Claude confirms a live model change (`retune/2`) with a replayed local-command
  # frame, "Set model to ...". It belongs to no turn: confirmed after a turn's result,
  # it is no wake, and an idle thread stays free to switch provider (Upstream #34498).
  defp receive_message(
         %{
           "type" => "user",
           "isReplay" => true,
           "message" => %{"content" => "<local-command-stdout>" <> _}
         },
         state
       ),
       do: state

  # What a subagent says and does (a message under its tool call, `parent_tool_use_id`)
  # is its own (`sidechain/3`), never a wake. It keeps its place among a wake's messages
  # waiting for their run, where the call that started the subagent may be.
  defp receive_message(
         %{"type" => type, "parent_tool_use_id" => parent} = message,
         %{turn: nil, wake: %{buffer: buffer} = wake} = state
       )
       when type in @sidechain and is_binary(parent) and is_list(buffer),
       do: %{state | wake: %{wake | buffer: [message | buffer]}}

  defp receive_message(%{"type" => type, "parent_tool_use_id" => parent} = message, state)
       when type in @sidechain and is_binary(parent),
       do: message(message, state)

  # The end of a subagent the user is stopping, who waits for it: no turn holds it. One
  # stopped gets no answer from Claude, so a delegated task that waited on it is told.
  defp receive_message(
         %{"type" => "system", "subtype" => "task_notification", "task_id" => task_id} = task,
         %{turn: nil} = state
       )
       when is_map_key(state.tasks, task_id) and is_map_key(state.stopping, task_id) do
    state = message(task, state)
    if task["status"] == "stopped", do: Orchestration.Delegation.work_ended(state.thread_id)
    state
  end

  # Claude has nothing left to run: a turn held for a notice's (`owing/2`) ends, as does
  # a wake that waited for one, and the notices whose turn was empty have had their answer.
  defp receive_message(
         %{"type" => "system", "subtype" => "session_state_changed", "state" => "idle"} = idle,
         state
       ) do
    case state do
      %{turn: nil, wake: %{buffer: buffer} = wake} when is_list(buffer) ->
        %{state | wake: %{wake | open: false, buffer: [idle | buffer]}}

      %{turn: nil, wake: %{}} ->
        %{state | wake: nil}

      %{turn: nil} ->
        # A notice whose turn has yet to come may have arrived as Claude went idle.
        case Enum.filter(state.notices, & &1["emptyTurn"]) do
          [] -> state
          notices -> unanswered(state, notices)
        end

      %{turn: %{held: result}} ->
        status = if state.interrupted, do: "interrupted", else: "completed"
        goal_turn_ended(state, status, nil, result["terminal_reason"])

      %{wake: %{open: true}} ->
        %{state | wake: nil}

      _ ->
        state
    end
  end

  # Claude runs one turn at a time and ends each with one `result`, so which turn a
  # result ends follows from the order: a wake Claude is running when a user's turn
  # starts ends first (`take_wake/2`), and between the MC's turns every result is a
  # wake's.
  defp receive_message(message, %{turn: nil, wake: %{buffer: buffer} = wake} = state)
       when is_list(buffer) do
    open = if result?(message), do: owed?(message), else: wake.open or wake?(message)
    %{state | wake: %{wake | open: open, buffer: [message | buffer]}}
  end

  # The rest of a wake the thread would not run (`:wake_refused`) is still that wake's,
  # as what it held was (`replay/3`), until its result ends it.
  defp receive_message(message, %{turn: nil, wake: %{buffer: nil} = wake} = state) do
    state = replay(state, wake, [message])
    if result?(message) and not owed?(message), do: %{state | wake: nil}, else: state
  end

  defp receive_message(message, %{turn: nil, wake: nil} = state) do
    cond do
      hold_notice?(state, message) ->
        if state.notices == [], do: hold_notices([message])
        %{state | notices: [message | state.notices]}

      # Of several notices that come together, Claude answers all in the last one's turn
      # and leaves the others' empty. An empty turn is no wake: the notices it leaves
      # stay held for the turn that answers them, or until Claude is idle.
      empty_turn?(message) and state.notices != [] ->
        %{state | notices: Enum.map(state.notices, &Map.put(&1, "emptyTurn", true))}

      wake?(message) or (result?(message) and state.notices != []) ->
        state = wake(state, message)
        %{state | wake: %{state.wake | buffer: [message | state.notices]}, notices: []}

      true ->
        message(message, state)
    end
  end

  # The result of the wake a user's turn took over; the user's own follows it. An
  # interrupt ends the user's turn with the first. A result naming the user's prompt
  # is Claude folding that prompt into the wake turn: the one result ends both, and
  # no other follows (Upstream #28010).
  defp receive_message(%{"type" => "result"} = result, %{wake: %{open: true}} = state)
       when not state.interrupted do
    state = %{state | wake: nil}

    case state.turn do
      %{prompt: %{} = prompt} ->
        if echoes_prompt?(result, prompt),
          do: message(result, state),
          else: state |> spent_part(result) |> answered()

      _ ->
        spent_part(state, result)
    end
  end

  # A result for a turn Claude ran by itself while the prompt waited (a resumed process
  # reporting work the last one left, a peer's message) does not end the user's turn:
  # it echoes other prompts' uuids, or comes before Claude started the prompt. What that
  # turn said joins this one, as a wake's does in `take_wake/2`; an empty one said nothing.
  defp receive_message(%{"type" => "result"} = result, %{turn: %{prompt: %{} = prompt}} = state)
       when not state.interrupted do
    if other_turn?(result, prompt) do
      Logger.info("claude result for a turn of its own: #{inspect(result["origin"])}")
      if empty_turn?(result), do: state, else: state |> spent_part(result) |> answered()
    else
      message(result, state)
    end
  end

  defp receive_message(message, state), do: message(message, state)

  # Claude Code names the prompts a turn answered (`user_message_uuids`, from 2.1.252);
  # one that names none says when it queued and started the prompt instead. The turn of
  # a resumed process's notice can end before Claude has even queued the prompt, and
  # says what it answered (`origin`).
  defp other_turn?(result, prompt) do
    case Enum.filter(
           List.wrap(result["user_message_uuids"]) ++ List.wrap(result["user_message_uuid"]),
           &is_binary/1
         ) do
      [] ->
        not prompt.started and (Map.get(prompt, :queued, false) or notice_turn?(result))

      echoed ->
        not Enum.any?([prompt.uuid | Map.get(prompt, :steers, [])], &(&1 in echoed))
    end
  end

  defp notice_turn?(result), do: match?(%{"origin" => %{"kind" => "task-notification"}}, result)

  defp result?(message), do: match?(%{"type" => "result"}, message)

  # A turn Claude ended without asking the model anything. One that failed or was cut
  # short before it could ask is no such turn: how it ended is how the work did.
  defp empty_turn?(%{"type" => "result", "num_turns" => 0} = result),
    do:
      result["result"] in [nil, ""] and not failed_result?(result) and not aborted_result?(result)

  defp empty_turn?(_message), do: false

  # Whether Claude runs, and whether a notice waits for a turn of its own: the model
  # hears of a notice in the turn's next request, and one that comes after the last
  # request gets a turn right after this one. Claude stopping a task tells the model
  # itself, and work a subagent started is the subagent's to hear of.
  defp activity(
         state,
         %{"type" => "system", "subtype" => "session_state_changed", "state" => now}
       ) do
    due = now != "idle" and match?(%{notice_due: true}, state.activity)
    %{state | activity: %{running: now != "idle", notice_due: due}}
  end

  defp activity(
         %{activity: %{}} = state,
         %{"type" => "system", "subtype" => "status", "status" => "requesting"}
       ),
       do: put_in(state.activity.notice_due, false)

  defp activity(
         %{activity: %{}} = state,
         %{"type" => "system", "subtype" => "task_notification"} = task
       ),
       do: if(own_notice?(state, task), do: put_in(state.activity.notice_due, true), else: state)

  defp activity(state, _message), do: state

  defp own_notice?(_state, %{"status" => "stopped"}), do: false
  defp own_notice?(_state, %{"ambient" => true}), do: false
  defp own_notice?(_state, %{"skip_transcript" => true}), do: false

  defp own_notice?(state, %{"task_id" => task_id}) do
    case Map.fetch(state.tasks, task_id) do
      {:ok, tool} ->
        match?(%{background: true}, state.work[tool]) and not nested?(state.work[tool])

      # A wake waiting for its run may hold the task's start.
      :error ->
        true
    end
  end

  defp nested?(work), do: Map.get(work, :nested, false)

  # The result of a turn that a notice's turn follows (`"turnOwed"`), marked as it
  # arrives since a wake's waits for its run. The run it would end is held open for that
  # turn, so a thread with an answer still to give is never seen idle between the two.
  # A turn that failed or was cut short ends its run whatever is due: that is how the
  # work ended, and a turn Claude still gives the notice is a wake of its own.
  defp owing(%{"type" => "result"} = result, %{activity: %{notice_due: true}} = state) do
    if failed_result?(result) or aborted_result?(result) or limited_compact?(result, state.turn),
      do: result,
      else: Map.put(result, "turnOwed", true)
  end

  defp owing(message, _state), do: message

  defp owed?(message), do: message["turnOwed"] == true

  defp failed_result?(result) do
    result["is_error"] == true or result["subtype"] != "success" or
      Map.has_key?(@terminal_errors, result["terminal_reason"]) or
      result["api_error_status"] in [429, 529]
  end

  defp aborted_result?(result),
    do: result["terminal_reason"] in ["aborted_streaming", "aborted_tools"]

  # Whether the turn is the user's "/compact" that a usage limit stopped: Claude ends it
  # as a success, and says the compaction failed only as it happened. Failed for any
  # other reason, the command itself still ran (Upstream #19583), but one the MC sent to an
  # idle thread failed whatever stopped it: nobody else would say so.
  defp limited_compact?(%{"local_command" => "compact"}, %{compact_error: _} = turn),
    do:
      Map.get(turn, :limits, %{}) != %{} or turn[:rate_limited] == true or
        Compact.idle?(get_in(turn, [:ids, :message]))

  defp limited_compact?(_result, _turn), do: false

  # A result keeps when it reached the MC (`"arrivedAt"`, epoch seconds): a wake's waits
  # for its run, and a cooldown it names counts from its arrival, not its replay (#1849).
  defp arrived(%{"type" => "result"} = result), do: Map.put(result, "arrivedAt", now_s())
  defp arrived(message), do: message

  # The MC's clock in epoch seconds; `:claude_clock` stands in for it in tests.
  defp now_s,
    do: (Application.get_env(:hal_c2, :claude_clock) || fn -> System.system_time(:second) end).()

  defp echoes_prompt?(result, prompt) do
    echoed = List.wrap(result["user_message_uuids"]) ++ List.wrap(result["user_message_uuid"])
    Enum.any?([prompt.uuid | Map.get(prompt, :steers, [])], &(&1 in echoed))
  end

  defp wake?(%{"type" => type}) when type in ~w(assistant user stream_event), do: true
  defp wake?(_message), do: false

  # Work the thread waits on (`hal_c2_background_wait`), a command or a subagent, that
  # ends between turns holds the thread working until Claude's turn answering it has a
  # run: its notice waits for that turn (`wake/2`), which ends the work when it replays
  # it. Ended at once, the work would leave the thread idle until the wake's run started.
  # A delegated task waits on every command and subagent, marked or not
  # (`Delegation.owed_work?/1`), so all are held for a Claude that says when no answer is
  # coming (`activity/2`).
  defp hold_notice?(state, %{"type" => "system", "subtype" => "task_notification"} = task) do
    case state.work[state.tasks[task["task_id"]] || task["tool_use_id"]] do
      %{awaited: true} -> true
      %{} -> state.activity != nil and own_notice?(state, task)
      nil -> false
    end
  end

  defp hold_notice?(_state, _message), do: false

  # A Claude that answers a notice starts within seconds; one that never does must not
  # hold the thread working for good, so the oldest notice held (`notices` has the newest
  # first) releases them all (`{:release_notices, task_id}`) unless it has gone first.
  # Whoever lets that one go and keeps others holds those anew.
  defp hold_notices([]), do: :ok

  defp hold_notices(notices) do
    hold = Application.get_env(:hal_c2, :claude_notice_hold_ms, 30_000)
    Process.send_after(self(), {:release_notices, List.last(notices)["task_id"]}, hold)
  end

  # Held notices end their work: the run that holds the thread working now is
  # another, or the work is ending anyway.
  defp release_notices(%{notices: []} = state), do: state

  defp release_notices(state),
    do:
      state.notices
      |> Enum.reverse()
      |> Enum.reduce(%{state | notices: []}, &release_notice/2)

  # Held notices no turn of Claude's will answer: their work ends, and with no run to
  # follow, a delegated task that waited on them is told here. Of a CLI that neither says
  # it is idle nor ran a turn for them nothing is known, so a task there is left to the
  # periodic check (`HalC2.Orchestration.IdleSessions`).
  defp unanswered(state, notices) do
    kept = state.notices -- notices
    hold_notices(kept)
    released = %{release_notices(%{state | notices: notices}) | notices: kept}

    if state.activity != nil or Enum.any?(notices, & &1["emptyTurn"]),
      do: Orchestration.Delegation.work_ended(state.thread_id)

    released
  end

  # A held notice released without a wake (timeout, turn start, or work ending) ends its
  # work without queuing a stale origin in `:wake_origins` for an unrelated future wake.
  defp release_notice(
         %{"type" => "system", "subtype" => "task_notification"} = task,
         state
       ) do
    state = state |> goal(task) |> task_tools(task)

    if buffered_task?(state.wake, task["task_id"]),
      do: put_in(state.wake.buffer, [task | state.wake.buffer]),
      else: task_notification(task, state, record_wake_origin?: false)
  end

  defp release_notice(notice, state), do: message(notice, state)

  # A task that starts again ended before: the notice held for it is of that end, and
  # let go later it would end the work the task does now.
  defp release_restarted(state, task_id) do
    case Enum.split_with(state.notices, &(&1["task_id"] == task_id)) do
      {[], _} ->
        state

      {ended, kept} ->
        hold_notices(kept)
        ended |> Enum.reverse() |> Enum.reduce(%{state | notices: kept}, &message/2)
    end
  end

  # Claude started a turn by itself: the thread gets a message for it, from the agent,
  # whose run (`handle_call({:start_turn, %{wake: true}})`) queues behind any other.
  defp wake(state, message) do
    {origin_run_ids, state} = resolve_wake_origins(state)

    wake = %{
      open: not result?(message) or owed?(message),
      buffer: [message],
      message_id: Entities.new_id("message"),
      origin_run_id: List.first(origin_run_ids),
      origin_run_ids: origin_run_ids
    }

    deliver_wake(state, wake)
    %{state | wake: wake}
  end

  # Asks the thread for the wake's run, off this process, since starting the run calls
  # back into it. A wake this runtime holds always has an owner that will run it or
  # refuse it (`{:wake_refused, id}`): this delivery until it lands, then the run it
  # queued, which the thread starts or cancels. A wake restored by `adopt` lost its
  # delivery with the old MC and gets this one again, with the same message id, so a
  # delivery that had landed is not sent twice (#3108).
  defp deliver_wake(state, wake) do
    runtime = self()
    id = wake.message_id

    HalC2.Orchestration.Wake.deliver(
      state.thread_id,
      %{
        "text" => "Background task completed.",
        # Its run replays what Claude already sent rather than sending this.
        "providerWake" => true,
        # What the timeline shows for it, in place of a message nobody sent
        # (apps/server ProviderContinuationService.ts).
        "notification" => %{
          "source" => %{"kind" => "background_task"},
          "outcome" => "updated",
          "summary" => "Background activity updated"
        }
      },
      instance: state.last_ids && Entities.instance(state.last_ids),
      message_id: id,
      origin_run_ids: Map.get(wake, :origin_run_ids, [wake[:origin_run_id]]),
      on_dropped: fn -> send(runtime, {:wake_refused, id}) end
    )
  end

  # A restored wake waiting for its run goes on as it would have: one the thread had
  # refused waits for the turn that runs to end (`end_turn/4`), or is refused again
  # now, between turns; any other is delivered again (`deliver_wake/2`), as a fresh wake
  # is, so its run still shows what Claude did by itself.
  defp owned_wake(%{wake: %{buffer: [_ | _], refused: true} = wake, turn: nil}),
    do: send(self(), {:wake_refused, wake.message_id})

  defp owned_wake(%{wake: %{buffer: [_ | _], refused: true}}), do: :ok
  defp owned_wake(%{wake: %{buffer: [_ | _]} = wake} = state), do: deliver_wake(state, wake)
  defp owned_wake(_state), do: :ok

  # The runs whose work a wake answers, oldest first: every held notice's (several
  # flows' tasks may end into one wake), else the next unanswered task's, else the one
  # run all background work came from, else the last run. Work the wake starts goes to
  # the first (`work_origin_run_id/1`).
  defp resolve_wake_origins(state) do
    case notice_origins(state) do
      [_ | _] = origins ->
        {origins, state}

      [] ->
        case Map.get(state, :wake_origins, []) do
          [origin | rest] when is_binary(origin) ->
            {[origin], Map.put(state, :wake_origins, rest)}

          _ ->
            {List.wrap(active_work_origin(state) || fallback_origin_run_id(state)), state}
        end
    end
  end

  defp active_work_origin(state) do
    origins =
      state.work
      |> Map.values()
      |> Enum.filter(& &1[:background])
      |> Enum.map(&work_origin/1)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    case origins do
      [single] -> single
      _ -> nil
    end
  end

  defp notice_origins(state) do
    state.notices
    |> Enum.reverse()
    |> Enum.map(fn notice ->
      tool = state.tasks[notice["task_id"]] || notice["tool_use_id"]
      work_origin(state.work[tool])
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp work_origin(%{origin_run_id: run_id}) when is_binary(run_id), do: run_id
  defp work_origin(%{sub: %{run: run_id}}) when is_binary(run_id), do: run_id
  defp work_origin(_work), do: nil

  # The run work Claude starts now came from: a wake's while its messages replay
  # (`replay/3`), the turn's, else the last run's.
  defp work_origin_run_id(state) do
    case Map.get(state, :replaying) do
      %{origin_run_id: origin} when is_binary(origin) -> origin
      _ -> (state.turn && state.turn.ids.run) || fallback_origin_run_id(state)
    end
  end

  # Handles the messages a wake held (`wake/2`) once its run will not show them: work
  # they start is the wake's (`work_origin_run_id/1`), and the tasks they end were the
  # wake's to answer, so they leave nothing in `:wake_origins` for a later wake.
  defp replay(state, wake, messages) do
    previous = Map.get(state, :replaying)
    state = Map.put(state, :replaying, %{origin_run_id: wake[:origin_run_id]})
    state = end_cut_work(state, wake, &Enum.reduce(messages, &1, fn m, s -> message(m, s) end))
    if previous, do: Map.put(state, :replaying, previous), else: Map.delete(state, :replaying)
  end

  # Replays a wake's messages with `replay`. A wake whose session stopped before its
  # messages replayed (`cut`: a new conversation's release, or the CLI's exit) started
  # its work in a process that is gone: that work ends as the rest of the session's
  # did, rather than running for good with nothing left to end it.
  defp end_cut_work(state, %{cut: status}, replay) do
    before = state.work
    state = replay.(state)

    state.work
    |> Map.keys()
    |> Enum.reject(&Map.has_key?(before, &1))
    |> Enum.reduce(state, &end_work(&2, &1, status, nil))
  end

  defp end_cut_work(state, _wake, replay), do: replay.(state)

  defp fallback_origin_run_id(state) do
    (state.last_ids && state.last_ids[:run]) || state.last_run
  end

  # A wake's run started: the messages Claude sent meanwhile are its turn's.
  defp replay_wake(state, wake, buffer) do
    state =
      end_cut_work(state, wake, &Enum.reduce(buffer, &1, fn m, s -> receive_message(m, s) end))

    # Replayed to its end, or Claude is still at it; a wake a user's turn took over
    # (`take_wake/2`) leaves its run nothing to show.
    cond do
      state.turn == nil ->
        state

      state.session == nil and (wake.open or buffer != []) ->
        # Why its session ended, when it ended while the wake waited.
        failure = wake[:failure] || UserFacingErrors.turn_failure(:event_stream)
        end_turn(state, "failed", failure)

      wake.open ->
        state

      true ->
        end_turn(state, "completed", nil)
    end
  end

  defp drop_wake(state, wake, buffer, last_ids) do
    if wake.open and state.session != nil, do: ask_interrupt(state.session)

    state = %{
      state
      | turn: nil,
        last_ids: last_ids,
        wake: if(wake.open, do: %{wake | buffer: nil})
    }

    replay(state, wake, buffer)
  end

  # A user's turn that starts while Claude runs a wake takes it over: what the wake said
  # so far joins the turn, and the message steers it, so the wake's `result` comes
  # before the turn's own instead of the two being one (`receive_message/2`). A new
  # process (`session` was another) ended the wake. A wake that already ended keeps
  # its messages for its own run.
  defp take_wake(%{wake: %{open: true} = wake} = state, session) do
    {results, messages} = Enum.split_with(Enum.reverse(wake.buffer || []), &result?/1)
    state = replay(%{state | wake: nil}, wake, messages)
    state = Enum.reduce(results, state, &spent_part(&2, &1))

    if state.session == session,
      do: {%{state | wake: %{open: true, buffer: []}}, [priority: "now"]},
      else: {state, []}
  end

  defp take_wake(state, _session), do: {state, []}

  # Every message of Claude's the thread handles, between turns or in one: what it says
  # of the goal (`goal/2`), then the rest.
  defp message(message, state) do
    state = state |> goal(message) |> task_tools(message) |> renamed(message) |> wakeup(message)
    claude_message(message, state)
  end

  # The user's `/rename` titles the thread as Claude titled the session (upstream #36879).
  # The session has that title already, so the next turn does not send it back
  # (`name_session/1`).
  defp renamed(
         state,
         %{"type" => "system", "subtype" => "session_title_changed", "title" => title}
       )
       when is_binary(title),
       do: %{state | session_title: non_empty(title, nil)}

  defp renamed(
         %{session_title: title} = state,
         %{"type" => "result", "subtype" => "success", "local_command" => "rename"} = result
       )
       when is_binary(title) do
    if result["is_error"] == true do
      state
    else
      commit(state, fn stream ->
        [
          Orchestration.upsert(stream, "thread", state.thread_id, fn
            %{"title" => ^title} = thread ->
              thread

            thread ->
              Entities.with_title(thread, %{
                "title" => title,
                "titleRegeneration" => nil,
                "updatedAt" => Entities.now()
              })
          end)
        ]
      end)

      %{state | title: title, session_title: nil}
    end
  end

  defp renamed(state, _message), do: state

  # `ScheduleWakeup` starts no background task: its result is the only sign that Claude
  # will start a turn by itself, and Claude keeps one wakeup per session, which a later
  # call replaces and `stop: true` ends (`scheduledFor` 0). Until then the thread is
  # Working (upstream #23648). The turn it starts holds the thread itself, so the wakeup
  # goes with that turn's result.
  #
  # Claude fires one up to a minute early, before the time it rounded to the minute; the
  # rest of the margin is slack. A turn Claude starts by itself within it is the wakeup's
  # unless its result says a task's end started it.
  @wakeup_margin_ms 120_000

  defp wakeup(state, %{
         "type" => "user",
         "parent_tool_use_id" => parent,
         "tool_use_result" => %{"scheduledFor" => _}
       })
       when is_binary(parent),
       do: state

  defp wakeup(state, %{"type" => "user", "tool_use_result" => %{"scheduledFor" => at}})
       when is_number(at),
       do: put_wakeup(state, if(at > 0, do: %{at: at, firing: nil}))

  defp wakeup(%{wakeup: %{at: at}} = state, %{"type" => "system", "subtype" => "init"}) do
    now = now_s() * 1000
    own? = state.turn == nil or Map.get(state.turn, :wake) == true

    firing =
      cond do
        now >= at -> :due
        own? and now >= at - @wakeup_margin_ms -> :early
        true -> nil
      end

    put_in(state.wakeup.firing, firing)
  end

  defp wakeup(%{wakeup: %{firing: firing}} = state, %{"type" => "result"} = result)
       when firing != nil do
    if firing == :early and notice_turn?(result),
      do: put_in(state.wakeup.firing, nil),
      else: put_wakeup(state, nil)
  end

  defp wakeup(state, _message), do: state

  defp put_wakeup(state, wakeup) do
    ids = (state.turn && state.turn.ids) || state.last_ids

    if ids != nil and state[:wakeup] == nil != (wakeup == nil) do
      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "provider-thread",
            ids.provider_thread,
            &BackgroundWork.put_wakeup(&1, wakeup != nil)
          )
        ]
      end)
    end

    Map.put(state, :wakeup, wakeup)
  end

  defp claude_message(%{"type" => type, "parent_tool_use_id" => parent} = message, state)
       when type in @sidechain and is_binary(parent),
       do: sidechain(message, parent, state)

  # Claude says it started, or finished, the turn's prompt. One it finishes without
  # starting gets no turn and no result (Upstream #16897), so the turn fails.
  defp claude_message(
         %{"type" => "command_lifecycle", "command_uuid" => uuid, "state" => lifecycle},
         %{turn: %{prompt: %{uuid: uuid} = prompt}} = state
       ) do
    case lifecycle do
      "queued" ->
        put_in(state.turn.prompt, Map.put(prompt, :queued, true))

      # Claude took the prompt.
      "started" ->
        commit(state, &confirmed(&1, state.turn.ids))
        put_in(state.turn.prompt, %{prompt | started: true})

      # Claude ended the prompt without running it; a cancelled one is a stop, which
      # settles the turn itself.
      ended when ended in ["completed", "discarded", "refused"] and not prompt.started ->
        end_turn(
          state,
          "failed",
          "Claude acknowledged the message but never started a turn for it.",
          # The process and the work it runs in the background are untouched. With
          # nothing else in the run answered, no answer is coming, which the run
          # records (`Handoff.room/3`).
          keep_background: true,
          never_started: answerless?(state)
        )

      _ ->
        state
    end
  end

  # Claude took in a steer that waited for its next tool boundary: the compaction it is
  # at gives way to it, as to the user's (#2966).
  defp claude_message(
         %{"type" => "command_lifecycle", "command_uuid" => uuid, "state" => "started"},
         %{turn: %{compacting: native, prompt: %{steers: steers}}} = state
       )
       when is_binary(native) do
    if uuid in steers, do: put_in(state.turn[:compaction_cut], true), else: state
  end

  defp claude_message(%{"type" => "command_lifecycle"}, state), do: state

  defp claude_message(%{"type" => "rate_limit_event", "rate_limit_info" => %{} = info}, state) do
    # `with_ids/1` recovers the latest turn's ids when this runtime has not
    # run one, so between-turns quota joins that turn's instance too.
    state = state |> with_ids() |> with_usage_instance()

    # A sandboxed review's quota is its sandbox key's (#1412), not this machine's account.
    if not sandboxed?(state),
      do: HalC2.ProviderUsageLimits.claude_event(usage_instance(state), info)

    rate_limit(info, state)
  end

  # Background work reports its progress and end after its turn is over. A task whose
  # start still waits with an ended wake for its run (`take_wake/2`) ends after that
  # start, when the run replays it, rather than before this runtime knows it
  # (Upstream #23561).
  defp claude_message(%{"type" => "system", "subtype" => "task_notification"} = task, state) do
    if buffered_task?(state.wake, task["task_id"]),
      do: put_in(state.wake.buffer, [task | state.wake.buffer]),
      else: task_notification(task, state)
  end

  # A task Claude started without telling this runtime (between turns, or before it
  # was upgraded to record them) is recorded on its first progress. Progress for a
  # task that already ended is late and does not reopen it.
  defp claude_message(%{"type" => "system", "subtype" => "task_progress"} = task, state) do
    if MapSet.member?(Map.get(state, :finished_tasks, MapSet.new()), task["task_id"]) do
      state
    else
      task_progress(task, state)
    end
  end

  defp claude_message(
         %{
           "type" => "system",
           "subtype" => "task_updated",
           "patch" => %{"is_backgrounded" => true}
         } =
           task,
         state
       ) do
    case state.work[state.tasks[task["task_id"]]] do
      nil -> state
      work -> put_in(state.work[state.tasks[task["task_id"]]], %{work | background: true})
    end
  end

  # Claude starts tasks between turns too: in the turn a task notification wakes it
  # for, or resuming a subagent (SendMessage). A start it replays keeps its uuid, where
  # a resume has one of its own, so a subagent that finished since does not run again.
  defp claude_message(%{"type" => "system", "subtype" => "task_started"} = task, state) do
    seen = Map.get(state, :started_frames, MapSet.new())

    case task["uuid"] do
      nil ->
        task_started(state, task)

      uuid ->
        if MapSet.member?(seen, uuid),
          do: state,
          else: state |> Map.put(:started_frames, MapSet.put(seen, uuid)) |> task_started(task)
    end
  end

  # Between turns, a wake the thread would not run (`wake/2`) records only the work
  # Claude starts: its subagents and background commands, and their launches' results.
  defp claude_message(
         %{"type" => "assistant", "message" => %{"content" => content}},
         %{turn: nil} = state
       )
       when is_list(content) do
    case with_ids(state) do
      %{last_ids: nil} = state ->
        state

      state ->
        state = %{state | turn: %{ids: state.last_ids}}

        content
        |> Enum.filter(&background_launch?/1)
        |> Enum.reduce(state, &assistant_block(&1, nil, nil, &2))
        |> Map.put(:turn, nil)
    end
  end

  defp claude_message(
         %{"type" => "user", "message" => %{"content" => content}} = message,
         %{turn: nil} = state
       )
       when is_list(content) do
    Enum.reduce(content, workflow_launched(state, content, message), fn
      %{"type" => "tool_result", "tool_use_id" => tool_id} = result, state
      when is_map_key(state.work, tool_id) ->
        tool_result(state, tool_id, result)

      _, state ->
        state
    end)
  end

  defp claude_message(_message, %{turn: nil} = state), do: state

  defp claude_message(
         %{"type" => "system", "subtype" => "init", "session_id" => session_id} = message,
         state
       ) do
    ids = state.turn.ids
    # The model the CLI resolved its `--model` to, and the Claude Code that runs.
    state =
      state
      |> AppliedModel.record(message["model"])
      |> Map.put(:claude_code_version, message["claude_code_version"])

    if session_id != state.session_id do
      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "provider-thread",
            ids.provider_thread,
            &Map.put(&1, "nativeThreadRef", Entities.provider_ref(session_id, "claudeAgent"))
          )
        ]
      end)
    end

    state = copied(state, session_id)
    # `/clear` left what the conversation held behind with its session.
    cleared? = turn_session(state.turn) not in [nil, session_id]
    state = %{state | session_id: session_id, turn: left_session(state.turn, session_id)}
    if cleared?, do: emptied(state), else: state
  end

  # An answer is under way from its first partial message: should the prompt end
  # unstarted first, its size is still never reported (`answerless?/1`).
  defp claude_message(%{"type" => "stream_event", "event" => event}, state),
    do: event |> stream_event(answered(state)) |> reply_ended(event)

  defp claude_message(
         %{"type" => "assistant", "message" => %{"id" => id, "content" => content}} = message,
         state
       ) do
    # The last assistant message is where a rollback to this turn resumes. Once Claude
    # writes, the turn no longer sits where it resumed the conversation (`kept_head/3`).
    state = answered(state)

    state =
      if uuid = message["uuid"],
        do: update_in(state.turn, &(&1 |> Map.put(:head, uuid) |> Map.delete(:resumed_at))),
        else: state

    # The model that answered: a fallback Claude took shows here. A subagent's is its own.
    state =
      with nil <- message["parent_tool_use_id"],
           model when model != "<synthetic>" <- get_in(message, ["message", "model"]) do
        AppliedModel.record(state, model)
      else
        _ -> state
      end

    # The context meter reads the last request's usage, not the turn's total.
    state =
      with nil <- message["parent_tool_use_id"],
           %{} = usage <- get_in(message, ["message", "usage"]) do
        state = spent(state, id, usage)
        turn = Map.merge(state.turn, %{last_usage: usage, usage_message: id, compacted: false})
        %{state | turn: turn}
      else
        _ -> state
      end

    # A signed-out CLI answers with an auth error; the turn fails with how to sign in.
    state =
      if message["error"] == "authentication_failed" and message["parent_tool_use_id"] == nil and
           state.turn != nil,
         do: put_in(state.turn[:auth_failure], signed_out_message(state.turn)),
         else: state

    # An answer Claude could not give for a usage limit ends the turn as one, in
    # its words ("You've hit your weekly limit · resets …").
    state =
      if message["error"] == "rate_limit" and message["parent_tool_use_id"] == nil and
           state.turn != nil,
         do:
           state
           |> put_in([:turn, :rate_limited], true)
           |> put_in([:turn, :limit_text], answer_text(content))
           |> embedded_limit(message),
         else: state

    # An answer after a retry means the request went through; the `<synthetic>` answer
    # Claude Code writes for a failed request does not (upstream #29208).
    synthetic? = get_in(message, ["message", "model"]) == "<synthetic>"
    state = if synthetic?, do: state, else: recover_retry(state)

    # The thread shows a goal set or cleared as its state, so Claude's word on it is no
    # reply (upstream #25426). The turn's result says it again (`result_answer/2`).
    echoed = if state.turn && synthetic?, do: goal_echo(message)
    state = if echoed, do: noticed(state, echoed), else: state
    content = if echoed, do: [], else: content

    {blocks, placed} = placed(state.placed, id, with_presentation(content, message))

    write = fn state ->
      model = get_in(message, ["message", "model"])

      Enum.reduce(blocks, flush(%{state | placed: placed}), fn {block, index}, state ->
        state = said_before_tool(state, block, id, model)
        block |> assistant_block(id, index, state) |> thought(block, id, index)
      end)
    end

    if(synthetic?, do: holding_retry(state, write), else: write.(state))
    |> Map.put(:blocks, %{})
    |> reply_at(if(synthetic?, do: nil, else: List.last(blocks)), id)
  end

  defp claude_message(%{"type" => "user", "message" => %{"content" => content}} = message, state)
       when is_list(content) do
    state = workflow_launched(state, content, message)

    state =
      Enum.reduce(content, moved_to_background(state, content, message["tool_use_result"]), fn
        %{"type" => "tool_result", "tool_use_id" => tool_id} = result, state ->
          tool_result(state, tool_id, result)

        _, state ->
          state
      end)

    web_results(state, content, message["tool_use_result"])
  end

  # Claude started compacting the conversation: the timeline marks it while it runs
  # (Upstream #15631), and the turn remembers it (`turn.compacting`, the item's native
  # key) until Claude ends it, so the end lands on the same item.
  defp claude_message(
         %{"type" => "system", "subtype" => "status", "status" => "compacting"} = message,
         %{turn: turn} = state
       )
       when turn != nil do
    if turn[:compacting] do
      state
    else
      native = message["uuid"] || "compaction:#{turn.ids.provider_turn}"

      state
      |> flush()
      |> ensure_item(native, :compaction, %{
        "driver" => "claudeAgent",
        "title" => Compact.title(turn.ids[:message], :running)
      })
      |> put_in([:turn, :compacting], native)
    end
  end

  # Claude ended the compaction it was at without compacting. It reports one it gave
  # up because the user steered or stopped the turn as failed ("API Error: Request
  # was aborted."), which is only a stop (Upstream #33291).
  defp claude_message(
         %{"type" => "system", "subtype" => "status", "compact_result" => "failed"} = message,
         %{turn: %{compacting: native}} = state
       )
       when is_binary(native) do
    {status, title, reason} =
      if state.turn[:compaction_cut] == true or state.interrupted == true,
        do: {"cancelled", "Context compaction stopped", nil},
        else: {"failed", "Context compaction failed", message["compact_error"]}

    state
    |> flush()
    |> finish_item(native, status, fn item ->
      item = Map.put(item, "title", title)
      if is_binary(reason) and reason != "", do: Map.put(item, "summary", reason), else: item
    end)
    |> end_compaction()
    |> then(&if(status == "failed", do: compact_error(&1, message), else: &1))
  end

  # A compaction refused before Claude showed itself compacting has no marker to end.
  defp claude_message(
         %{"type" => "system", "subtype" => "status", "compact_result" => "failed"} = message,
         %{turn: %{}} = state
       ),
       do: compact_error(state, message)

  # Claude compacted the conversation: the timeline says so, on the marker it showed
  # while compacting, and the context meter takes the size Claude reports for what
  # is left.
  defp claude_message(
         %{"type" => "system", "subtype" => "compact_boundary"} = message,
         %{turn: turn} = state
       )
       when turn != nil do
    meta = message["compact_metadata"] || %{}
    native = turn[:compacting] || message["uuid"] || "compaction:#{turn.ids.provider_turn}"
    count = fn key -> if is_number(meta[key]) and meta[key] > 0, do: round(meta[key]) end
    before = count.("pre_tokens")
    left = count.("post_tokens")

    fields =
      %{"driver" => "claudeAgent", "title" => Compact.title(turn.ids[:message], :completed)}
      |> then(&if(before, do: Map.put(&1, "beforeTokenCount", before), else: &1))
      |> then(&if(left, do: Map.put(&1, "afterTokenCount", left), else: &1))

    state =
      state
      |> flush()
      |> ensure_item(native, :compaction, fields)
      |> finish_item(native, "completed", &Map.merge(&1, fields))

    if left do
      usage = %{"usedTokens" => left, "updatedAt" => Entities.now()}

      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "provider-turn",
            turn.ids.provider_turn,
            &Map.put(&1, "tokenUsage", usage)
          )
        ]
      end)
    end

    # The usage above stands until a post-compaction request reports its own.
    state = update_in(state.turn, &Map.merge(&1, %{last_usage: nil, usage_message: nil}))

    # The boundary is where this turn leaves the conversation: a turn Claude
    # only compacted in has no assistant message to resume at, so without this
    # a rollback to it has no recorded point and is refused.
    state =
      if is_binary(message["uuid"]),
        do:
          update_in(
            state.turn,
            &(&1 |> Map.put(:head, message["uuid"]) |> Map.delete(:resumed_at))
          ),
        else: state

    # One that says which messages it kept may have kept any of the files.
    state =
      if meta["preserved_segment"] || meta["preserved_messages"],
        do: state,
        else: emptied(state)

    end_compaction(put_in(state.turn[:compacted], true))
  end

  # The part of a steered turn that the new message cut short; the turn goes on. Each of
  # several quick steers can cut one.
  defp claude_message(
         %{"type" => "result", "terminal_reason" => reason} = result,
         %{steered: cuts} = state
       )
       when reason in ["aborted_streaming", "aborted_tools"] and cuts > 0 and
              not state.interrupted,
       do: %{(state |> cut_reply(reason) |> spent_part(result)) | steered: cuts - 1}

  # Claude changed model rather than answer on the refused one: its own notice is
  # shown and the turn carries on.
  defp claude_message(
         %{"type" => "system", "subtype" => "model_refusal_fallback"} = message,
         %{turn: turn} = state
       )
       when turn != nil,
       do: notice(state, message, "model-fallback", "Claude switched models after a refusal.")

  # What a plugin's Stop hook reports in passing: Claude Code 2.1.303 sends its
  # `systemMessage` as a notice that starts "Stop says: " after every turn (upstream
  # #22964). A hook that warns, or stops Claude going on, is shown below.
  defp claude_message(
         %{
           "type" => "system",
           "subtype" => "informational",
           "level" => "notice",
           "content" => "Stop says: " <> _
         } = message,
         state
       )
       when not is_map_key(message, "prevent_continuation") or
              :erlang.map_get("prevent_continuation", message) != true,
       do: state

  # The MC's own Stop hook held the goal (`goal_held`): nothing to warn of.
  defp claude_message(
         %{"type" => "system", "subtype" => "informational", "prevent_continuation" => true},
         %{goal_held: true} = state
       ),
       do: state

  # Claude's notices above info level, such as a hook's reason for blocking the prompt
  # (Upstream #21231). Info-level ones are for the transcript only.
  defp claude_message(
         %{"type" => "system", "subtype" => "informational", "level" => level, "content" => text} =
           message,
         %{turn: turn} = state
       )
       when turn != nil and level != "info" and is_binary(text) and text != "",
       do: notice(state, message, "notice", text)

  # A mod holds the turn on its terminal pane, which only Claude Code's own terminal can
  # show and nobody here can answer (upstream #24320). The turn fails saying so and its
  # process stops: the held call is never answered for the user, and the next message
  # resumes the conversation in a new one. A pane that only shows something asks no focus.
  defp claude_message(
         %{"type" => "system", "subtype" => "ui_panes", "focus_requested_id" => id} = message,
         %{turn: turn, session: session, interrupted: false} = state
       )
       when turn != nil and session != nil and is_binary(id) do
    pane = Enum.find(List.wrap(message["panes"]), %{}, &match?(%{"id" => ^id}, &1))

    state =
      end_turn(state, "failed", %{
        "class" => "provider_error",
        "code" => "claude_mod_ui_unsupported",
        "message" =>
          "The Claude Code mod \"#{pane["plugin"] || id}\" is waiting for input in its terminal " <>
            "pane, which HAL-C2 cannot show. Disable the mod for sessions run from HAL-C2, or " <>
            "run the task in the Claude Code terminal."
      })

    GenServer.stop(session)
    %{state | session: nil, permission_mode: nil}
  end

  # Claude is retrying a failed API request: one work-log entry for the turn, which
  # every later attempt of that request updates.
  defp claude_message(
         %{"type" => "system", "subtype" => "api_retry"} = message,
         %{turn: turn} = state
       )
       when turn != nil,
       do: retry_item(state, message)

  # A notice's turn follows (`owing/2`): the run stays open for it, and ends with that
  # turn's result or when Claude is idle.
  defp claude_message(%{"turnOwed" => true} = result, %{interrupted: false} = state) do
    state = %{state | steered: 0}

    if empty_turn?(result) do
      update_in(state.turn, &Map.put_new(&1, :held, result))
    else
      state = state |> spent_part(result, :last) |> record_usage(result) |> result_answer(result)

      # The turn that follows uses the context anew, and may say so only in its result.
      held = %{
        held: result,
        held_items: Map.keys(state.items),
        last_usage: nil,
        usage_message: nil,
        compacted: false
      }

      update_in(state.turn, &Map.merge(&1, held))
    end
  end

  defp claude_message(%{"type" => "result"} = result, state) do
    state = %{state | steered: 0}
    reason = result["terminal_reason"]
    failed? = failed_result?(result)
    compact? = not failed? and limited_compact?(result, state.turn)

    limit =
      cond do
        failed? -> failure(result, state.turn, state[:claude_code_version])
        compact? -> compact_failure(result, state.turn, state[:claude_code_version])
        true -> nil
      end

    status =
      cond do
        # A limit that lands as the user stops the run still leaves the thread limited,
        # for the user to resume; `TurnWriter` keeps it from resuming on its own. A stop
        # that cut the run short is only a stop, whatever limit came before it.
        state.interrupted and limit["class"] == "usage_limit" -> "failed"
        state.interrupted or aborted_result?(result) -> "interrupted"
        failed? or compact? -> "failed"
        true -> "completed"
      end

    state = state |> spend(result, :last) |> record_usage(result)

    # A turn Claude answered only in its result shows that as the answer.
    state = if status == "completed", do: result_answer(state, result), else: state

    failure =
      cond do
        status != "failed" ->
          nil

        # Claude labels a 403 an authentication failure too, but its reason is not a sign-in problem.
        state.turn[:auth_failure] && result["api_error_status"] in [nil, 401] ->
          auth_failure(state.turn[:auth_failure], result)

        true ->
          limit
      end

    goal_turn_ended(state, status, failure, reason)
  end

  defp claude_message(_message, state), do: state

  # The compaction Claude was at has ended, compacted or not.
  defp end_compaction(state),
    do: update_in(state.turn, &Map.drop(&1, [:compacting, :compaction_cut, :compact_error]))

  # The turn's compaction failed, in Claude's words, for the result of a "/compact"
  # (`limited_compact?/2`).
  defp compact_error(state, message),
    do: put_in(state.turn[:compact_error], non_empty(message["compact_error"], nil))

  # The result calls the turn completed: only the limit says how it ended.
  defp compact_failure(result, turn, version) do
    failure = failure(Map.delete(result, "terminal_reason"), turn, version)

    %{
      failure
      | "message" => turn.compact_error || failure["message"],
        "code" => "compaction_failed"
    }
  end

  # A foreground command that outlived its timeout goes on in the background: its result
  # names the task it became (`tool_use_result.backgroundTaskId`), and the command is
  # background work from then on, as a `run_in_background` launch is (#1507). Claude's
  # `task_updated` for the move names only the task, which a foreground command's start
  # left unmapped, and may come either side of the result.
  defp moved_to_background(state, [%{"type" => "tool_result", "tool_use_id" => tool}], %{
         "backgroundTaskId" => task_id
       })
       when is_binary(task_id) and task_id != "" do
    cond do
      state.work[tool] ->
        %{state | tasks: Map.put(state.tasks, task_id, tool)}

      match?(%{kind: :command}, state.items[tool]) ->
        work = %{sub: nil, item: nil, background: true, origin_run_id: work_origin_run_id(state)}

        %{
          state
          | work: Map.put(state.work, tool, work),
            tasks: Map.put(state.tasks, task_id, tool)
        }

      true ->
        state
    end
  end

  defp moved_to_background(state, _content, _result), do: state

  # --- the goal (`/goal`) ---------------------------------------------------------------
  # In SDK mode Claude reports its goal only in the transcript: a synthetic answer to
  # `/goal` names it ("Goal set: …", "Goal active: … (N turns)", "Goal cleared: …"), and
  # each check that found it unmet comes back as Stop hook feedback. The thread shows it
  # as the provider thread's `goal`: `%{"objective", "status", "checks", "lastCheck"}`
  # (Upstream #15592).

  @goal_active ~r/^Goal active: (.+?) \((?:not yet evaluated|(\d+) turns?)\)/s

  defp goal(state, %{"parent_tool_use_id" => parent}) when is_binary(parent), do: state

  defp goal(state, %{"type" => "assistant", "message" => %{"model" => "<synthetic>"} = said}) do
    case said["content"] |> result_text() |> String.trim() |> goal_said(state.goal) do
      :unchanged -> state
      goal -> put_goal(state, goal)
    end
  end

  # Claude worked on the goal in this turn, so the turn's end is its check.
  defp goal(%{goal: %{"status" => "active"}} = state, %{"type" => "assistant"}),
    do: %{state | goal_checked: true}

  defp goal(
         %{goal: %{"objective" => objective} = goal} = state,
         %{"type" => "user", "isSynthetic" => true, "message" => %{"content" => content}}
       ) do
    case result_text(content) do
      "Stop hook feedback:\n[" <> rest ->
        case String.split(rest, "]: ", parts: 2) do
          [^objective, reason] ->
            put_goal(
              state,
              %{
                goal
                | "status" => "active",
                  "checks" => (goal["checks"] || 0) + 1
              }
              |> Map.put("lastCheck", String.trim(reason))
            )

          _ ->
            state
        end

      _ ->
        state
    end
  end

  defp goal(state, _message), do: state

  # Claude 5 keeps its todos with task tools (TaskCreate, TaskUpdate and TaskList, in
  # place of TodoWrite), which edit one list per session across turns, its subagents'
  # calls included (Upstream #14964, #20985). The thread's task list is that list, one
  # per turn, updated in place. A call that failed or never ran changed nothing.
  defp task_tools(state, %{"type" => "assistant", "message" => %{"content" => content}})
       when is_list(content) do
    Enum.reduce(content, state, fn
      %{"type" => "tool_use", "id" => id, "name" => name} = block, state
      when name in @task_tools ->
        put_in(state.task_calls[id], {name, block["input"] || %{}})

      _block, state ->
        state
    end)
  end

  defp task_tools(state, %{"type" => "user", "message" => %{"content" => content}} = message)
       when is_list(content) do
    Enum.reduce(content, state, fn
      %{"type" => "tool_result", "tool_use_id" => id} = result, state
      when is_map_key(state.task_calls, id) ->
        {{name, input}, calls} = Map.pop(state.task_calls, id)
        state = %{state | task_calls: calls}

        if result_status(result) == "completed",
          do: task_changed(state, name, input, task_output(message, result)),
          else: state

      _block, state ->
        state
    end)
  end

  defp task_tools(state, _message), do: state

  # The call's structured result, or its text when there is none (a subagent's).
  defp task_output(%{"tool_use_result" => output}, _result) when is_map(output), do: output
  defp task_output(_message, result), do: result_text(result["content"])

  defp task_changed(%{turn: nil} = state, _name, _input, _output), do: state

  defp task_changed(state, name, input, output) do
    list_id = task_list_id(state)

    {known, tasks} =
      case state.task_list do
        {^list_id, tasks} -> {true, tasks}
        _ -> {false, []}
      end

    # A structured TaskList is the whole list. Any other change after a restart (or
    # by a subagent, whose TaskList is only text) starts from the list Claude keeps,
    # read once (Upstream #18398).
    stored =
      if not known and not (name == "TaskList" and is_list(task_field(output, "tasks"))),
        do: stored_tasks(state, list_id)

    case apply_task_tool(stored || tasks, name, input, output) || stored do
      nil ->
        %{state | task_list: {list_id, tasks}}

      tasks ->
        state = %{state | task_list: {list_id, tasks}}

        steps =
          for {id, step} <- tasks, do: Map.put(step, "id", "task-#{id}")

        write_todo(state, "tasks:#{state.turn.ids.run}", steps)
    end
  end

  # Claude names the list after the session, or CLAUDE_CODE_TASK_LIST_ID when set. A
  # sandboxed review's Claude has none of this machine's variables (#1412).
  defp task_list_id(%{turn: %{sandbox: true}} = state), do: state.session_id
  defp task_list_id(%{turn: %{review_sandbox: true}} = state), do: state.session_id

  defp task_list_id(state) do
    instance = Entities.instance(state.turn.ids)

    custom =
      [HalC2.Settings.instance_env(instance)["CLAUDE_CODE_TASK_LIST_ID"]] ++
        [System.get_env("CLAUDE_CODE_TASK_LIST_ID")]

    Enum.find_value(custom, fn
      value when is_binary(value) -> if String.trim(value) != "", do: String.trim(value)
      _ -> nil
    end) || state.session_id
  end

  # The tasks Claude saved under `<config dir>/tasks/<list id>/<n>.json`, in order; nil
  # when they cannot be read. The format is Claude's own and undocumented, so this is
  # best effort, and Claude's internal tasks are not the user's.
  defp stored_tasks(_state, nil), do: nil
  # A sandboxed review's are in its sandbox.
  defp stored_tasks(%{turn: %{sandbox: true}}, _list_id), do: nil
  defp stored_tasks(%{turn: %{review_sandbox: true}}, _list_id), do: nil

  # Reads only `<n>.json` files in Claude's own tasks folder; the list id is reduced to
  # `[a-zA-Z0-9_-]` first, so it cannot leave that folder.
  # sobelow_skip ["Traversal.FileModule"]
  defp stored_tasks(state, list_id) do
    instance = Entities.instance(state.turn.ids)

    dir =
      Path.join([Provider.config_dir(instance, state.turn[:cwd]), "tasks", sanitized(list_id)])

    with {:ok, names} <- File.ls(dir) do
      names
      |> Enum.filter(&Regex.match?(~r/^\d+\.json$/, &1))
      |> Enum.sort_by(&String.to_integer(Path.rootname(&1)))
      |> Enum.flat_map(fn name ->
        with {:ok, text} <- File.read(Path.join(dir, name)),
             {:ok, %{"id" => id, "subject" => subject} = task} <- JSON.decode(text),
             false <- get_in(task, ["metadata", "_internal"]) not in [nil, false],
             id when id != "" <- task_text(id),
             text when text != "" <- task_text(subject),
             status when status != nil <- task_status(task["status"]) do
          [{id, %{"text" => text, "status" => status}}]
        else
          _ -> []
        end
      end)
    else
      _ -> nil
    end
  end

  defp sanitized(list_id), do: String.replace(list_id, ~r/[^a-zA-Z0-9_-]/, "-")

  # The list after a finished task call, or nil when it leaves the list as it was:
  # TaskList replaces it, TaskCreate adds the task under the id Claude gave it, and
  # TaskUpdate changes one it knows (a `deleted` status removes it).
  defp apply_task_tool(tasks, "TaskList", _input, output) do
    case task_field(output, "tasks") do
      listed when is_list(listed) ->
        listed =
          for task <- listed,
              id = task_text(task_field(task, "id")),
              text = task_text(task_field(task, "subject")),
              status = task_status(task_field(task, "status")),
              id != "" and text != "" and status != nil,
              do: {id, %{"text" => text, "status" => status}}

        if listed == [] and tasks == [], do: nil, else: listed

      _ ->
        nil
    end
  end

  defp apply_task_tool(tasks, "TaskCreate", input, output) do
    # A subagent's result is only the text "Task #3 created successfully: <subject>".
    {text_id, text_subject} =
      case is_binary(output) && Regex.run(~r/^Task #(\S+) created successfully: (.+)$/s, output) do
        [_, id, subject] -> {id, subject}
        _ -> {nil, nil}
      end

    created = task_field(output, "task")
    id = first_text([task_field(created, "id"), text_id])
    text = first_text([task_field(created, "subject"), text_subject, input["subject"]])

    if id && text,
      do: List.keystore(tasks, id, 0, {id, %{"text" => text, "status" => "pending"}})
  end

  defp apply_task_tool(tasks, "TaskUpdate", input, output) do
    failed? =
      task_field(output, "success") == false or
        (is_binary(output) and not String.starts_with?(output, "Updated task #"))

    id = first_text([input["taskId"], task_field(output, "taskId")])

    with false <- failed?,
         {^id, step} <- id && List.keyfind(tasks, id, 0) do
      if input["status"] == "deleted" do
        List.keydelete(tasks, id, 0)
      else
        next = %{
          "text" => first_text([input["subject"]]) || step["text"],
          "status" => task_status(input["status"]) || step["status"]
        }

        if next != step, do: List.keyreplace(tasks, id, 0, {id, next})
      end
    else
      _ -> nil
    end
  end

  defp task_field(value, key) when is_map(value), do: value[key]
  defp task_field(_value, _key), do: nil

  defp task_text(value) when is_binary(value), do: String.trim(value)
  defp task_text(value) when is_integer(value), do: Integer.to_string(value)
  defp task_text(_value), do: ""

  defp first_text(values),
    do: Enum.find_value(values, fn value -> if task_text(value) != "", do: task_text(value) end)

  defp task_status("pending"), do: "pending"
  defp task_status("in_progress"), do: "running"
  defp task_status("completed"), do: "completed"
  defp task_status(_status), do: nil

  defp goal_said("Goal set: " <> objective, _goal) do
    case String.trim(objective) do
      "" -> :unchanged
      objective -> %{"objective" => objective, "status" => "active", "checks" => 0}
    end
  end

  defp goal_said("Goal cleared: " <> _, _goal), do: nil
  defp goal_said("No goal set" <> _, _goal), do: nil

  defp goal_said(text, goal) do
    case Regex.run(@goal_active, text) do
      [_, objective | turns] ->
        checks = with [n] when n != "" <- turns, do: String.to_integer(n), else: (_ -> 0)
        kept = if goal && goal["objective"] == objective, do: goal, else: %{}
        Map.merge(kept, %{"objective" => objective, "status" => "active", "checks" => checks})

      nil ->
        :unchanged
    end
  end

  # What Claude says as it sets or clears a goal, or nil. "No goal set", to a command with
  # nothing to act on, is an answer.
  defp goal_echo(%{"parent_tool_use_id" => parent}) when is_binary(parent), do: nil

  defp goal_echo(%{"message" => %{"content" => content}}) do
    text = content |> result_text() |> String.trim()
    if String.starts_with?(text, ["Goal set: ", "Goal cleared: "]), do: text
  end

  # Claude ends a turn by itself while a goal is set only once the goal's check passed,
  # so a turn that ended normally after Claude worked on the goal met it. Claude defers
  # the check while background work runs: with any left, the goal is still active
  # (Upstream #16598). A hook that stopped the turn gives another reason.
  defp goal_met(
         %{goal: %{"status" => "active"} = goal, goal_checked: true} = state,
         status,
         reason
       )
       when status == "completed" and reason in [nil, "completed"] do
    state = %{state | goal_checked: false}

    if Enum.any?(Map.values(state.work), & &1.background),
      do: state,
      else: put_goal(state, goal |> Map.put("status", "complete") |> Map.delete("lastCheck"))
  end

  defp goal_met(state, _status, _reason), do: %{state | goal_checked: false}

  # Ends the turn, its goal met, or held by the MC's own Stop hook (`:stop_hook`). Another
  # hook that stops Claude gives the same reason, and its goal is not the MC's to resume.
  # The hold stays through turns Claude does not check its goal in (a `/goal` that asks for
  # its state), and ends with Claude's own check, or a turn that failed with nothing to
  # wake the thread again.
  defp goal_turn_ended(state, status, failure, reason) do
    state = goal_met(state, status, reason)

    cond do
      state[:goal_held] == true and {status, reason} == {"completed", "stop_hook_prevented"} ->
        hold_goal(state, state.turn.ids.run)

      state[:goal_held] == false or
          (status == "failed" and not Orchestration.Delegation.wake_due?(state.thread_id)) ->
        hold_goal(state, nil)

      true ->
        :ok
    end

    end_turn(state, status, failure)
  end

  # The run the goal is held after, for a delegated task (`Delegation.goal_waits?/1`).
  defp hold_goal(state, run_id) do
    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", state.turn.ids.provider_thread, fn
          %{"goalHeldAfter" => _} = thread when run_id == nil ->
            Map.delete(thread, "goalHeldAfter")

          %{} = thread when run_id != nil ->
            Map.put(thread, "goalHeldAfter", run_id)

          _ ->
            nil
        end)
      ]
    end)
  end

  defp provider_goal(state, ids) do
    HalC2.Streams.read(
      state.thread_id,
      &StreamState.get(&1, "provider-thread")[ids.provider_thread]
    )
    |> case do
      %{"goal" => %{} = goal} -> goal
      _ -> nil
    end
  end

  defp put_goal(%{goal: goal} = state, goal), do: state

  defp put_goal(state, goal) do
    if ids = (state.turn && state.turn.ids) || state.last_ids do
      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "provider-thread",
            ids.provider_thread,
            &(&1
              |> Map.put("goal", goal)
              |> keep_hold(state.goal)
              |> Map.merge(goal_run(state, goal)))
          )
        ]
      end)
    end

    %{state | goal: goal}
  end

  # The run Claude works toward the goal in, once it was set there or a check sent Claude
  # back to it: a turn of the user's is not the goal's until then
  # (`HalC2.Orchestration.GoalCommand.drives?/2`).
  defp goal_run(%{turn: %{ids: %{run: run}}}, %{"status" => "active"}),
    do: %{"goalRunId" => run}

  defp goal_run(_state, _goal), do: %{}

  # What held the goal (`hold_goal/2`) says nothing of another, or of one that is met.
  defp keep_hold(%{"goal" => %{"status" => "active", "objective" => same}} = thread, %{
         "objective" => same
       }),
       do: thread

  defp keep_hold(thread, _goal), do: Map.delete(thread, "goalHeldAfter")

  defp task_progress(task, state) do
    state =
      if is_map_key(state.tasks, task["task_id"]), do: state, else: task_started(state, task)

    text = non_empty(task["summary"], non_empty(task["description"], ""))

    case state.tasks[task["task_id"]] do
      tool when is_map_key(state.work, tool) and text != "" ->
        case state.work[tool] do
          %{sub: %{} = sub} = work ->
            sub = NativeSubagent.progress(sub, text, thinking: true)
            put_in(state.work[tool], %{work | sub: sub})

          _ ->
            state
        end

      _ ->
        state
    end
    |> workflow_progress(task)
  end

  # Which agents a workflow runs, and how far each got.
  defp workflow_progress(state, %{"workflow_progress" => [_ | _]} = task) do
    tool = state.tasks[task["task_id"]]

    case state.work[tool] do
      %{sub: %{} = sub} ->
        workflows = state.workflows
        flow = workflows[tool] || new_workflow(state, tool, sub)
        {flow, ended} = WorkflowMembers.heard(flow, task, member_writer())
        settle_soon(tool, ended)
        put_workflows(state, Map.put(workflows, tool, flow))

      _ ->
        state
    end
  end

  defp workflow_progress(state, _task), do: state

  defp new_workflow(state, tool, sub),
    do: WorkflowMembers.new(work_ids(state), sub, state.work[tool][:workflow])

  # The launch's own result is all that names the folder of its agents' transcripts. A
  # sandbox keeps its files to itself.
  defp workflow_launched(state, content, %{
         "tool_use_result" => %{"taskType" => "local_workflow", "transcriptDir" => dir} = launched
       })
       when is_binary(dir) do
    with false <- sandboxed?(state),
         %{"tool_use_id" => tool} <- Enum.find(content, &(&1["type"] == "tool_result")),
         %{sub: %{} = sub} <- state.work[tool] do
      ids = work_ids(state)
      projects = Path.join(Provider.config_dir(Entities.instance(ids), state[:cwd]), "projects")
      flow = state.workflows[tool] || new_workflow(state, tool, sub)
      flow = WorkflowMembers.launched(flow, launched, projects)
      put_workflows(state, Map.put(state.workflows, tool, flow))
    else
      _ -> state
    end
  end

  defp workflow_launched(state, _content, _message), do: state

  # Upstream's `WORKFLOW_MEMBER_TRANSCRIPT_POLL_MS`.
  @members_poll_ms 1_000

  # Looks at the members' transcripts for as long as one is at work.
  defp put_workflows(state, workflows) do
    open? = &(WorkflowMembers.open(&1) != [])
    kept = Map.filter(workflows, fn {tool, f} -> is_map_key(state.work, tool) or open?.(f) end)
    state = %{state | workflows: kept}

    if state[:looking] != true and Enum.any?(Map.values(kept), open?) do
      wait = Application.get_env(:hal_c2, :claude_members_poll_ms, @members_poll_ms)
      Process.send_after(self(), :look_at_members, wait)
      Map.put(state, :looking, true)
    else
      state
    end
  end

  defp mark_stop(state, task_id, true) do
    state = put_in(state.stopping[task_id], true)
    mark_workflow(state, state.tasks[task_id], true)
  end

  defp mark_stop(state, task_id, false) do
    state = %{state | stopping: Map.delete(state.stopping, task_id)}
    mark_workflow(state, state.tasks[task_id], false)
  end

  defp mark_workflow(state, tool, stopping?) do
    case state.workflows do
      %{^tool => flow} = workflows ->
        flow = WorkflowMembers.stopping(flow, stopping?)
        %{state | workflows: %{workflows | tool => flow}}

      _ ->
        state
    end
  end

  # What members said last may reach their transcripts just after Claude says they ended.
  defp settle_soon(tool, members) do
    wait = Application.get_env(:hal_c2, :claude_transcript_flush_ms, @transcript_flush_ms)

    for {index, attempt} <- members,
        do: Process.send_after(self(), {:settle_member, tool, index, attempt}, wait)
  end

  # Nobody waits any longer for a stop asked of the MC that went.
  defp forget_stops(state),
    do: Enum.reduce(Map.keys(state.stopping), state, &mark_stop(&2, &1, false))

  # The timers went with the old MC.
  defp refollow_members(state) do
    for {tool, flow} <- state.workflows,
        {index, %{ended: ended, attempt: attempt}} when ended != nil <- WorkflowMembers.open(flow),
        do: settle_soon(tool, [{index, attempt}])

    state |> Map.delete(:looking) |> put_workflows(state.workflows)
  end

  # The workflow `tool` ended: its members end with it, a look later (at once when its
  # process is gone, `finish_members/2`). Gives the handles of those still to end.
  defp end_members(state, tool, status, usage) do
    case state.workflows do
      %{^tool => flow} = workflows ->
        {flow, ending} = WorkflowMembers.ended(flow, status, usage)
        settle_soon(tool, ending)
        running = for {_, member} <- WorkflowMembers.open(flow), do: member.sub
        {running, %{state | workflows: %{workflows | tool => flow}}}

      _ ->
        {[], state}
    end
  end

  @doc false
  # What `WorkflowMembers` writes a member's thread with; its property takes it too.
  def member_writer, do: %{block: &member_block/3, cut: &cut_short/1}

  defp member_block(%{"type" => "tool_result"} = result, _key, sub),
    do: subagent_result(result, sub)

  # A transcript read again names calls whose ends the thread already shows.
  defp member_block(%{"type" => "tool_use", "id" => id} = block, key, sub),
    do: if(NativeSubagent.ended?(sub, id), do: sub, else: subagent_block(sub, block, key))

  defp member_block(block, key, sub), do: subagent_block(sub, block, key)

  # A web search's pages, from the structured `tool_use_result` Claude sends with
  # the result (falling back to the `Links:` list in its text), go on the search
  # step with their titles and addresses.
  defp web_results(state, content, extra) do
    block =
      Enum.find(content, fn
        %{"type" => "tool_result", "tool_use_id" => id} ->
          match?(%{kind: :web}, state.items[id])

        _ ->
          false
      end)

    results = web_result_pages(extra) || web_result_pages(block && block["content"])

    case {block, results} do
      {%{"tool_use_id" => tool_id}, [_ | _]} ->
        %{id: item_id} = state.items[tool_id]

        commit(state, fn stream ->
          [
            Orchestration.upsert(
              stream,
              "turn-item",
              item_id,
              &Map.put(&1, "results", results)
            )
          ]
        end)

        state

      _ ->
        state
    end
  end

  defp web_result_pages(%{"results" => results}) when is_list(results) do
    pages =
      Enum.flat_map(results, fn
        %{"content" => content} when is_list(content) -> content
        other -> [other]
      end)
      |> web_pages()

    if pages == [], do: nil, else: pages
  end

  defp web_result_pages(content) when is_list(content) do
    flat =
      Enum.flat_map(content, fn
        %{"content" => inner} when is_list(inner) -> inner
        other -> [other]
      end)

    nonempty(web_pages(flat)) ||
      Enum.find_value(flat, fn
        %{"text" => text} -> web_result_pages(text)
        text when is_binary(text) -> web_result_pages(text)
        _ -> nil
      end)
  end

  defp web_result_pages(text) when is_binary(text) do
    case Regex.run(~r/Links: (\[.+\])/s, text) do
      [_, json] ->
        case JSON.decode(json) do
          {:ok, pages} when is_list(pages) -> web_pages(pages) |> nonempty()
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp web_result_pages(_other), do: nil

  defp web_pages(list) do
    for %{"title" => title, "url" => url} <- list,
        is_binary(title) and is_binary(url),
        do: %{"title" => title, "url" => url}
  end

  defp nonempty([]), do: nil
  defp nonempty(list), do: list

  # The retry entry closes as recovered once Claude answers again.
  defp recover_retry(%{turn: turn} = state) when turn != nil do
    native = "terminal-failure:#{turn.ids.provider_turn}"

    if Map.has_key?(state.items, native) do
      state
      |> finish_item(native, "completed", &Map.put(&1, "title", "Provider recovered"))
      |> Map.update!(:items, &Map.delete(&1, native))
    else
      state
    end
  end

  defp recover_retry(state), do: state

  # The context meter: what the last request used is its input, cached and output
  # tokens, out of the model's context window (`Provider.launch/3`). The result's
  # own usage totals every request of the turn, so it only stands in when no
  # assistant message reported per-request usage — and never over the usage a
  # compaction in this turn already wrote. A turn that ended before the model answered
  # any request (a limit hit at once) counts nothing, and leaves the context as it was.
  defp record_usage(state, result) do
    usage =
      state.turn[:last_usage] ||
        if state.turn[:compacted], do: nil, else: result["usage"]

    if is_map(usage) and counted?(usage),
      do: write_usage(state, usage, reported_window(state, result)),
      else: state
  end

  # Counts what `result` says the part of the turn it ended used (`TurnUsage`).
  defp spend(state, result, place) do
    spent = state.turn[:spent] || TurnUsage.new(false)
    put_in(state.turn[:spent], TurnUsage.add(spent, result, place))
  end

  # The same for a part the turn goes on after, recorded at once: were this runtime
  # lost before the turn ends, the turn would keep what was measured.
  defp spent_part(state, result, place \\ :more) do
    state = spend(state, result, place)
    commit(state, fn stream -> [measured(state, stream, "running")] end)
    state
  end

  # The turn's own usage so far; the context's is `write_usage/3`'s.
  defp measured(state, stream, status) do
    usage =
      TurnUsage.report(
        state.turn[:spent] || TurnUsage.new(false),
        status == "completed",
        NativeSubagent.ran?(stream, state.turn.ids.run)
      )

    Orchestration.upsert(
      stream,
      "provider-turn",
      state.turn.ids.provider_turn,
      &(&1 && Map.put(&1, "turnTokenUsage", usage))
    )
  end

  defp counted?(usage),
    do:
      Enum.any?(
        ~w(input_tokens cache_creation_input_tokens cache_read_input_tokens output_tokens),
        &((usage[&1] || 0) > 0)
      )

  # A model neither Claude Code listed nor the manifest knows has no window of its
  # own in `launch`; the result's `modelUsage` reports the one Claude compacts
  # against (Upstream #30051).
  defp reported_window(%{turn: %{launch: launch} = turn}, %{"modelUsage" => %{} = models}) do
    entry = models[launch.model] || with([only] <- Map.values(models), do: only, else: (_ -> nil))

    with %{"contextWindow" => window} when is_integer(window) and window > 0 <- entry,
         false <- Provider.known?(Map.get(turn, :model), Entities.instance(turn.ids)) do
      window
    else
      _ -> nil
    end
  end

  defp reported_window(_state, _result), do: nil

  defp write_usage(state, usage, window) do
    count = fn key -> trunc(usage[key] || 0) end

    input =
      count.("input_tokens") + count.("cache_creation_input_tokens") +
        count.("cache_read_input_tokens")

    max = window || state.turn.launch.context_window

    token_usage =
      %{
        "usedTokens" => input + count.("output_tokens"),
        "maxTokens" => max,
        "autoCompactThreshold" =>
          Provider.compacts_at(state.turn.launch, max, state.turn[:own_compaction]),
        "inputTokens" => input,
        "cachedInputTokens" => count.("cache_read_input_tokens"),
        "outputTokens" => count.("output_tokens"),
        "reasoningOutputTokens" => 0,
        "updatedAt" => Entities.now()
      }
      |> Map.merge(cache_expiry(usage, state.turn[:requested_at]))
      |> Map.reject(fn {_, value} -> value == nil end)

    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-turn",
          state.turn.ids.provider_turn,
          &Map.put(&1, "tokenUsage", token_usage)
        )
      ]
    end)

    state
  end

  # How long the prompt cache the request wrote lasts, by the kind it wrote, and when it
  # expires, counted from the request's start; nothing when either is unknown (a fully
  # cached request writes nothing). `HalC2.Claude.IdleCompaction` compacts before then.
  defp cache_expiry(usage, requested_at) do
    written = usage["cache_creation"] || %{}

    ttl =
      cond do
        (written["ephemeral_1h_input_tokens"] || 0) > 0 -> 3_600_000
        (written["ephemeral_5m_input_tokens"] || 0) > 0 -> 300_000
        true -> nil
      end

    if ttl && is_integer(requested_at),
      do: %{
        "promptCacheTtlMs" => ttl,
        "promptCacheExpiresAt" => HalC2.Projection.JS.iso(requested_at + ttl)
      },
      else: %{}
  end

  # The turn's notices are kept: Claude repeats one that ended the prompt as its result.
  defp notice(%{turn: turn} = state, message, kind, default) do
    text = non_empty(message["content"], default)
    native = message["uuid"] || "#{kind}:#{turn.ids.provider_turn}"

    state
    |> noticed(text)
    |> flush()
    |> ensure_item(native, :notice, %{"title" => text, "message" => text})
    |> finish_item(native, "completed", & &1)
  end

  defp noticed(state, text),
    do: %{state | turn: Map.update(state.turn, :notices, [text], &[text | &1])}

  # Shows an answer Claude gave only in its result. The items of the turns the run was
  # held after (`owing/2`) are answers to something else, and what Claude wrote before a
  # tool call (`say_thought/2`) is one only when the result repeats it.
  defp result_answer(state, result) do
    text = non_empty(result["result"], "")
    before = Map.get(state.turn, :held_items, [])

    answered? =
      state.items
      |> Map.drop(before)
      |> Enum.any?(fn
        {_, %{kind: :assistant, promoted: said}} -> String.trim(said) == text
        {_, item} -> item.kind == :assistant
      end)

    if text == "" or answered? or text in Map.get(state.turn, :notices, []) do
      state
    else
      id = result["uuid"] || "result:#{state.turn.ids.provider_turn}:#{length(before)}"

      state
      |> flush()
      |> ensure_item(id, :assistant)
      |> finish_item(id, "completed", &Map.merge(&1, %{"text" => text, "streaming" => false}))
    end
  end

  defp auth_failure(message, result) do
    %{
      "class" => "provider_error",
      "message" => message,
      "code" =>
        if(result["api_error_status"],
          do: "api_error_#{result["api_error_status"]}",
          else: "authentication_failed"
        ),
      "retryable" => nil
    }
  end

  # The turn's retry entry, as Codex's runtime keeps its own: created on the first
  # attempt and updated in place, so the work log shows one entry per request.
  defp retry_item(state, retry) do
    native = "terminal-failure:#{state.turn.ids.provider_turn}"
    status = retry["error_status"]
    error = retry["error"]

    failure = %{
      "class" =>
        cond do
          status == 429 -> "usage_limit"
          status == nil -> "transport_error"
          true -> "provider_error"
        end,
      "message" =>
        if(is_binary(error) and error != "",
          do: "Claude API #{String.replace(error, "_", " ")}.",
          else: "Claude is retrying a failed API request."
        ),
      "code" => if(status, do: "api_error_#{status}", else: error),
      "retryable" => true
    }

    attempt = %{
      "attempt" => max(trunc(retry["attempt"] || 1), 1),
      "maxAttempts" => max(trunc(retry["max_retries"] || 1), 1),
      "retryDelayMs" => max(trunc(retry["retry_delay_ms"] || 0), 0)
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
          Map.merge(item, %{"failure" => failure, "retry" => attempt, "updatedAt" => at})
        end)
      ]
    end)

    retrying(state, native)
  end

  # A rejected window pauses Claude inside the turn; the turn's end reports it as a
  # usage limit resetting at the latest window's reset.
  defp rate_limit(_info, %{turn: nil} = state), do: state

  defp rate_limit(info, state) do
    type = info["rateLimitType"] || "unknown"

    overage? =
      info["overageStatus"] in ["allowed", "allowed_warning"] or info["isUsingOverage"] == true or
        info["overageInUse"] == true

    limits = Map.get(state.turn, :limits, %{})

    blocked? = info["status"] == "rejected" and not overage?

    limits =
      cond do
        blocked? ->
          Map.put(limits, type, reset_at(info["resetsAt"]))

        info["status"] in ["allowed", "allowed_warning"] or overage? ->
          Map.delete(limits, type)

        true ->
          limits
      end

    state = put_in(state.turn[:limits], limits)
    if blocked?, do: announce_limit(state, type, info["resetsAt"]), else: state
  end

  # Claude does not repeat an unchanged `rate_limit_event`, so a quick retry learns its
  # window only from the refused answer's `api_error_params` (Upstream #18616). A window
  # an event already named keeps the event's reset.
  defp embedded_limit(state, message) do
    with %{"api_error_params" => %{"rate_limit_info" => %{"status" => "rejected"} = info}} <-
           message,
         false <- Map.has_key?(Map.get(state.turn, :limits, %{}), info["rateLimitType"]) do
      rate_limit(info, state)
    else
      _ -> state
    end
  end

  # A window that refused the turn pauses it: the thread says so once per window
  # and reset in the turn, with the wait when the reset can be trusted (a time
  # still ahead, within thirty days). Warnings never announce a pause.
  defp announce_limit(state, type, resets_at) do
    announced = Map.get(state.turn, :announced_limits, MapSet.new())
    key = "#{type}:#{resets_at || "unknown"}"

    if MapSet.member?(announced, key) do
      state
    else
      label = @limit_labels[type]
      wait = limit_wait(resets_at)

      text =
        cond do
          label && wait ->
            "Claude usage limit reached. This turn is paused until the #{label} " <>
              "limit resets in #{wait}."

          label ->
            "Claude usage limit reached. This turn is paused until the #{label} limit resets."

          wait ->
            "Claude usage limit reached. This turn is paused until the limit resets in #{wait}."

          true ->
            "Claude usage limit reached. This turn is paused until the limit resets."
        end

      native = "usage-limit:#{state.turn.ids.provider_turn}:#{key}"

      state
      |> flush()
      |> ensure_item(native, :notice, %{"title" => text, "message" => text})
      |> finish_item(native, "completed", & &1)
      |> put_in([:turn, :announced_limits], MapSet.put(announced, key))
    end
  end

  # The wait until an epoch-seconds reset, rounded up to minutes and shown as
  # `40m`, `3h` or `2h 5m`; nil for a reset that is missing, past, or over
  # thirty days away.
  defp limit_wait(seconds) when is_number(seconds) and seconds > 0 do
    left = trunc(seconds) - System.system_time(:second)

    if left > 0 and left <= 30 * 24 * 60 * 60 do
      minutes = ceil(left / 60)
      hours = div(minutes, 60)

      cond do
        hours == 0 -> "#{minutes}m"
        rem(minutes, 60) == 0 -> "#{hours}h"
        true -> "#{hours}h #{rem(minutes, 60)}m"
      end
    end
  end

  defp limit_wait(_seconds), do: nil

  defp reset_at(seconds) when is_number(seconds) and seconds > 0,
    do: HalC2.Projection.JS.iso(trunc(seconds * 1000))

  defp reset_at(_), do: nil

  # The instance quota is published under, resolved once when a turn starts
  # (or its ids are recovered): a turn's own instance when settings here
  # know it, or the driver when they do not. Resolving at capture pins a
  # turn's attribution: settings changing mid-turn do not move the rest of
  # it to another account.
  defp resolved_instance(instance),
    do:
      if(HalC2.Settings.known_instance?(instance, "claudeAgent"),
        do: instance,
        else: "claudeAgent"
      )

  defp usage_instance(state), do: Map.get(state, :usage_instance) || "claudeAgent"

  # Whether this runtime's Claude runs in a review sandbox (#1412), in a turn or after.
  defp sandboxed?(state) do
    match?(%{sandbox: true}, state.turn) or
      match?(%{review_sandbox: true}, state.turn) or
      match?(%{sandbox: true}, Map.get(state, :launch)) or
      match?(%{review_sandbox: true}, Map.get(state, :launch))
  end

  # A state from before quota attribution was pinned at capture (upgraded
  # mid-turn) resolves it here, once, from the turn it is on: the running
  # turn's instance, else the latest turn's (work Claude starts between
  # turns joins it), else the driver.
  defp with_usage_instance(state) do
    case Map.get(state, :usage_instance) do
      instance when is_binary(instance) ->
        state

      _ ->
        ids = if state.turn, do: Map.get(state.turn, :ids), else: state.last_ids
        instance = if is_map(ids), do: Entities.instance(ids)
        Map.put(state, :usage_instance, resolved_instance(instance))
    end
  end

  @reset_after ~r/\(reset after ((?:\d+[hms] ?)+)\)/
  # The first such message is the proxy's own; its cooldown, when it names one, follows it.
  @pool_cooldown ~r/All credentials for model [^\s()]+ are cooling down(?: \(reset after ((?:\d+[hms] ?)+)\))?/

  # A failed turn's structured failure. A turn stopped by a usage limit reports the
  # latest window's reset, or none when any window's reset is unknown.
  defp failure(result, turn, version) do
    limits = Map.get(turn, :limits, %{})
    reason = result["terminal_reason"]
    api_status = result["api_error_status"]
    shown = user_facing_error(result)
    structured = @terminal_errors[reason]

    gateway_reset = gateway_reset(result, api_status)
    limits = if gateway_reset, do: Map.put(limits, :gateway, gateway_reset), else: limits

    # Claude ends a turn on a full context window as a `blocking_limit` too: that is a
    # usage limit only with rate-limit evidence (Upstream #19848).
    evidence? = api_status == 429 or limits != %{} or turn[:rate_limited] == true

    limited? =
      gateway_reset != nil or (reason == "blocking_limit" and evidence?) or
        (result["subtype"] == "success" and api_status == 429) or
        ((limits != %{} or turn[:rate_limited] == true) and
           (result["subtype"] != "success" or api_status in [nil, 429]) and
           reason in [nil, "api_error", "blocking_limit"])

    if limited? do
      resets = Map.values(limits)

      # Claude's own words name the window and its reset; the generic line about repeated
      # API errors is for failures that are not a limit (hal-c2/hal-c2#2909).
      %{
        "class" => "usage_limit",
        "message" =>
          shown || limit_text(result, turn) ||
            if(reason not in ["blocking_limit", "api_error"], do: structured) ||
            api_status_message(api_status) ||
            "Claude usage limit reached. Send the message again once the limit resets.",
        "code" =>
          if(api_status, do: "api_error_#{api_status}", else: reason || result["subtype"]),
        "retryable" => if(api_status == 429, do: true),
        "resetAt" => if(resets != [] and nil not in resets, do: Enum.max(resets))
      }
    else
      %{
        "class" => "provider_error",
        "message" =>
          shown || rewritten_version(result, turn, version) || api_error_text(result) ||
            structured || api_status_message(api_status) || result["result"] ||
            joined_errors(result) || result["subtype"] ||
            "Claude reported an error.",
        "code" =>
          cond do
            api_status -> "api_error_#{api_status}"
            result["subtype"] == "success" -> reason || "sdk_result_error"
            true -> result["subtype"]
          end,
        "retryable" => if(api_status in [429, 529], do: true)
      }
    end
  end

  # A gateway (9router and the like) wraps Claude's 429 as a 503 `rate_limit_error` that
  # names its cooldown, "(reset after 1h 2m 3s)", or reports the 429 directly with the
  # same words. The reset is that long from when the result arrived; a cooldown of zero or
  # one that cannot be read is no usage limit. A 503 must name the rate limit, or it is a provider error.
  defp gateway_reset(result, status) when status in [429, 503] do
    text =
      Enum.join(
        [result["result"] | List.wrap(result["errors"])] |> Enum.filter(&is_binary/1),
        " "
      )

    with true <- status == 429 or text =~ "rate_limit_error",
         cooldown when is_binary(cooldown) <- gateway_cooldown(text),
         seconds when seconds > 0 <- cooldown_seconds(cooldown) do
      reset_at((result["arrivedAt"] || now_s()) + seconds)
    else
      _ -> nil
    end
  end

  defp gateway_reset(_result, _status), do: nil

  # A proxy whose credentials are all cooling down (CLIProxyAPI) names its own cooldown
  # right after saying so, and nests the last credential's error after it: only the
  # outer cooldown is the pool's, so a reset only inside "(last error: …)" is unknown
  # (Upstream #36642).
  defp gateway_cooldown(text) do
    case Regex.run(@pool_cooldown, text) do
      nil -> with [_, cooldown] <- Regex.run(@reset_after, text), do: cooldown
      [_, cooldown] -> cooldown
      [_] -> nil
    end
  end

  defp cooldown_seconds(cooldown) do
    ~r/(\d+)([hms])/
    |> Regex.scan(cooldown)
    |> Enum.sum_by(fn [_, n, unit] ->
      String.to_integer(n) * %{"h" => 3600, "m" => 60, "s" => 1}[unit]
    end)
  end

  # What Claude said about the limit that stopped the turn: its result, or the answer
  # it could not give. An "API Error: …" result is the wire error (a gateway's JSON
  # body), not Claude's words, so it is not shown as the limit.
  defp limit_text(result, turn) do
    case String.trim(if(is_binary(result["result"]), do: result["result"], else: "")) do
      "API Error:" <> _ -> turn[:limit_text]
      "" -> turn[:limit_text]
      text -> String.slice(text, 0, 500)
    end
  end

  defp answer_text(content) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
    |> String.trim()
    |> case do
      "" -> nil
      text -> String.slice(text, 0, 500)
    end
  end

  defp answer_text(_content), do: nil

  defp api_status_message(529), do: "Claude API is overloaded (529). Try again shortly."
  defp api_status_message(429), do: "Claude API rate limit reached. Try again later."
  defp api_status_message(_status), do: nil

  # The first of a result's errors meant for the user; Claude's own diagnostic
  # records (`[ede_diagnostic]…`) are not shown.
  defp user_facing_error(result) do
    Enum.find(List.wrap(result["errors"]), fn
      error when is_binary(error) -> not String.starts_with?(error, "[ede_diagnostic]")
      _ -> false
    end)
  end

  # Claude's own "API Error: ..." result says more than a generic line about repeated API
  # errors (Upstream #19136); a long one is cut to 500 characters.
  defp api_error_text(%{"result" => "API Error:" <> _ = text}), do: String.slice(text, 0, 500)
  defp api_error_text(_result), do: nil

  @outdated ~r/^API Error: 400 Claude Code (\d+\.\d+\.\d+) does not support this model; version (\d+\.\d+\.\d+) or newer is required\./

  # A custom endpoint can pass on an older Claude Code version than the one that runs
  # (`version`): the API then asks for an update that would change nothing, so the
  # failure names the endpoint (upstream #34176).
  defp rewritten_version(%{"result" => "API Error: 400 " <> _ = text}, turn, version)
       when is_binary(version) do
    with [_, reported, required] <- Regex.run(@outdated, text),
         {:ok, running} <- Version.parse(version),
         :lt <- Version.compare(reported, running),
         true <- Version.compare(running, required) != :lt,
         host when is_binary(host) <- Provider.custom_endpoint_host(Entities.instance(turn.ids)) do
      "The custom API endpoint #{host} reported Claude Code #{reported}, but this thread " <>
        "runs Claude Code #{version}. Updating Claude Code will not fix this: the endpoint, " <>
        "or a proxy behind it, rewrote the version."
    else
      _ -> nil
    end
  end

  defp rewritten_version(_result, _turn, _version), do: nil

  defp joined_errors(result) do
    case List.wrap(result["errors"]) |> Enum.filter(&is_binary/1) do
      [] -> nil
      errors -> Enum.join(errors, "\n")
    end
  end

  # What a sandboxed review's message cost counts against its budget (#1412), once per
  # message however often its counts are reported.
  defp spent(%{sandbox_spent: %Budget{} = budget} = state, message_id, usage)
       when is_binary(message_id),
       do: report(state, Budget.message(budget, message_id, usage))

  defp spent(state, _message_id, _usage), do: state

  # What else a sandboxed review's CLI spends (its subagents, its own count in each
  # result), whatever the thread then does with the message.
  defp budget(%{sandbox_spent: %Budget{} = budget} = state, message),
    do: report(state, Budget.observe(budget, message))

  defp budget(state, _message), do: state

  defp report(state, {budget, counts}) do
    for {key, tokens} <- counts do
      HalC2.OpenShell.Review.spent(state.thread_id, key, tokens)
      HalC2.ReviewSandbox.spent(state.thread_id, key, tokens)
    end

    %{state | sandbox_spent: budget}
  end

  # Partial messages: text and thinking stream into their items as they arrive.
  # The reply starting is a retry recovered: a long text block sends nothing else until
  # it ends (upstream #33152).
  # When the request began is when Claude's prompt cache was last written or read, which
  # its lifetime counts from (`cache_expiry/2`).
  defp stream_event(%{"type" => "message_start", "message" => %{"id" => id}}, state) do
    state = %{recover_retry(state) | message_id: id, blocks: %{}}

    if is_map(state.turn),
      do: %{state | turn: Map.put(state.turn, :requested_at, System.system_time(:millisecond))},
      else: state
  end

  defp stream_event(
         %{
           "type" => "content_block_start",
           "index" => index,
           "content_block" => %{"type" => type}
         },
         state
       )
       when type in ["text", "thinking"] do
    key = block_key(state.message_id, index)
    kind = if type == "text", do: :assistant, else: :reasoning
    state |> ensure_item(key, kind) |> put_in([:blocks, index], key)
  end

  defp stream_event(%{"type" => "content_block_delta", "index" => index, "delta" => delta}, state) do
    text = delta["text"] || delta["thinking"]

    case {state.blocks[index], text} do
      {nil, _} -> state
      {_, nil} -> state
      {key, text} -> buffer(state, key, "text", text)
    end
  end

  # A gateway may report a message's counts only as it ends (Upstream #19416). They
  # land on that message's usage, never on usage a compaction has since replaced.
  defp stream_event(%{"type" => "message_delta", "usage" => %{} = usage}, %{turn: turn} = state)
       when is_map(turn) do
    if turn[:last_usage] != nil and turn[:usage_message] == state.message_id do
      counts =
        for {key, value} <- usage, is_number(value) and value > 0, into: %{}, do: {key, value}

      turn = Map.update!(turn, :last_usage, &Map.merge(&1, counts))
      %{spent(state, state.message_id, turn.last_usage) | turn: turn}
    else
      state
    end
  end

  defp stream_event(_event, state), do: state

  # The text Claude wrote last, which a steer may still cut off (`cut_reply/2`): Claude
  # reports the text it was at as a complete message before the result that says it was
  # aborted. Its next message replaces it, and a message that said why it stopped is whole.
  defp reply_at(state, {%{"type" => "text"}, index}, id),
    do: put_in(state.turn[:reply], block_key(id, index))

  defp reply_at(state, _block, _id), do: update_in(state.turn, &Map.delete(&1, :reply))

  defp reply_ended(state, %{"type" => "message_delta", "delta" => %{"stop_reason" => reason}})
       when is_binary(reason),
       do: reply_at(state, nil, nil)

  defp reply_ended(state, %{"type" => "message_start"}), do: reply_at(state, nil, nil)
  defp reply_ended(state, _event), do: state

  # The reply a steer cut off mid-way, and any block still streaming, end interrupted:
  # neither reads as a finished answer (Upstream #34597).
  defp cut_reply(state, "aborted_streaming") do
    cut = Enum.uniq(Map.values(state.blocks) ++ List.wrap(state.turn[:reply]))

    cut
    |> Enum.reduce(flush(state), fn key, state ->
      finish_item(state, key, "interrupted", &Map.put(&1, "streaming", false))
    end)
    |> Map.put(:blocks, %{})
    |> reply_at(nil, nil)
  end

  defp cut_reply(state, _reason), do: state

  # Claude 5.1 and later send what they write for the user just before a tool call as a
  # thinking block, so the thought right before a call in the same message is shown as
  # Claude's answer (upstream #18364).
  defp said_before_tool(
         %{turn: %{thought: {id, key}}} = state,
         %{"type" => "tool_use"},
         id,
         model
       ),
       do: if(writes_as_thinking?(model), do: say_thought(state, key), else: state)

  defp said_before_tool(state, _block, _id, _model), do: state

  # The thought Claude's last complete block was, if it said anything (`said_before_tool/4`).
  defp thought(state, %{"type" => "thinking", "thinking" => text}, id, index) do
    if String.trim(text) == "",
      do: update_in(state.turn, &Map.delete(&1, :thought)),
      else: put_in(state.turn[:thought], {id, block_key(id, index)})
  end

  defp thought(state, _block, _id, _index), do: update_in(state.turn, &Map.delete(&1, :thought))

  defp writes_as_thinking?(model) do
    case Regex.run(~r/claude-[a-z]+-(\d+)(?:-(\d{1,2}))?(?!\d)/, model || "") do
      [_, major] -> String.to_integer(major) > 5
      [_, major, minor] -> {String.to_integer(major), String.to_integer(minor)} >= {5, 1}
      nil -> false
    end
  end

  # A complete assistant message: finishes streamed blocks with their final text,
  # and creates items for blocks that did not stream (tool calls, unstreamed text).
  defp assistant_block(%{"type" => "text", "text" => text}, id, index, state) do
    key = block_key(id, index)

    state
    |> ensure_item(key, :assistant)
    |> finish_item(key, "completed", &Map.merge(&1, %{"text" => text, "streaming" => false}))
  end

  defp assistant_block(%{"type" => "thinking", "thinking" => text}, id, index, state) do
    key = block_key(id, index)

    state
    |> ensure_item(key, :reasoning)
    |> finish_item(key, "completed", &Map.merge(&1, %{"text" => text, "streaming" => false}))
  end

  # Claude's todo list: one per run, updated in place.
  defp assistant_block(%{"type" => "tool_use", "name" => "TodoWrite"} = block, _id, _index, state) do
    steps =
      for {todo, index} <- Enum.with_index(get_in(block, ["input", "todos"]) || [], 1),
          text = non_empty(todo["content"], ""),
          text != "" do
        status =
          case todo["status"] do
            "completed" -> "completed"
            "in_progress" -> "running"
            _ -> "pending"
          end

        %{"id" => "step-#{index}", "text" => text, "status" => status}
      end

    write_todo(state, "todos:#{state.turn.ids.run}", steps)
  end

  # Shown as their question card and plan instead.
  defp assistant_block(%{"type" => "tool_use", "name" => name}, _id, _index, state)
       when name in ["AskUserQuestion", "ExitPlanMode"],
       do: state

  # A message Claude sends with `send_to_user` is Claude's own text, shown whole where
  # Claude sent it: what it writes before a tool call may reach the MC only as a
  # summary (upstream #36384). A blank one shows nothing. Its tool result finds no item
  # and adds nothing.
  defp assistant_block(
         %{"type" => "tool_use", "name" => name, "input" => %{"message" => text}},
         id,
         index,
         state
       )
       when name in @send_to_user and is_binary(text) do
    if String.trim(text) == "",
      do: state,
      else: assistant_block(%{"type" => "text", "text" => text}, id, index, state)
  end

  # A subagent; its task's messages end it (`task_started`, `task_notification`).
  defp assistant_block(
         %{"type" => "tool_use", "id" => tool_id, "name" => name} = block,
         _,
         _,
         state
       )
       when name in @agent_tools and not is_map_key(state.work, tool_id) do
    input = block["input"] || %{}
    state = flush(state)
    model = subagent_model(state, input) || block[:owner_model]

    sub =
      NativeSubagent.start(work_ids(state), tool_id, %{
        "prompt" => input["prompt"],
        "title" => input["description"],
        "model" => model,
        "effort" => input["effort"]
      })

    put_in(state.work[tool_id], %{
      sub: sub,
      item: nil,
      background: input["run_in_background"] == true,
      origin_run_id: work_origin_run_id(state),
      # What only its transcript says of it (`report_subagent/4`).
      unreported: if(input["effort"] == nil, do: :effort),
      # Its launch named no model: its first reply does (`hear_model/3`).
      model_unknown: model == nil
    })
  end

  defp assistant_block(%{"type" => "tool_use", "name" => name}, _id, _index, state)
       when name in @agent_tools,
       do: state

  # SendMessage to a subagent Claude started earlier resumes it: the message is the
  # subagent's, shown in its own thread and not as a tool call of this one. The
  # subagent is found in the thread's record, so this holds after the MC restarted.
  defp assistant_block(
         %{"type" => "tool_use", "id" => tool_id, "name" => "SendMessage"} = block,
         _id,
         _index,
         state
       )
       when not is_map_key(state.items, tool_id) do
    input = block["input"] || %{}

    cond do
      is_map_key(state.work, tool_id) ->
        state

      entity = resumable(state, input["to"]) ->
        state = flush(state)
        sub = NativeSubagent.resume(work_ids(state), entity, input["message"])

        put_in(state.work[tool_id], %{
          sub: sub,
          item: nil,
          background: true,
          origin_run_id: work_origin_run_id(state),
          model_unknown: entity["model"] == nil
        })

      # An agent this thread has no record of, as when the MC missed its launch: the
      # call waits for its task (`task_started/2`), which makes it a subagent, or for
      # its result, which shows it as a tool call.
      is_binary(input["to"]) and is_map(state.turn) ->
        put_in(state.turn[:sends], Map.put(state.turn[:sends] || %{}, tool_id, block))

      true ->
        tool_block(block, state)
    end
  end

  # Claude put its own session in plan mode: the next turn sets the thread's mode back
  # (`ensure_session/2`), so Claude and the subagents it starts can edit again.
  defp assistant_block(%{"type" => "tool_use", "name" => "EnterPlanMode"} = block, _, _, state),
    do: tool_block(block, %{state | permission_mode: "plan"})

  defp assistant_block(%{"type" => "tool_use"} = block, _id, _index, state),
    do: tool_block(block, state)

  # A tool Anthropic runs for Claude (the advisor): its call and its result both come in
  # assistant messages (Upstream #24254).
  defp assistant_block(%{"type" => "server_tool_use"} = block, _id, _index, state),
    do: tool_block(block, state)

  defp assistant_block(%{"tool_use_id" => tool_id} = block, _id, _index, state),
    do: item_result(state, tool_id, server_result(block))

  defp assistant_block(_block, _id, _index, state), do: state

  # The result of a tool Anthropic ran, as a tool result: its content says by its type
  # whether the call failed ("advisor_tool_result_error"), and why (`error_code`).
  defp server_result(%{"content" => %{"type" => type} = content} = block) when is_binary(type) do
    if String.ends_with?(type, "_tool_result_error"),
      do: Map.merge(block, %{"content" => content["error_code"], "is_error" => true}),
      else: Map.put(block, "content", [content])
  end

  defp server_result(block), do: block

  # The SendMessage call to an agent this thread had no record of, if it waits on `tool`.
  defp pending_send(%{turn: %{sends: %{} = sends} = turn} = state, tool)
       when is_map_key(sends, tool),
       do: {sends[tool], %{state | turn: %{turn | sends: Map.delete(sends, tool)}}}

  defp pending_send(state, _tool), do: {nil, state}

  # The model a subagent's launch call or its agent file names. An untrusted project's
  # agent files are not Claude's to read either.
  defp subagent_model(state, input) do
    cwd = if state.launch[:trusted], do: state[:cwd]
    AgentFiles.model(Entities.instance(work_ids(state)), cwd, input)
  end

  # The subagent of this thread that Claude knows as the agent `to` (its task id).
  defp resumable(state, to) when is_binary(to) do
    HalC2.Streams.state(state.thread_id)
    |> StreamState.list("subagent")
    |> Enum.find(&(&1["origin"] == "provider_native" and &1["nativeTaskId"] == to))
  end

  defp resumable(_state, _to), do: nil

  # --- a subagent's own messages ----------------------------------------------------

  # A message of the subagent that tool call `parent` started (or resumed): what it says
  # and the tools it calls go to its child thread, never this thread's turn, so the
  # turn's text, rollback head, sign-in failure and end are its own. What it leaves
  # running in the background (a command, a monitor, a subagent of its own) runs in
  # this thread's Claude process, which must stay up for it, so that is this thread's
  # background work. Its partial messages are dropped: the complete message follows.
  # What it spends counts in `budget/2`.
  defp sidechain(%{"type" => "stream_event"}, _parent, state), do: state

  defp sidechain(
         %{"type" => "assistant", "message" => %{"content" => content}} = message,
         parent,
         state
       )
       when is_list(content) do
    {origin, owner} =
      case running_subagent(state, parent) do
        {_tool, work} ->
          {work_origin(work),
           %{owner_model: recorded_model(state, work), owner: owner_item(work)}}

        nil ->
          {nil, %{}}
      end

    launched = for block <- content, parent_work?(block), do: Map.merge(block, owner)

    state
    |> parent_work(launched, origin)
    |> hear_effort(parent)
    |> hear_model(parent, message["message"]["model"])
    |> to_subagent(parent, fn sub ->
      {blocks, placed} =
        placed(sub[:placed], message["message"]["id"], with_presentation(content, message))

      for {block, index} <- blocks,
          not parent_work?(block),
          reduce: Map.put(sub, :placed, placed) do
        sub -> subagent_block(sub, block, block_key(message["message"]["id"], index))
      end
    end)
  end

  # A result for the subagent's own launch call, in its own stream, is the note a
  # foreground fork opens with ("Fork started — that fork is you."): the launch's real
  # result arrives in the stream that made the call, so it is no result at all.
  defp sidechain(%{"type" => "user", "message" => %{"content" => content}}, parent, state)
       when is_list(content) do
    content =
      Enum.reject(content, &match?(%{"type" => "tool_result", "tool_use_id" => ^parent}, &1))

    {own, theirs} =
      Enum.split_with(content, fn
        %{"type" => "tool_result", "tool_use_id" => tool_id} ->
          is_map_key(state.work, tool_id) or is_map_key(state.items, tool_id)

        _ ->
          false
      end)

    state = Enum.reduce(own, state, &tool_result(&2, &1["tool_use_id"], &1))
    to_subagent(state, parent, fn sub -> Enum.reduce(theirs, sub, &subagent_result/2) end)
  end

  defp sidechain(_message, _parent, state), do: state

  # What the subagent of `work` runs on, where it differs from its thread's.
  defp recorded_model(state, %{sub: %{id: id}}),
    do: StreamState.get(HalC2.Streams.state(state.thread_id), "subagent")[id]["model"]

  defp recorded_model(_state, _work), do: nil

  # The timeline item of the subagent of `work`: `NativeSubagent` names it by the
  # subagent's id, so a handle that does not say it is still answered.
  defp owner_item(%{sub: %{id: id}}), do: "turn-item:subagent:" <> id
  defp owner_item(_work), do: nil

  defp parent_work?(%{"type" => "tool_use", "name" => "Monitor"}), do: true
  defp parent_work?(block), do: background_launch?(block)

  defp parent_work(state, [], _origin), do: state

  defp parent_work(%{turn: nil} = state, blocks, origin) do
    case with_ids(state) do
      %{last_ids: nil} = state ->
        state

      state ->
        before_keys = MapSet.new(Map.keys(state.work))

        blocks
        |> Enum.reduce(
          %{state | turn: %{ids: state.last_ids}},
          &assistant_block(&1, nil, nil, &2)
        )
        |> Map.put(:turn, nil)
        |> nested_work(before_keys, origin)
    end
  end

  defp parent_work(state, blocks, origin) do
    before_keys = MapSet.new(Map.keys(state.work))

    blocks
    |> Enum.reduce(flush(state), &assistant_block(&1, nil, nil, &2))
    |> nested_work(before_keys, origin)
  end

  # Marks the work a subagent just started, which came from the subagent's run.
  defp nested_work(state, before_keys, origin) do
    work =
      Map.new(state.work, fn {tool_id, entry} ->
        cond do
          MapSet.member?(before_keys, tool_id) -> {tool_id, entry}
          is_binary(origin) -> {tool_id, Map.merge(entry, %{nested: true, origin_run_id: origin})}
          true -> {tool_id, Map.put(entry, :nested, true)}
        end
      end)

    %{state | work: work}
  end

  # Claude names a subagent's tool call before anything the subagent says, and this
  # runtime records the subagent then, so a message under a tool call it does not know
  # comes from a subagent that has ended, or that a runtime before this one started:
  # nothing will claim it later, and it is not this thread's.
  defp to_subagent(state, parent, fun) do
    case running_subagent(state, parent) do
      {tool, work} ->
        put_in(state.work[tool], %{work | sub: fun.(work.sub)})

      nil ->
        Logger.debug("claude #{state.thread_id}: dropped a message of subagent #{parent}")
        state
    end
  end

  # The work of the subagent tool call `parent` started, or of the call (SendMessage)
  # that resumed it.
  defp running_subagent(state, parent) do
    id = "node:subagent:#{driver()}:#{parent}"

    case state.work[parent] do
      %{sub: %{}} = work -> {parent, work}
      _ -> Enum.find(state.work, &match?({_, %{sub: %{id: ^id}}}, &1))
    end
  end

  # A subagent's message waiting with a wake for its run (`receive_message/2`) has not
  # recorded its tool calls yet.
  defp buffered_subagent_tool?(wake, tool_use_id),
    do: is_binary(buffered_subagent_parent(wake, tool_use_id))

  defp buffered_subagent_parent(%{buffer: buffer}, tool_use_id)
       when is_list(buffer) and is_binary(tool_use_id) do
    Enum.find_value(buffer, fn
      %{"type" => "assistant", "parent_tool_use_id" => parent, "message" => %{"content" => c}}
      when is_binary(parent) and is_list(c) ->
        if Enum.any?(c, &match?(%{"type" => "tool_use", "id" => ^tool_use_id}, &1)), do: parent

      _ ->
        nil
    end)
  end

  defp buffered_subagent_parent(_wake, _tool_use_id), do: nil

  defp subagent_tool_origin(_state, tool_use_id) when not is_binary(tool_use_id), do: nil

  defp subagent_tool_origin(state, tool_use_id) do
    Enum.find_value(state.work, fn
      {_, %{sub: %{} = sub} = work} ->
        if is_map_key(Map.get(sub, :tools, %{}), tool_use_id) do
          case work_origin(work) do
            origin when is_binary(origin) -> {:ok, origin}
            _ -> nil
          end
        end

      _ ->
        nil
    end) ||
      case buffered_subagent_parent(state.wake, tool_use_id) do
        parent when is_binary(parent) ->
          origin =
            case running_subagent(state, parent) do
              {_tool, work} -> work_origin(work)
              nil -> nil
            end || get_in(state.wake, [:origin_run_id]) || fallback_origin_run_id(state)

          if is_binary(origin), do: {:ok, origin}

        nil ->
          nil
      end
  end

  defp subagent_block(sub, %{"type" => "text", "text" => text}, key),
    do: NativeSubagent.item(sub, key, "assistant_message", "completed", %{"text" => text})

  defp subagent_block(sub, %{"type" => "thinking", "thinking" => text}, key),
    do:
      NativeSubagent.item(sub, key, "reasoning", "completed", %{
        "text" => text,
        "streaming" => false
      })

  # Shown as their question card and plan, which reach the parent as prompts.
  defp subagent_block(sub, %{"type" => "tool_use", "name" => name}, _key)
       when name in ["AskUserQuestion", "ExitPlanMode"],
       do: sub

  defp subagent_block(sub, %{"type" => type, "id" => tool_id, "name" => name} = block, _key)
       when type in ["tool_use", "server_tool_use"] do
    {kind, fields} = tool_kind(name, block["input"] || %{}, block["presentation"])
    # Its own name for the tool, for plugins that hear turns, as on the turn's own calls.
    fields = Map.put(fields, "providerToolName", name)
    sub = NativeSubagent.item(sub, tool_id, @item_types[kind], "running", fields)
    Map.put(sub, :tools, Map.put(Map.get(sub, :tools, %{}), tool_id, kind))
  end

  defp subagent_block(sub, %{"tool_use_id" => _} = block, _key),
    do: subagent_result(server_result(block), sub)

  defp subagent_block(sub, _block, _key), do: sub

  defp subagent_result(%{"tool_use_id" => tool_id} = result, sub) do
    case Map.pop(Map.get(sub, :tools, %{}), tool_id) do
      {nil, _} ->
        sub

      {kind, tools} ->
        status = result_status(result)
        fields = result_fields(kind, status, result)

        fields =
          if kind == :tool,
            do: ToolImages.store(fields, result["content"], sub.child),
            else: fields

        sub
        |> NativeSubagent.item(tool_id, @item_types[kind], status, fields)
        |> Map.put(:tools, tools)
    end
  end

  defp subagent_result(_block, sub), do: sub

  defp tool_block(%{"id" => tool_id, "name" => name} = block, state) do
    input = block["input"] || %{}

    # A background command's tool result only says it started; its task ends it. A
    # monitor (the `Monitor` tool) always runs on: it is background work of its own
    # kind, never a command.
    state =
      if (name == "Bash" and input["run_in_background"] == true) or name == "Monitor",
        do:
          put_in(state.work[tool_id], %{
            sub: nil,
            item: nil,
            background: true,
            origin_run_id: work_origin_run_id(state)
          }),
        else: state

    {kind, fields} = tool_kind(name, input, block["presentation"])

    # What a subagent left running says whose it is: a restart that ends it names the
    # subagent to resume (`HalC2.Orchestration.Recovery`).
    fields =
      if owner = block[:owner],
        do: Map.put(fields, "parentItemId", owner),
        else: fields

    ensure_item(state, tool_id, kind, Map.put(fields, :native_name, name))
  end

  # Claude Code names each MCP tool use on its assistant message, in `tool_use_meta`
  # (undeclared by the SDK): the tool's display name, its server's and the server's
  # icon. Each tool_use block carries its entry as `"presentation"`.
  defp with_presentation(content, message) do
    case message["tool_use_meta"] do
      [_ | _] = meta ->
        by_id = for %{"id" => id} = entry <- meta, is_binary(id), into: %{}, do: {id, entry}

        Enum.map(content, fn
          %{"type" => "tool_use", "id" => id} = block when is_map_key(by_id, id) ->
            Map.put(block, "presentation", by_id[id])

          block ->
            block
        end)

      _ ->
        content
    end
  end

  # How an MCP tool call reads: its title and the integration it groups under
  # (`HalC2.Codex.ToolPresentation` gives Codex's the same fields), as Claude names them,
  # else as its `mcp__<server>__<tool>` name does. HAL-C2's own tools are named by the
  # clients.
  defp presentation_fields(name, meta) do
    {server, tool} = mcp_names(name)
    fields = if title = said(meta["display_name"]) || tool, do: %{"title" => title}, else: %{}

    case said(meta["server_display_name"]) || server do
      nil ->
        fields

      server ->
        source =
          %{"key" => "mcp:#{String.downcase(server)}", "name" => server, "kind" => "integration"}

        icon = http_url(meta["icon_url"])

        Map.put(
          fields,
          "toolSource",
          if(icon,
            do: Map.put(source, "icon", %{"_tag" => "themed-logo", "logoUrl" => icon}),
            else: source
          )
        )
    end
  end

  defp said(name) when is_binary(name) and name != "", do: bounded(name, 160)
  defp said(_name), do: nil

  # The server and the tool in an MCP tool's name. A connector of the user's Claude account
  # is `claude_ai_<name>`, which Claude's own name for it leaves out.
  defp mcp_names("mcp__" <> rest) do
    case String.split(rest, "__", parts: 2) do
      [server, tool] when server not in ["", "hal-c2", "hal_c2"] and tool != "" ->
        server = server |> String.replace_prefix("claude_ai_", "") |> String.replace("_", " ")
        {said(server), tool |> String.replace(["_", "-"], " ") |> String.capitalize()}

      _ ->
        {nil, nil}
    end
  end

  defp mcp_names(_name), do: {nil, nil}

  # The approval item's account of why Claude asked: its reason when it says more
  # than the prompt, and in Full access which kind of check still asked
  # (`fullAccessOverride`): an ask rule in the user's permissions, or one of Claude's
  # own safety checks. Claude's other reasons (a hook, its classifier, ...) name none.
  defp request_reason(state, prompt, context) do
    reason =
      case context["decision_reason"] do
        reason when is_binary(reason) ->
          reason = plain_reason(reason)
          if reason != "" and reason != prompt, do: bounded(reason, 2000)

        _ ->
          nil
      end

    override =
      if state.permission_mode == "bypassPermissions" do
        case context["decision_reason_type"] do
          "rule" -> "ask_rule"
          "safetyCheck" -> "provider_check"
          _ -> nil
        end
      end

    Map.reject(%{"reason" => reason, "fullAccessOverride" => override}, fn {_, v} -> is_nil(v) end)
  end

  # Claude's reason without its terminal colours.
  defp plain_reason(reason),
    do: reason |> String.replace(~r/\e\[[0-9;?]*[A-Za-z]/, "") |> String.trim()

  defp bounded(text, max), do: text |> String.trim() |> String.slice(0, max)

  defp http_url(url) when is_binary(url) and byte_size(url) <= 4096 do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] and host != nil ->
        url

      _ ->
        nil
    end
  end

  defp http_url(_url), do: nil

  # The item a tool call shows as: its kind (`TurnWriter.ensure_item/4`) and fields.
  defp tool_kind(name, input, presentation) do
    cond do
      name == "Bash" ->
        {:command, %{"input" => input["command"] || "", "output" => ""}}

      name in @file_tools ->
        {:file, %{"fileName" => input["file_path"] || input["notebook_path"] || name}}

      name in @web_tools ->
        {:web, %{"patterns" => Enum.filter([input["query"], input["url"]], &is_binary/1)}}

      # A skill call reads by the skill it ran; expanding it shows only its
      # arguments as plain text, and a call without arguments does not expand.
      name == "Skill" and is_binary(input["skill"]) and input["skill"] != "" ->
        {:tool,
         %{
           "toolName" => name,
           "title" => "Skill: #{bounded(input["skill"], 160)}",
           "input" => if(is_binary(input["args"]), do: input["args"], else: "")
         }}

      true ->
        {:tool,
         %{"toolName" => name, "input" => input}
         |> Map.merge(presentation_fields(name, presentation || %{}))
         |> then(fn fields ->
           case viewed_image_path(name, input) do
             nil -> fields
             path -> Map.put(fields, "viewedImagePath", path)
           end
         end)}
    end
  end

  @image_extensions ~w(.avif .gif .ico .jpeg .jpg .png .svg .webp)

  # An image Claude reads in the workspace is previewed from its tool call, by path.
  defp viewed_image_path(name, input) when name in ["Read", "Read file"] do
    path = String.trim(input["file_path"] || input["path"] || "")
    image? = String.downcase(Path.extname(path)) in @image_extensions

    if path != "" and String.length(path) <= 4096 and
         not String.contains?(path, ["\n", "\r"]) and image?,
       do: path
  end

  defp viewed_image_path(_name, _input), do: nil

  # What a tool's result puts on its item.
  defp result_fields(kind, _status, result) when kind in [:command, :tool],
    do: %{"output" => result_text(result["content"])}

  defp result_fields(:file, status, result),
    do: FilePatch.ended(status, result_text(result["content"]), result)

  defp result_fields(_kind, _status, _result), do: %{}

  # Claude marks a tool call it did not run, one an explicit steer cut short say, in the
  # message's `tool_result_meta`; each result carries its mark, and a call Claude did not
  # run ends cancelled, not failed as a denied one does (Upstream #15892). One a steer
  # cut short while it ran is marked interrupted (Upstream #34183), and one the user's
  # Stop cut short reads "user-rejected", which only a stopped turn reads as interrupted:
  # it also marks a call the user turned down (Upstream #29801). An unmarked error after
  # a Stop is still the tool's own failure.
  defp result_meta(
         %{"tool_result_meta" => [_ | _] = meta, "message" => %{"content" => [_ | _]}} = message,
         stopped
       ) do
    kinds =
      Map.new(meta, fn
        %{"non_execution_kind" => "user-rejected"} = mark when stopped ->
          {mark["id"], "interrupted"}

        mark ->
          {mark["id"], mark["non_execution_kind"]}
      end)

    update_in(message, ["message", "content"], fn content ->
      Enum.map(content, fn
        %{"type" => "tool_result", "tool_use_id" => id} = block when is_map_key(kinds, id) ->
          Map.put(block, "non_execution_kind", kinds[id])

        block ->
          block
      end)
    end)
  end

  defp result_meta(message, _stopped), do: message

  defp result_status(%{"non_execution_kind" => kind}) when kind in ["cancelled", "interrupted"],
    do: kind

  defp result_status(%{"is_error" => true}), do: "failed"
  defp result_status(_result), do: "completed"

  defp tool_result(state, tool_id, result) do
    state =
      case pending_send(state, tool_id) do
        {nil, state} -> state
        {block, state} -> tool_block(block, state)
      end

    case state.work[tool_id] do
      nil ->
        item_result(state, tool_id, result)

      work ->
        cond do
          result["is_error"] == true or not work.background ->
            work_result(state, tool_id, work, result)

          # A background subagent runs on; the call that started it (SendMessage's, say)
          # is done.
          work.sub ->
            item_result(state, tool_id, result)

          true ->
            launched(state, tool_id, work, result)
        end
    end
  end

  defp background_launch?(%{"type" => "tool_use", "name" => name}) when name in @agent_tools,
    do: true

  defp background_launch?(%{"type" => "tool_use", "name" => "Bash", "input" => input}),
    do: input["run_in_background"] == true

  defp background_launch?(_block), do: false

  # A background launch's acknowledgement: a command's item leaves the turn's items, so
  # the turn's end does not close it, and keeps running with the acknowledgement as its
  # output. A launch that failed ends the work.
  defp launched(state, tool_id, work, result) do
    case Map.pop(state.items, tool_id) do
      {nil, _} ->
        state

      {item, items} ->
        output = result_text(result["content"])

        commit(
          state,
          &[
            Orchestration.upsert(&1, "turn-item", item.id, fn e ->
              Map.put(e, "output", output)
            end)
          ]
        )

        %{state | items: items, work: %{state.work | tool_id => %{work | item: item}}}
    end
  end

  defp work_result(state, tool_id, work, result) do
    status = result_status(result)
    output = result_text(result["content"])
    state = if work.sub, do: end_work(state, tool_id, status, output), else: state
    state = %{state | work: Map.delete(state.work, tool_id)}
    item_result(state, tool_id, result)
  end

  defp item_result(state, tool_id, result) do
    state = unfollow_output(state, tool_id)

    case state.items[tool_id] do
      nil ->
        state

      %{kind: kind} ->
        status = result_status(result)
        output = result_text(result["content"])

        images =
          if kind == :tool,
            do: ToolImages.store(%{}, result["content"], state.thread_id),
            else: %{}

        # A web call's result is not kept on the thread, which shows what it searched
        # for or fetched; plugins that hear turns hear it.
        finish_item(
          state,
          tool_id,
          status,
          &(&1 |> Map.merge(result_fields(kind, status, result)) |> Map.merge(images)),
          if(kind == :web, do: %{"output" => output}, else: %{})
        )
    end
  end

  # `turn`, which is about to start, with what its conversation holds
  # (`HalC2.Claude.ConversationLoad`).
  defp loaded(turn, thread_id),
    do: Map.put(turn, :load, %{base: ConversationLoad.before(thread_id, turn), sent: []})

  # The running turn with what its conversation holds, before the steer `joining` it. A
  # wake's has yet to look it up, as has one that began before an upgrade of the MC in
  # place, which had sent its own messages by then.
  defp loaded_so_far(%{turn: %{load: _} = turn}, _joining), do: turn

  defp loaded_so_far(%{turn: turn, thread_id: thread_id}, joining) do
    sent = ConversationLoad.sent_unrecorded(thread_id, turn, joining)
    put_in(loaded(turn, thread_id).load.sent, prompt: sent)
  end

  # The conversation holds none of what Claude had read by now, only what it has yet to
  # take: the prompt it has not started, and the steers it has not heard.
  defp emptied(%{turn: turn} = state) do
    unread? = fn
      {:prompt, _added} -> not match?(%{prompt: %{started: true}}, turn)
      {uuid, _added} -> List.keymember?(turn[:unheard_steers] || [], uuid, 0)
    end

    turn = loaded_so_far(state, nil)
    load = %{base: ConversationLoad.none(), sent: Enum.filter(turn.load.sent, unread?)}
    record_load(%{state | turn: %{turn | load: load}})
  end

  # The turn's prompt never reached the conversation, which holds what it did before.
  defp unsent_load(%{turn: %{load: load} = turn} = state),
    do:
      record_load(%{
        state
        | turn: %{turn | load: %{load | sent: List.keydelete(load.sent, :prompt, 0)}}
      })

  defp unsent_load(state), do: state

  # A turn's start records its own (`HalC2.Orchestration.TurnWriter`).
  defp record_load(%{turn: turn} = state) do
    commit(state, fn stream ->
      [
        Orchestration.upsert(
          stream,
          "provider-turn",
          turn.ids.provider_turn,
          &(&1 && Map.put(&1, "conversationLoad", ConversationLoad.total(turn.load)))
        )
      ]
    end)

    state
  end

  # A session copied to the folder the project moved to (`moved_source/1`) goes on as
  # `session_id`, with all the one the turn resumed held. Not when the turn is a
  # `/clear`: Claude's new session is then an empty one.
  defp copied(%{copies: from, turn: turn} = state, session_id) when is_binary(from) do
    copy? = turn_session(turn) == from and String.trim(turn[:text] || "") != "/clear"

    %{
      state
      | copies: nil,
        turn: if(copy?, do: Map.put(turn, :on_session, session_id), else: turn)
    }
  end

  defp copied(state, _session_id), do: state

  # Native `/clear` goes on in a new session (Upstream #35054). Where the turn would
  # resume the conversation (`:head`, `:resumed_at`) is a message of the session it
  # left, which a rewind to the turn would ask the new one to resume at (#3320): the
  # turn holds no such point until Claude writes in the new session. A turn continues
  # the session it resumes; a fork's new session holds its parent's messages.
  defp left_session(turn, session_id) do
    continued = turn_session(turn)

    turn = if continued in [nil, session_id], do: turn, else: Map.drop(turn, [:head, :resumed_at])
    Map.put(turn, :on_session, session_id)
  end

  # The session the turn is in: the one Claude reported, or before it does, the one the
  # turn resumes (`left_session/2`).
  defp turn_session(turn),
    do: Map.get(turn, :on_session, if(turn[:fork] == nil, do: turn[:native_thread_id]))

  # The provider turn's message, with the session it is in (`nativeThreadRef`), which a
  # rewind to the turn resumes even after the thread went on in another one (#3396).
  defp recorded_head(provider_turn, head, session) do
    provider_turn
    |> Map.put("nativeTurnRef", Entities.provider_ref(head, "claudeAgent"))
    |> then(
      &if(is_binary(session),
        do: Map.put(&1, "nativeThreadRef", Entities.provider_ref(session, "claudeAgent")),
        else: &1
      )
    )
  end

  # A turn the user stopped before Claude wrote anything leaves the conversation where
  # the turn resumed it, so the head a rollback set, which the run's start cleared, goes
  # back: a later session resumes there again, not at the end of a transcript the
  # rollback cut (Upstream #25695). A turn Claude wrote in moved it on. A failed one
  # keeps it cleared: Claude may have failed on that very head ("No message found with
  # message.uuid"), and resuming the whole conversation is how the thread recovers.
  defp kept_head(%{resumed_at: head, ids: ids}, "interrupted", stream) when is_binary(head),
    do:
      Orchestration.upsert(
        stream,
        "provider-thread",
        ids.provider_thread,
        &Map.put(&1, "nativeConversationHeadRef", Entities.provider_ref(head, "claudeAgent"))
      )

  defp kept_head(_turn, _status, _stream), do: nil

  # A run whose prompt never reached Claude (refused, Claude did not start, or the run
  # ended while Claude started) leaves the provider thread as the run found it: what
  # other agents did since Claude last ran is still to be handed over, and a rollback's
  # head is still where Claude resumes (Upstream #25660). The run's start had moved both
  # on (`HalC2.Orchestration`).
  #
  # A start that outlived its caller's timeout can end after the next run started and
  # moved them on for itself. That run resumed Claude where it is now, so the head stays
  # its own; it counted what to hand over from this run, so what this one did not send
  # is still owed. What that run was handed is handed once more: a repeat costs less
  # than context Claude never sees.
  defp unsent(state, turn) do
    own = turn.run_ordinal

    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "provider-thread", turn.ids.provider_thread, fn
          %{"lastRunOrdinal" => ^own} = thread ->
            thread
            |> Map.put("lastRunOrdinal", turn[:seen_run_ordinal])
            # Nor did the history the run handed over: its mark goes, so the next run
            # resumes the conversation and hands that over again (`Handoff.plan/6`). A
            # mark the run found stands again: what it stands for is still unconfirmed.
            |> then(fn thread ->
              if thread["unconfirmedRunId"] == turn.ids.run,
                do:
                  thread
                  |> Map.drop(["unconfirmedRunId", "unconfirmedSince"])
                  |> Map.merge(Map.get(turn, :seen_mark, %{})),
                else: thread
            end)
            |> then(fn thread ->
              if head = unsent_head(state, turn),
                do:
                  Map.put(
                    thread,
                    "nativeConversationHeadRef",
                    Entities.provider_ref(head, "claudeAgent")
                  ),
                else: thread
            end)

          %{"lastRunOrdinal" => later} = thread when is_integer(later) and later > own ->
            Map.put(thread, "lastRunOrdinal", turn[:seen_run_ordinal])

          _ ->
            nil
        end)
      ]
    end)
  end

  # The head an unsent run puts back: the one its turn was to resume at, or the one
  # set aside when the turn went fresh instead — unless a fresh process remains, whose
  # new conversation is what the thread resumes now.
  defp unsent_head(_state, %{head: head}) when is_binary(head), do: head

  defp unsent_head(%{session: session}, turn) when is_pid(session),
    do: if(Process.alive?(session), do: nil, else: turn[:unsent_head])

  defp unsent_head(_state, turn), do: turn[:unsent_head]

  # Whether nothing in the turn could have been answered, its prompt unstarted: Claude
  # neither wrote nor began a message in it, ended no turn of its own, runs no wake,
  # and was sent no steer. An answer's size is otherwise never reported, as only the
  # result that ends the user's turn reports one (`record_usage/2`).
  defp answerless?(%{turn: turn, wake: wake}) do
    not Map.get(turn, :answered, false) and not match?(%{open: true}, wake) and
      Map.get(turn.prompt, :steers, []) == []
  end

  # The turn's prompt went out but Claude never took it, and nothing in the turn
  # could have been answered: as far as the conversation goes the turn never ran.
  defp prompt_unstarted?(%{turn: %{prompt: %{started: false}}} = state),
    do: answerless?(state)

  defp prompt_unstarted?(_state), do: false

  # The run's failure when its session could not start: how its program ended, or why
  # none was started, without the terms such a reason may hold (`ProviderEnding.words/1`).
  defp start_refused({:shutdown, _} = reason), do: unstarted_failure(reason)
  defp start_refused(reason), do: start_failure("Claude", ProviderEnding.words(reason))

  # Claude Code's refusal to bypass permissions as root, which it explains only on stderr.
  @root_refusal "--dangerously-skip-permissions cannot be used with root/sudo privileges " <>
                  "for security reasons"

  # The failure of a Claude that ended before it answered. A refusal of full access is said
  # alone: the rest of what it printed is in the MC's log (upstream #23804).
  defp unstarted_failure({:shutdown, {:exited, _status, stderr}} = reason)
       when is_binary(stderr) do
    if String.contains?(stderr, @root_refusal),
      do:
        "Full access cannot be used with root or sudo privileges. Claude said: #{@root_refusal}",
      else: ProviderEnding.failure("Claude", reason)
  end

  defp unstarted_failure(reason), do: ProviderEnding.failure("Claude", reason)

  # Where a Claude that cannot be started is fixed.
  defp binary_hint, do: HalC2.Subprocess.Priority.binary_hint("Claude")

  defp answered(state), do: put_in(state.turn[:answered], true)

  defp end_turn(state, status, failure, opts \\ []) do
    state = flush(state)

    # A stop that a usage limit landed on ends the turn "failed", and drops them as well.
    state =
      if status == "interrupted" or state.interrupted,
        do: announce_unheard_steers(state),
        else: state

    # Items and prompts still open when the turn ends are closed with it; background
    # work goes on after a completed turn, or one Claude never started (`:keep_background`).
    state =
      if status == "completed" or opts[:keep_background],
        do: end_each(state, &(not &1.background), status),
        else: end_work(state, status)

    state = close_open_items(state, status)

    state =
      Enum.reduce(Map.keys(state.requests), state, &resolve_request(&2, &1, nil, "cancelled"))

    commit(state, fn stream ->
      head = state.turn[:head]

      [
        measured(state, stream, status),
        head &&
          Orchestration.upsert(
            stream,
            "provider-turn",
            state.turn.ids.provider_turn,
            &recorded_head(&1, head, turn_session(state.turn))
          ),
        head && kept_head(state.turn, status, stream)
      ]
    end)

    # Claude's own word that it never started a turn for the prompt, recorded on the
    # run before it ends: no answer or usage report follows, so the handoff's room
    # keeps no reserve for one (`HalC2.Orchestration.Handoff.room/3`).
    if opts[:never_started] do
      unsent_load(state)

      commit(state, fn stream ->
        [
          Orchestration.upsert(
            stream,
            "run",
            state.turn.ids.run,
            &Map.put(&1, "turnNeverStarted", true)
          )
        ]
      end)
    end

    # Only a wake waiting for its own run outlives the turn; one the thread refused it
    # meanwhile goes on as between turns next, before anything sees the run end.
    wake = if match?(%{buffer: [_ | _]}, state.wake), do: state.wake
    if match?(%{refused: true}, wake), do: send(self(), {:wake_refused, wake.message_id})
    finish(state, status, failure)

    Map.merge(state, %{
      turn: nil,
      items: %{},
      blocks: %{},
      requests: %{},
      wake: wake,
      goal_held: nil
    })
  end

  # Claude took a steer in when it says it started it, or a result names it; until then
  # a stop may drop it (`announce_unheard_steers/1`).
  defp steer_heard(%{turn: %{unheard_steers: [_ | _] = steers}} = state, message) do
    case heard(message) do
      [] -> state
      uuids -> put_in(state.turn.unheard_steers, Enum.reject(steers, &(elem(&1, 0) in uuids)))
    end
  end

  defp steer_heard(state, _message), do: state

  defp heard(%{"type" => "command_lifecycle", "command_uuid" => uuid, "state" => "started"}),
    do: [uuid]

  defp heard(%{"type" => "result"} = result),
    do: List.wrap(result["user_message_uuids"]) ++ List.wrap(result["user_message_uuid"])

  defp heard(_message), do: []

  # A turn stopped before Claude took in the steers sent to it (one waiting out a
  # foreground command, say) may have dropped them, and the next turn would never see
  # them (Upstream #23807): the thread quotes each and asks for it again.
  defp announce_unheard_steers(%{turn: %{unheard_steers: [_ | _] = steers} = turn} = state) do
    texts = for {_uuid, text} <- Enum.reverse(steers), do: text

    titles =
      {"Claude may not have received your steer", "Claude may not have received your steers"}

    fields =
      UnreadSteers.notice(texts, titles, "The turn stopped before Claude confirmed it received")

    native = "unheard-steers:#{turn.ids.provider_turn}"

    state
    |> ensure_item(native, :notice, fields)
    |> finish_item(native, "completed", & &1)
    |> put_in([:turn, :unheard_steers], [])
  end

  defp announce_unheard_steers(state), do: state

  defp block_key(message_id, index), do: "#{message_id}:#{index}"

  # Claude sends a complete message one block per event, each under the message's id, so
  # a block's index in the message counts the blocks that came before it under that id
  # (`last`, `{id, count}`). Returns the blocks with their indexes, and the new `last`.
  defp placed(last, id, content) do
    from =
      case last do
        {^id, count} when is_binary(id) -> count
        _ -> 0
      end

    {Enum.with_index(content, from), {id, from + length(content)}}
  end

  # Claude says a task ended: its work ends with the task's summary.
  defp task_notification(task, state, opts \\ []) do
    tool = state.tasks[task["task_id"]] || task["tool_use_id"]
    status = Map.get(@task_status, task["status"], "failed")
    work = state.work[tool]

    state =
      if work,
        do: end_work(state, tool, status, task["summary"], summary: true, usage: task["usage"]),
        else: state

    state =
      if state.turn == nil and Keyword.get(opts, :record_wake_origin?, true) and
           not Map.has_key?(state, :replaying) do
        case work_origin(work) do
          origin when is_binary(origin) ->
            Map.update(state, :wake_origins, [origin], &(&1 ++ [origin]))

          _ ->
            state
        end
      else
        state
      end

    %{
      state
      | tasks: Map.delete(state.tasks, task["task_id"]),
        finished_tasks: MapSet.put(Map.get(state, :finished_tasks, MapSet.new()), task["task_id"])
    }
  end

  # The wake waiting for its run holds the task's start (`receive_message/2`).
  defp buffered_task?(%{buffer: buffer}, task_id) when is_list(buffer) do
    Enum.any?(
      buffer,
      &match?(%{"type" => "system", "subtype" => "task_started", "task_id" => ^task_id}, &1)
    )
  end

  defp buffered_task?(_wake, _task_id), do: false

  # Claude registered a task for a tool call: a subagent's or a command's, which says
  # whether it runs in the background. Other tasks (a workflow, say) show as subagents.
  # Ambient tasks, such as watchers, are not activity.
  defp task_started(state, %{"task_id" => task_id} = task) do
    state =
      state
      |> release_restarted(task_id)
      |> Map.update(:finished_tasks, MapSet.new(), &MapSet.delete(&1, task_id))

    tool = task["tool_use_id"] || task_id
    background? = task["is_backgrounded"] == true
    state = follow_output(state, tool, task)

    cond do
      task["ambient"] == true or task["skip_transcript"] == true ->
        %{state | tasks: Map.put(state.tasks, task_id, nil)}

      work = state.work[tool] ->
        work = %{work | background: work.background or background?}
        # Claude's name for the subagent, which a later SendMessage addresses.
        if work.sub, do: name_subagent(state, work.sub, task_id)

        %{
          state
          | work: Map.put(state.work, tool, work),
            tasks: Map.put(state.tasks, task_id, tool)
        }

      background? and match?(%{kind: :command}, state.items[tool]) ->
        work = %{sub: nil, item: nil, background: true, origin_run_id: work_origin_run_id(state)}

        %{
          state
          | work: Map.put(state.work, tool, work),
            tasks: Map.put(state.tasks, task_id, tool)
        }

      task["task_type"] == "local_bash" ->
        %{state | tasks: Map.put(state.tasks, task_id, nil)}

      # A subagent that reported completion and that Claude resumes under its own task,
      # as it does once work the subagent left running ends, even while this thread is
      # idle: the same subagent runs again (Upstream #23831).
      entity = resumable(state, task_id) ->
        resume_subagent(with_ids(state), tool, task, entity)

      true ->
        # A subagent the MC missed launching, resumed by a SendMessage: what it was sent
        # opens its thread.
        {send, state} = pending_send(state, tool)
        prompt = get_in(send || %{}, ["input", "message"])

        subagent_task(
          with_ids(state),
          tool,
          if(prompt, do: Map.put(task, "prompt", prompt), else: task)
        )
    end
  end

  # A command's output while it runs, which Claude writes to a file of the task's.
  defp follow_output(state, tool, %{"task_type" => "local_bash", "task_id" => task_id} = task) do
    session = task["session_id"] || state.session_id

    outputs =
      state |> Map.get(:outputs, %{}) |> Map.filter(fn {_, pid} -> Process.alive?(pid) end)

    with %{kind: :command, id: item_id} <- state.items[tool],
         false <- is_map_key(outputs, tool),
         {:ok, pid} <-
           TaskOutput.start(state[:output_root], session, task_id, {state.thread_id, item_id}) do
      Map.put(state, :outputs, Map.put(outputs, tool, pid))
    else
      _ -> state
    end
  end

  defp follow_output(state, _tool, _task), do: state

  # The command ends: what it printed last is read before its item closes.
  defp unfollow_output(state, tool) do
    case state do
      %{outputs: %{^tool => pid} = outputs} ->
        TaskOutput.stop(pid)
        %{state | outputs: Map.delete(outputs, tool)}

      _ ->
        state
    end
  end

  defp name_subagent(state, sub, task_id) do
    commit(state, fn stream ->
      [
        Orchestration.upsert(stream, "subagent", sub.id, fn
          nil -> nil
          entity -> Map.put(entity, "nativeTaskId", task_id)
        end)
      ]
    end)
  end

  # No run to join: nothing is recorded.
  defp resume_subagent(%{turn: nil, last_ids: nil} = state, _tool, _task, _entity), do: state

  # Claude resumed it with no message of its own, so its thread gets none.
  defp resume_subagent(state, tool, %{"task_id" => task_id} = task, entity) do
    state = flush(state)
    sub = NativeSubagent.resume(work_ids(state), entity, nil)

    work = %{
      sub: sub,
      item: nil,
      background: task["is_backgrounded"] != false,
      origin_run_id: work_origin_run_id(state),
      model_unknown: entity["model"] == nil
    }

    %{
      state
      | work: Map.put(state.work, tool, work),
        tasks: Map.put(state.tasks, task_id, tool)
    }
  end

  # No run to join: nothing is recorded.
  defp subagent_task(%{turn: nil, last_ids: nil} = state, _tool, _task), do: state

  defp subagent_task(state, tool, %{"task_id" => task_id} = task) do
    state = flush(state)

    sub =
      NativeSubagent.start(work_ids(state), tool, %{
        "prompt" => task["prompt"] || task["description"],
        "title" => task["description"],
        "effort" => nil
      })

    name_subagent(state, sub, task_id)

    work = %{
      sub: sub,
      item: nil,
      background: task["is_backgrounded"] != false,
      origin_run_id: work_origin_run_id(state),
      unreported: if(forked_skill?(task), do: :model),
      model_unknown: true,
      workflow: non_empty(task["workflow_name"], nil)
    }

    %{
      state
      | work: Map.put(state.work, tool, work),
        tasks: Map.put(state.tasks, task_id, tool)
    }
  end

  # A skill Claude runs in a subagent of its own (`context: fork`) starts with no call, under
  # the skill's command as its description. Nothing says what model it runs on.
  defp forked_skill?(%{"task_type" => "local_agent", "description" => "/" <> skill} = task),
    do: task["tool_use_id"] == nil and skill != ""

  defp forked_skill?(_task), do: false

  # A running subagent replied, so its transcript may already say the effort it runs at.
  # A few of its messages are enough to find that; its end asks once more.
  @effort_looks 5

  defp hear_effort(state, parent) do
    with {tool, %{unreported: :effort} = work} <- running_subagent(state, parent),
         looks when looks < @effort_looks <- Map.get(work, :looks, 0) do
      left = if report_subagent(state, tool, work, "completed") != :read, do: :effort
      work = Map.merge(work, %{unreported: left, looks: looks + 1})
      put_in(state.work[tool], work)
    else
      _ -> state
    end
  end

  # Each reply of a subagent names the model it ran on, which its launch may not have. The
  # work of an MC from before `model_unknown` does not say, and its record is asked.
  defp hear_model(state, parent, model) when is_binary(model) and model != "<synthetic>" do
    with {tool, %{sub: sub} = work} <- running_subagent(state, parent),
         true <- Map.get(work, :model_unknown, true) do
      instance = Entities.instance(work_ids(state))
      NativeSubagent.name_model(sub, Provider.slug(model, instance))
      put_in(state.work[tool], Map.put(work, :model_unknown, false))
    else
      _ -> state
    end
  end

  defp hear_model(state, _parent, _model), do: state

  # What Claude left out of a subagent's launch is in its transcript: `:read` once it was.
  defp report_subagent(state, tool, %{sub: sub, unreported: what}, status) when what != nil do
    reviewing? =
      match?(%{turn: %{sandbox: true}}, state) or match?(%{turn: %{review_sandbox: true}}, state)

    with false <- reviewing?,
         {task_id, ^tool} <- Enum.find(state.tasks, &(elem(&1, 1) == tool)) do
      instance = Entities.instance(work_ids(state))

      read_transcript(%{
        sub: Map.take(sub, [:id, :thread, :child]),
        what: what,
        dir: Provider.config_dir(instance, state[:cwd]),
        session: state.session_id,
        task: task_id,
        instance: instance,
        # A reply may be heard before it is on disk.
        again: status == "completed"
      })
    else
      _ -> :ok
    end
  end

  defp report_subagent(_state, _tool, _work, _status), do: :ok

  defp read_transcript(%{sub: sub, instance: instance} = report) do
    case SubagentTranscript.read(report.dir, report.session, report.task) do
      {:ok, %{model: model}} when report.what == :model and model != nil ->
        NativeSubagent.reported(sub, %{"model" => Provider.slug(model, instance)})
        :read

      {:ok, %{effort: effort}} when report.what == :effort ->
        if effort,
          do:
            NativeSubagent.reported(sub, %{"effort" => effort}, fn model ->
              Provider.offers_option?(model, "effort", instance)
            end)

        :read

      _ when report.again ->
        wait = Application.get_env(:hal_c2, :claude_transcript_flush_ms, @transcript_flush_ms)
        Process.send_after(self(), {:subagent_transcript, %{report | again: false}}, wait)

      _ when report.what == :model ->
        Logger.warning("claude #{sub.thread}: no model in the transcript of skill #{report.task}")

      _ ->
        :ok
    end
  end

  # Ends all work with `status`, cut off with the process or the turn that ran it, and
  # clears queued wake origins and the wakeup Claude scheduled, which goes with its process.
  defp end_work(state, status) when is_binary(status) do
    state
    |> end_each(fn _ -> true end, status, cut_off: true)
    |> finish_members(status)
    |> put_wakeup(nil)
    |> Map.put(:wake_origins, [])
  end

  # The members of workflows whose process is gone: nothing more will come of them.
  defp finish_members(state, status) do
    for {_, flow} <- state.workflows,
        do: WorkflowMembers.finish_all(flow, status, member_writer())

    %{state | workflows: %{}}
  end

  # Ends the work `which` picks with `status`. Held notices go first, so a command Claude
  # already reported ended keeps its own status and summary when a stop, a rewind or the
  # CLI's exit ends the rest.
  defp end_each(state, which, status, opts \\ []) do
    state = release_notices(state)

    Enum.reduce(state.work, state, fn {tool, work}, state ->
      if which.(work), do: end_work(state, tool, status, nil, opts), else: state
    end)
  end

  # Ends one piece of work: its subagent with the task's `result`, or its command item.
  defp end_work(state, tool, status, result, opts \\ []) do
    state = unfollow_output(state, tool)
    {members, state} = end_members(state, tool, status, opts[:usage])

    case state.work[tool] do
      %{sub: %{} = sub} ->
        sub = if stopped?(state, status), do: cut_short(sub), else: sub
        opts = Keyword.put(opts, :running, members)
        NativeSubagent.finish(sub, status, without_tools_note(result), opts)
        report_subagent(state, tool, state.work[tool], status)

      %{item: %{id: item_id, node: node_id}} ->
        # What it printed, when that was followed, says more than Claude's summary.
        printed = Orchestration.CommandTail.get(state.thread_id, item_id)
        output = if printed in [nil, ""], do: result, else: printed

        end_item(state, item_id, node_id, status, fn item ->
          item = if opts[:cut_off], do: Orchestration.Recovery.cut_off(item), else: item
          if output, do: Map.put(item, "output", output), else: item
        end)

        Orchestration.CommandTail.delete(state.thread_id, item_id)

      _ ->
        :ok
    end

    state = %{
      state
      | work: Map.delete(state.work, tool),
        tasks: Map.new(state.tasks, fn {task, t} -> {task, if(t != tool, do: t)} end)
    }

    put_workflows(state, state.workflows)
  end

  # Claude Code opens a subagent's result with a note to the model that called it, on
  # the tools the subagent used. It is not part of the answer (upstream #34821).
  @tools_note ~r/\A\s*<tools-used-before-summary>[^<]*<\/tools-used-before-summary>\s*/

  defp without_tools_note(result) when is_binary(result),
    do: String.replace(result, @tools_note, "")

  defp without_tools_note(result), do: result

  # A subagent was stopped when it ends cancelled or interrupted, or ends in any way while
  # the user stops its turn: an unmarked error from its own call after a Stop fails the
  # subagent, but the Stop still cut its tools short (Upstream #29801).
  defp stopped?(state, status),
    do: status in ["cancelled", "interrupted"] or (state.turn != nil and state.interrupted)

  # The tool calls a stopped subagent has open were cut short: they end interrupted, as
  # the turn's own do, not as the subagent itself ended.
  defp cut_short(sub) do
    sub
    |> Map.get(:tools, %{})
    |> Enum.reduce(sub, fn {tool_id, kind}, sub ->
      NativeSubagent.item(sub, tool_id, @item_types[kind], "interrupted", %{})
    end)
    |> Map.put(:tools, %{})
  end

  # The instance's Auto-compact after (`autoCompactWindow`), else the window Claude's
  # environment sets, goes with the launch (`Provider.auto_compact/3`).
  defp auto_compact(launch, instance) do
    Provider.auto_compact(
      launch,
      HalC2.Settings.instance_setting(instance, "autoCompactWindow"),
      Provider.env_value(instance, "CLAUDE_CODE_AUTO_COMPACT_WINDOW")
    )
  end

  # What Claude's own settings say of compacting, for the turn's meter. It is no part of
  # the launch: a settings file edited between turns needs no new process. A sandbox's
  # Claude has settings of its own, and an untrusted project's are not read.
  defp own_compaction(launch, turn) do
    if Map.get(turn, :sandbox) != true and Map.get(turn, :review_sandbox) != true,
      do:
        Provider.own_compaction(
          launch,
          Entities.instance(turn.ids),
          if(launch[:trusted], do: Map.get(turn, :cwd))
        )
  end

  # The ids work joins: the running turn's, or between turns the latest one's.
  defp work_ids(%{turn: %{ids: ids}}), do: ids
  defp work_ids(state), do: state.last_ids

  # Fills in the latest turn's ids from the thread when this runtime has not run one
  # (it started, or was upgraded, after that turn): the latest run that began, not a
  # queued one, which has no attempt yet (a held one is numbered above the run that ran).
  defp with_ids(%{turn: nil, last_ids: nil} = state) do
    stream = HalC2.Streams.state(state.thread_id)

    case stream
         |> StreamState.list("run")
         |> Enum.reject(&(&1["status"] == "queued"))
         |> HalC2.Projection.Shell.latest_run() do
      nil ->
        state

      run ->
        ids = %{
          driver: driver(),
          instance: run["providerInstanceId"] || driver(),
          thread: state.thread_id,
          run: run["id"],
          attempt: run["activeAttemptId"],
          root_node: run["rootNodeId"],
          provider_thread: run["providerThreadId"]
        }

        state
        |> Map.put(:last_ids, ids)
        |> Map.put(:usage_instance, resolved_instance(Entities.instance(ids)))
    end
  end

  defp with_ids(state), do: state

  defp result_text(content) when is_binary(content), do: content

  defp result_text(content) when is_list(content),
    do: Enum.map_join(content, "", fn block -> block["text"] || "" end)

  defp result_text(_), do: ""
end
