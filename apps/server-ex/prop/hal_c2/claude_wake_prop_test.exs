defmodule HalC2.ClaudeWakePropTest do
  @moduledoc """
  A state machine over the turns one Claude thread (`HalC2.Claude.ThreadRuntime`)
  runs by itself (wakes), on the fake CLI in `test/support/fake_claude.py`: the
  user's own turns, a wake Claude opens and ends between turns (at once, or after
  its run started), and a wake the user's next turn takes over, where Claude answers
  the user's message as a turn of its own after the wake's result ("steer"), or folds
  it into the wake turn so that one result answers both ("fold", Upstream #28010),
  or had already ended the wake before the user's turn started, where a subagent the
  wake launched in the background may finish during the user's turn, before the wake's
  run has replayed its launch (Upstream #23561). A wake also leaves a command or a
  subagent running that the thread waits on (`hal_c2_background_wait`), whose end Claude
  answers in a wake of its own, never answers, or the user's next turn comes first; until
  one of those, that work holds the thread working (#3719). Or the user stops the thread, rewinds
  it, or its CLI exits while the notice is held: the work still ends as Claude
  reported it, and the next user turn starts a new process. Or a wake ends on a
  gateway's cooldown ("(reset after 4m 6s)", a wrapped 503, a direct 429, or a proxy's
  credentials all cooling down, with or without a cooldown of the pool's) while the
  user's turn holds the thread, and its run replays it some time later (#1849). Or a
  wake fails on a gateway's limit with the conversation's window all but full, and the
  next user turn starts a new conversation, which stops Claude's session; a wake that
  user turn takes over is then held by a runtime without a session, and its run
  replays what Claude said, cut short (#2736). Or the CLI exits while such a wake waits
  for its run, and the subagent the wake launched goes with it (#2740). Or a wake
  answers background commands earlier wake runs left, maybe with a user turn since,
  and the thread refuses it (every try of its delivery fails), while Claude is still in
  it: Claude launches commands in it before and after the refusal, and reports them
  ended before its result. Or Claude ends a wake before the user's next turn starts,
  and the thread refuses the wake's run while that turn still runs (Upstream #28173),
  or the wake's run queues behind that turn and the user cancels it before it starts
  (Upstream #30114). Or the MC stops while a wake Claude ended between turns waits for
  its delivery to ask for its run: the delivery goes with that MC, and the next one
  adopts Claude's program (it runs durable) with the wake (#3108). Or the delivery had
  landed, its run queued behind the user's turn, when the MC stopped: the next one
  adopts the program in that turn, the wake's run still queued, and delivers the wake
  again, which the thread already has. Or the user picks another model during their
  turn and Claude finishes the turn as it takes the change, confirming it after the
  turn's result (Upstream #34498), or confirms it while a wake waits for its run, in
  the wake or after its result.

  The promise: every run ends once Claude has said all it will, with no run left
  running or queued (but the ones the user cancelled), no subagent or command left
  running, and the runtime holding no turn, no wake and no notice; each user message reaches Claude once, and a wake's run
  sends Claude nothing. A wake's gateway cooldown resets that long after its result
  arrived, however long its run waited; a reset only inside a proxy's nested last
  error leaves the reset unknown. A user turn after a full window starts a new
  conversation. A wake answers the runs whose commands it was told of (`originRunId`,
  and `originRunIds` for several); the work it starts is the first one's, even once the
  thread refused it; and what a refused wake ends leaves no origin behind for a later
  wake (`:wake_origins`). A wait on the thread (`hal_c2_thread_wait`) while work
  it awaits holds it ends with the run that ended the hold, never before it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery

  @moduletag timeout: :infinity

  @tid "claude-wake-thread"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  # The runtime's clock (`:claude_clock`) starts here; a gateway wake moves it on.
  @epoch DateTime.to_unix(~U[2026-09-24 13:00:00Z])
  @cooldown_s 4 * 60 + 6
  @pool_429 "API Error: Request rejected (429) · All credentials for model claude-opus-5-5 are cooling down"

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "every Claude run ends, whether Claude wakes by itself or a user turn takes the wake over",
    numtests: HalC2.Prop.numtests(30),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            # A case that failed while the MC stopped (`restarted/0`) must not leave it so.
            Recovery.leaving(false)
            stop_runtime()
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("claude-wake")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    prompts = Path.join(home, "prompts.log")
    Process.put(:prompts, prompts)
    # "hold the turn" ends once the gate file "turn-released" is here.
    gate = Path.join(home, "gate")
    File.mkdir_p!(gate)
    Process.put(:gate, gate)
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, @epoch)
    Process.put(:clock, clock)
    HalC2.Prop.put_env(:claude_clock, fn -> :atomics.get(clock, 1) end)
    # Durable, so Claude's program outlives the MC that started it (`restarted/0`).
    HalC2.Prop.put_env(:durable_programs, true)
    # The shim's watcher ignores TERM, so its `sleep` outlives the case by one look.
    HalC2.Prop.put_env(:durable_look_seconds, 1)

    # Every result reports its usage, as Claude's do (`claude_says/1` too): a thread
    # whose runs report none fills its assumed window within a few runs, and each turn
    # after starts a new conversation (`HalC2.Orchestration.Handoff.room/3`).
    HalC2.Prop.put_env(:claude_command, [
      "env",
      "FAKE_CLAUDE_PROMPT_LOG=#{prompts}",
      "FAKE_CLAUDE_USAGE=1",
      "FAKE_CLAUDE_GATE=#{gate}",
      "python3",
      "-u",
      @fake_claude
    ])

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Orchestration.Wake,
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Claude",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok
  end

  # --- model ----------------------------------------------------------------------

  # runs: the thread's runs, every one ended. prompts: the user messages Claude got.
  # n: the next message number. live: whether Claude has a process. failed: the runs
  # a gateway's cooldown ended. cancelled: the runs the user cancelled from the queue.
  # full: whether the last run reported a full window, so the next user turn starts a
  # new conversation.
  def initial_state,
    do: %{runs: 0, prompts: 0, n: 1, live: false, failed: 0, cancelled: 0, full: false}

  # Claude wakes only once it has a process, which a user turn starts.
  def command(%{live: false, n: n}), do: {:call, __MODULE__, :user_turn, [n]}

  # After a full window the next user turn starts a new conversation: a take-over
  # then mostly has the wake launch a subagent (#2736), without starving the rest.
  def command(%{full: true, n: n}) do
    frequency([
      {2, {:call, __MODULE__, :user_turn, [n]}},
      {2, {:call, __MODULE__, :wake, [oneof([:at_once, :after_its_run_started])]}},
      {8,
       {:call, __MODULE__, :take_over,
        [
          n,
          frequency([
            {6, :ended_with_subagent},
            {1, :exited_with_subagent},
            {1, :steer},
            {1, :fold},
            {1, :ended}
          ])
        ]}},
      {2,
       {:call, __MODULE__, :awaited_work,
        [
          n,
          oneof([:command, :subagent]),
          oneof([:answered, :unanswered, :user_first, :stopped, :rolled_back, :exited])
        ]}},
      {1,
       {:call, __MODULE__, :gateway_wake,
        [n, oneof([503, 429, :pool, :nested]), integer(0, 7200)]}},
      {1, {:call, __MODULE__, :fill_window, []}},
      {1,
       {:call, __MODULE__, :refused_wake,
        [n, oneof([:user_turn, :none]), oneof([:one, :one_awaited, :two_awaited])]}},
      {1, {:call, __MODULE__, :refused_in_turn, [n]}},
      {1, {:call, __MODULE__, :cancelled, [n]}},
      {1, {:call, __MODULE__, :restarted, [n, oneof([:held, :landed])]}}
    ])
  end

  def command(%{n: n}) do
    frequency([
      {2, {:call, __MODULE__, :user_turn, [n]}},
      {2, {:call, __MODULE__, :wake, [oneof([:at_once, :after_its_run_started])]}},
      {3,
       {:call, __MODULE__, :take_over,
        [n, oneof([:steer, :fold, :ended, :ended_with_subagent, :exited_with_subagent])]}},
      {4,
       {:call, __MODULE__, :awaited_work,
        [
          n,
          oneof([:command, :subagent]),
          oneof([:answered, :unanswered, :user_first, :stopped, :rolled_back, :exited])
        ]}},
      {1,
       {:call, __MODULE__, :gateway_wake,
        [n, oneof([503, 429, :pool, :nested]), integer(0, 7200)]}},
      {4, {:call, __MODULE__, :fill_window, []}},
      {2,
       {:call, __MODULE__, :refused_wake,
        [n, oneof([:user_turn, :none]), oneof([:one, :one_awaited, :two_awaited])]}},
      {2, {:call, __MODULE__, :refused_in_turn, [n]}},
      {2, {:call, __MODULE__, :cancelled, [n]}},
      {2, {:call, __MODULE__, :restarted, [n, oneof([:held, :landed])]}},
      {2, {:call, __MODULE__, :model_change, [n]}},
      {2, {:call, __MODULE__, :wake_model_change, [oneof([:before_result, :after_result])]}}
    ])
  end

  # Shrinking keeps a wake behind the user turn that started Claude's process.
  def precondition(%{live: false}, {:call, _, fun, _args}), do: fun == :user_turn
  def precondition(_state, _call), do: true

  # Every run but `fill_window`'s reports room in the window, and a user turn's starts
  # the new conversation.
  def next_state(state, result, call),
    do: %{counted(state, result, call) | full: match?({:call, _, :fill_window, []}, call)}

  defp counted(state, _result, {:call, _, :fill_window, []}),
    do: %{state | runs: state.runs + 1, failed: state.failed + 1}

  defp counted(state, _result, {:call, _, :user_turn, [_n]}),
    do: %{state | runs: state.runs + 1, prompts: state.prompts + 1, n: state.n + 1, live: true}

  defp counted(state, _result, {:call, _, :wake, [_how]}), do: %{state | runs: state.runs + 1}

  # The user's run only: Claude's confirmation of the new model opens no wake.
  defp counted(state, _result, {:call, _, :model_change, [_n]}),
    do: %{state | runs: state.runs + 1, prompts: state.prompts + 1, n: state.n + 1}

  # The wake's run only: the confirmation landing in it opens no other.
  defp counted(state, _result, {:call, _, :wake_model_change, [_where]}),
    do: %{state | runs: state.runs + 1}

  # The wake's run, behind the user's when its delivery had landed.
  defp counted(state, _result, {:call, _, :restarted, [_n, :held]}),
    do: %{state | runs: state.runs + 1}

  defp counted(state, _result, {:call, _, :restarted, [_n, :landed]}),
    do: %{state | runs: state.runs + 2, prompts: state.prompts + 1, n: state.n + 1}

  # The user's run, and the wake's, which the user cancelled.
  defp counted(state, _result, {:call, _, :cancelled, [_n]}),
    do: %{
      state
      | runs: state.runs + 2,
        cancelled: state.cancelled + 1,
        prompts: state.prompts + 1,
        n: state.n + 1
    }

  # The user's run only: the refused wake has none.
  defp counted(state, _result, {:call, _, :refused_in_turn, [_n]}),
    do: %{state | runs: state.runs + 1, prompts: state.prompts + 1, n: state.n + 1}

  # The user's run and the wake's, queued behind it.
  defp counted(state, _result, {:call, _, :take_over, [_n, _how]}),
    do: %{state | runs: state.runs + 2, prompts: state.prompts + 1, n: state.n + 1}

  # The user's run, and the wake's, which the cooldown fails.
  defp counted(state, _result, {:call, _, :gateway_wake, [_n, _status, _delay]}),
    do: %{
      state
      | runs: state.runs + 2,
        failed: state.failed + 1,
        prompts: state.prompts + 1,
        n: state.n + 1
    }

  # The wake that launched the work, then Claude's answer or the user's turn.
  defp counted(state, _result, {:call, _, :awaited_work, [_n, _kind, :answered]}),
    do: %{state | runs: state.runs + 2}

  defp counted(state, _result, {:call, _, :awaited_work, [_n, _kind, :unanswered]}),
    do: %{state | runs: state.runs + 1}

  defp counted(state, _result, {:call, _, :awaited_work, [_n, _kind, :user_first]}),
    do: %{state | runs: state.runs + 2, prompts: state.prompts + 1, n: state.n + 1}

  # Stopped, rewound or exited: the wake's run only, and no process until a user turn.
  defp counted(state, _result, {:call, _, :awaited_work, [_n, _kind, _gone]}),
    do: %{state | runs: state.runs + 1, live: false}

  # The wake runs that launched the commands, and the user's turn; the refused wake
  # has no run. The wake runs come first and report room, so after a full window the
  # user's turn resumes the conversation, as after any `wake`.
  defp counted(state, _result, {:call, _, :refused_wake, [_n, between, works]}) do
    turn = if between == :user_turn, do: 1, else: 0
    wakes = if works == :two_awaited, do: 2, else: 1

    %{
      state
      | runs: state.runs + wakes + turn,
        prompts: state.prompts + turn,
        n: state.n + turn
    }
  end

  def postcondition(_state, {:call, _, :awaited_work, _}, %{held: false}), do: false

  # A confirmation a buffering wake gets leaves it as open as it was, and its one run
  # shows what Claude said in the wake and nothing of the confirmation.
  def postcondition(_state, {:call, _, :wake_model_change, [where]}, %{open: open, said: said})
      when open != (where == :before_result) or said != {1, ["The build passed"], []},
      do: false

  # A wait on the thread started once the work held it ends with the run that ended
  # the hold, not the one that launched the work (upstream #34696).
  def postcondition(_state, {:call, _, :awaited_work, _}, %{waited: {run, latest}})
      when run != latest,
      do: false

  # The work ends as Claude reported it, whatever ended its hold.
  def postcondition(_state, {:call, _, :awaited_work, _}, %{ended: ended})
      when ended != {"completed", "Built"},
      do: false

  # After a full window the user's run, the first the command adds, starts a new
  # conversation.
  def postcondition(%{full: true, runs: runs}, {:call, _, fun, _}, %{since: since})
      when fun in [:user_turn, :take_over, :gateway_wake] and since != runs + 1,
      do: false

  # The reset counts from the result's arrival, not from its replay `delay` later.
  def postcondition(_state, {:call, _, :gateway_wake, _}, %{reset: reset, arrived_reset: want})
      when reset != want,
      do: false

  # The refused wake answers the runs that launched the commands it was told of; all it
  # launched is the first one's, before the refusal and after; and the commands it
  # reported ended after the refusal left no origin for a later wake.
  def postcondition(state, {:call, _, :refused_wake, _} = call, seen) do
    [first | _] = seen.answered

    seen.wake_origin_ids == seen.answered and Enum.all?(seen.work_origins, &(&1 == first)) and
      seen.wake_origins == seen.refused_origins and settled?(state, call, seen)
  end

  def postcondition(state, call, seen), do: settled?(state, call, seen)

  defp settled?(state, call, seen) do
    next = next_state(state, seen, call)

    statuses =
      List.duplicate("completed", next.runs - next.failed - next.cancelled) ++
        List.duplicate("failed", next.failed) ++ List.duplicate("cancelled", next.cancelled)

    Enum.sort(seen.statuses) == Enum.sort(statuses) and seen.prompts == next.prompts and
      seen.subagents == [] and seen.commands == [] and seen.runtime == {nil, nil, []}
  end

  # --- commands -------------------------------------------------------------------

  # The user's turn, which Claude answers.
  def user_turn(n) do
    runs = run_count()
    send_message(n, "hello")
    settled(runs + 1)
  end

  # Claude answers background work by itself between turns, and ends that turn: at
  # once, or once the thread's run for it has started.
  def wake(how) do
    runs = run_count()
    claude_says(assistant("m-wake-#{runs}", "The build passed"))

    if how == :after_its_run_started,
      do: await(fn -> match?([_ | _], running()) end)

    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    settled(runs + 1)
  end

  # The user picks the other Opus during their turn, and Claude finishes the turn as it
  # takes the change: its confirmation ("Set model to", a replayed local-command frame)
  # comes after the turn's result, between turns (Upstream #34498).
  def model_change(n) do
    runs = run_count()
    send_message(n, "finish as the model changes")
    await(fn -> match?([_], running()) end)
    pid = runtime_pid()
    on_4_5? = String.starts_with?(:sys.get_state(pid).launch[:model] || "", "claude-opus-4-5")
    model = if on_4_5?, do: "4-6", else: "4-5"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "model-#{n}",
        "threadId" => @tid,
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-" <> model}
      })

    # The first look waits out the change (`apply_flag_settings` is a call), by which
    # time the result and the confirmation are in; the second finds them handled.
    :sys.get_state(pid)
    :sys.get_state(pid)
    settled(runs + 1)
  end

  # Claude confirms a model change while a wake waits for its run (its delivery held):
  # in the wake, before its result, or after it, before the run starts. The wake keeps
  # what it was (`open`), and its run, the only one, ends with the wake's own output
  # (`said`).
  def wake_model_change(where) do
    runs = run_count()
    before = run_ids()
    pid = runtime_pid()
    HalC2.Prop.put_env(:wake_hook, {__MODULE__, :hold_wake, [self()]})
    claude_says(assistant("m-wake-model-#{runs}", "The build passed"))
    task = held_wake()
    result = %{"type" => "result", "subtype" => "success", "is_error" => false}
    if where == :after_result, do: claude_says(result)

    claude_says(%{
      "type" => "user",
      "isReplay" => true,
      "parent_tool_use_id" => nil,
      "message" => %{
        "role" => "user",
        "content" => "<local-command-stdout>Set model to claude-opus-4-5</local-command-stdout>"
      }
    })

    open = :sys.get_state(pid).wake.open
    if where == :before_result, do: claude_says(result)
    _ = :sys.get_state(pid)
    send(task, :go)
    HalC2.Prop.put_env(:wake_hook, nil)
    seen = settled(runs + 1)
    new = run_ids() -- before
    messages = StreamState.list(current(), "message")

    Map.merge(seen, %{
      open: open,
      said: {
        length(new),
        for(%{"role" => "assistant", "runId" => run} = m <- messages, run in new, do: m["text"]),
        for(m <- messages, (m["text"] || "") =~ "Set model to", do: m["id"])
      }
    })
  end

  # Claude opens a wake while the runtime is held, and the user's message is sent
  # before it is let go: the user's run comes first and the wake's queues behind it.
  # `:ended` ends the wake before the user's turn starts; `:ended_with_subagent` also
  # has the wake launch a subagent in the background, which finishes once the user's
  # turn has started. After a full window the user's turn starts a new conversation,
  # which first releases the held runtime (`leave_conversation`): Claude's session
  # stops, and the subagent with it, so nothing reports it finished.
  # `:exited_with_subagent` launches the subagent too, and then the CLI exits before the
  # user's turn starts, taking the subagent with it: the user's turn starts a new process.
  def take_over(n, how) do
    runs = run_count()
    pid = runtime_pid()
    session = :sys.get_state(pid).session
    :ok = :sys.suspend(pid)
    claude_says(assistant("m-wake-#{runs}", "The build passed"))
    agent = "agent-wake-#{runs}"

    if how in [:ended_with_subagent, :exited_with_subagent],
      do: Enum.each(launch(agent), &claude_says/1)

    if how in [:ended, :ended_with_subagent, :exited_with_subagent],
      do: claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})

    # The exit reaches the held runtime ahead of the user's turn.
    if how == :exited_with_subagent do
      ref = Process.monitor(session)
      Process.exit(session, :kill)

      receive do
        {:DOWN, ^ref, :process, ^session, _} -> :ok
      after
        @wait_ms -> raise "the CLI never exited"
      end
    end

    text = if how == :fold, do: "fold this in", else: "hello"
    # The runtime receiving the turn's start is traced, to send after it.
    if how == :ended_with_subagent, do: :erlang.trace(pid, true, [:receive])
    # The send starts its turn inline, on the held runtime.
    send_task = Task.async(fn -> send_message(n, text) end)
    await(fn -> run_count() == runs + 1 end)

    if how == :ended_with_subagent do
      # Behind the turn's start in the runtime's mailbox, ahead of Claude's answer.
      started =
        receive do
          {:trace, ^pid, :receive, {:"$gen_call", _, {:start_turn, _}}} -> true
          {:trace, ^pid, :receive, {:"$gen_call", _, :release}} -> false
        after
          @wait_ms -> raise "the turn never started"
        end

      :erlang.trace(pid, false, [:receive])
      flush_traces(pid)

      if started,
        do:
          claude_says(%{
            "type" => "system",
            "subtype" => "task_notification",
            "task_id" => "task-#{agent}",
            "tool_use_id" => agent,
            "status" => "completed",
            "summary" => "Done"
          })
    end

    :ok = :sys.resume(pid)
    Task.await(send_task, @wait_ms)
    settled(runs + 2)
  end

  # Claude ends a wake on a gateway's cooldown while the runtime is held, and the
  # user's message ("wait", which the fake holds open) is sent before it is let go: the
  # wake's run queues behind the user's turn, which Claude ends `delay` seconds after
  # the wake's result arrived. `reset` is the wake's failure's reset; `arrived_reset`
  # the one counted from the result's arrival.
  def gateway_wake(n, status, delay) do
    runs = run_count()
    prompts = prompts()
    clock = Process.get(:clock)
    arrived = :atomics.get(clock, 1)
    pid = runtime_pid()
    :ok = :sys.suspend(pid)

    text =
      case status do
        503 ->
          "API Error: 503 " <>
            Jason.encode!(%{
              "type" => "error",
              "error" => %{"type" => "rate_limit_error", "message" => "(reset after 4m 6s)"}
            })

        429 ->
          "API Error: 429 (reset after 4m 6s)"

        # A proxy whose credentials all cool down: its own cooldown, then the last
        # credential's error, whose reset is not the pool's (Upstream #36642).
        :pool ->
          @pool_429 <>
            " (reset after 4m 6s) (last error: All credentials for model upstream are " <>
            "cooling down (reset after 1h))"

        :nested ->
          @pool_429 <> " (last error: rate_limit_error (reset after 1h))"
      end

    claude_says(assistant("m-gateway-#{runs}", text))

    claude_says(%{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => if(status == 503, do: 503, else: 429),
      "terminal_reason" => "completed",
      "result" => text
    })

    send_task = Task.async(fn -> send_message(n, "wait for me") end)
    await(fn -> run_count() == runs + 1 end)
    :ok = :sys.resume(pid)
    Task.await(send_task, @wait_ms)
    await_prompts(prompts + 1)

    :atomics.add(clock, 1, delay)
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})

    settled(runs + 2)
    |> Map.put(:reset, last_reset())
    |> Map.put(
      :arrived_reset,
      if(status != :nested, do: HalC2.Projection.JS.iso((arrived + @cooldown_s) * 1000))
    )
  end

  # A wake that ends on a gateway's limit between turns, its result reporting the
  # conversation's window all but full: the next user turn has that failed run to hand
  # over and no room for it, so it starts a new conversation (`Handoff.plan/6`), unless
  # a run reporting room comes first.
  def fill_window do
    runs = run_count()
    text = "API Error: 429 (reset after 4m 6s)"
    claude_says(assistant("m-full-#{runs}", text))

    claude_says(%{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => 429,
      "terminal_reason" => "completed",
      "result" => text,
      "usage" => %{"input_tokens" => 950_000, "output_tokens" => 50}
    })

    settled(runs + 1)
  end

  # The reset of the thread's latest failure.
  defp last_reset do
    current()
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "error"))
    |> Enum.max_by(& &1["ordinal"])
    |> get_in(["failure", "resetAt"])
  end

  # The fake logs a prompt as it reads it, from another OS process: no message to wait on.
  defp await_prompts(count, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    cond do
      prompts() >= count ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "Claude never got the prompt"

      true ->
        receive do
        after
          20 -> await_prompts(count, deadline)
        end
    end
  end

  # A wake launches a command or a subagent in the background, which the thread then
  # waits on, and Claude reports it ended: Claude answers that in a wake (`:answered`), never does and the hold runs
  # out (its deadline's message is sent at once), or the user's turn starts first.
  # `held` is whether the work still held the thread once the notice was in.
  def awaited_work(n, kind, how) do
    runs = run_count()
    tool = "#{kind}-awaited-#{runs}"
    task = "task-#{tool}"
    launched = if kind == :command, do: background_command(tool), else: launch(tool)
    Enum.each(launched, &claude_says/1)
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    settled(runs + 1)
    {:ok, [^task]} = HalC2.Claude.ThreadRuntime.await_background(@tid, [task], true)
    wait = thread_wait()
    claude_says(notice(tool))
    _ = :sys.get_state(runtime_pid())
    held = running_work() != []

    case how do
      :answered ->
        claude_says(assistant("m-built-#{runs}", "It built"))
        claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
        Map.put(settled(runs + 2), :held, held)

      :unanswered ->
        send(runtime_pid(), {:release_notices, task})
        await(fn -> running_work() == [] end)
        Map.put(settled(runs + 1), :held, held)

      :user_first ->
        send_message(n, "hello")
        Map.put(settled(runs + 2), :held, held)

      gone ->
        case gone do
          :stopped ->
            :ok = HalC2.Claude.ThreadRuntime.interrupt(@tid, nil)

          :rolled_back ->
            {:ok, _} = HalC2.Claude.ThreadRuntime.rollback(@tid, %{head: nil})

          :exited ->
            Process.exit(:sys.get_state(runtime_pid()).session, :kill)
        end

        await(fn -> running_work() == [] and :sys.get_state(runtime_pid()).session == nil end)
        Map.put(settled(runs + 1), :held, held)
    end
    |> Map.merge(%{ended: ended(kind, tool), waited: waited(wait)})
  end

  # Claude answers the commands one or two wake runs launched (awaited or not) in a
  # wake the thread refuses, with a user turn after those runs or none. The wake is
  # still open when the refusal lands: Claude launches a command in it before the
  # refusal and one after, and reports both ended before the wake's result.
  # `answered` are the wake runs, `wake_origin_ids` the runs the wake said it answers,
  # `work_origins` the runs the two commands record; `refused_origins` and
  # `wake_origins` are the runtime's `:wake_origins` once the refusal was handled and
  # once the wake ended.
  def refused_wake(n, between, works) do
    runs = run_count()
    awaited = works != :one
    tools = for i <- 1..if(works == :two_awaited, do: 2, else: 1), do: "bash-early-#{runs}-#{i}"
    answered = Enum.map(tools, &command_wake(&1, awaited))

    if between == :user_turn do
      send_message(n, "hello")
      settled(runs + length(tools) + 1)
    end

    Enum.each(tools, &claude_says(notice(&1)))
    pid = runtime_pid()
    driver = self()
    HalC2.Prop.put_env(:wake_hook, {__MODULE__, :refuse_wake, [driver]})
    HalC2.Prop.put_env(:wake_pause, {__MODULE__, :no_pause, []})
    claude_says(assistant("m-refused-#{runs}", "The build passed"))

    {task, wake} =
      receive do
        {:wake_held, task, command} -> {task, command}
      after
        @wait_ms -> raise "the wake was never delivered"
      end

    # Launched before the refusal, held with the wake; then every try fails.
    before = "bash-refused-#{runs}-before"
    Enum.each(background_command(before), &claude_says/1)
    _ = :sys.get_state(pid)
    ref = Process.monitor(task)
    send(task, :go)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      @wait_ms -> raise "the wake's delivery never gave up"
    end

    # `on_dropped` told the runtime before the delivery's task ended.
    refused_origins = :sys.get_state(pid).wake_origins
    later = "bash-refused-#{runs}-after"
    Enum.each(background_command(later), &claude_says/1)
    work = :sys.get_state(pid).work
    work_origins = for tool <- [before, later], do: get_in(work, [tool, :origin_run_id])
    Enum.each([before, later], &claude_says(notice(&1)))
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    wake_origins = :sys.get_state(pid).wake_origins
    HalC2.Prop.put_env(:wake_hook, nil)

    settled(run_count())
    |> Map.merge(%{
      answered: answered,
      wake_origin_ids: wake["originRunIds"] || [wake["originRunId"]],
      work_origins: work_origins,
      refused_origins: refused_origins,
      wake_origins: wake_origins
    })
  end

  # Claude ends a wake before the user's turn starts, so the wake waits through that
  # turn for its run, and the thread refuses that run (every try) while the turn still
  # runs. The runtime then holds no wake (`settled/1`), and later wakes get runs.
  def refused_in_turn(n) do
    runs = run_count()
    HalC2.Prop.put_env(:wake_hook, {__MODULE__, :refuse_wake, [self()]})
    HalC2.Prop.put_env(:wake_pause, {__MODULE__, :no_pause, []})
    claude_says(assistant("m-refused-in-turn-#{runs}", "The build passed"))
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})

    task =
      receive do
        {:wake_held, task, _command} -> task
      after
        @wait_ms -> raise "the wake was never delivered"
      end

    send_message(n, "hold the turn")
    await(fn -> match?([_], running()) end)
    ref = Process.monitor(task)
    send(task, :go)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      @wait_ms -> raise "the wake's delivery never gave up"
    end

    HalC2.Prop.put_env(:wake_hook, nil)
    _ = :sys.get_state(runtime_pid())
    released = Path.join(Process.get(:gate), "turn-released")
    File.write!(released, "")
    seen = settled(runs + 1)
    File.rm!(released)
    seen
  end

  # Claude ends a wake before the user's next turn starts, and the wake's run queues
  # behind that turn ("hold the turn"); the user cancels it before it starts. The
  # runtime lets the wake go, so a later wake gets a run of its own (Upstream #30114).
  def cancelled(n) do
    runs = run_count()
    HalC2.Prop.put_env(:wake_hook, {__MODULE__, :hold_wake, [self()]})
    claude_says(assistant("m-cancelled-#{runs}", "The build passed"))
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    task = held_wake()
    send_message(n, "hold the turn")
    await(fn -> match?([_], running()) end)
    send(task, :go)

    %{"id" => run_id} =
      await(fn -> Enum.find(StreamState.list(current(), "run"), &(&1["status"] == "queued")) end)

    HalC2.Prop.put_env(:wake_hook, nil)
    cancel = %{"type" => "queued-run.cancel", "threadId" => @tid, "runId" => run_id}
    {:ok, _} = Orchestration.dispatch(cancel)
    released = Path.join(Process.get(:gate), "turn-released")
    File.write!(released, "")
    seen = settled(runs + 2)
    File.rm!(released)
    seen
  end

  # Claude ends a wake between turns, and the MC stops while the wake's delivery still
  # waits to ask the thread for its run (`:held`): the runtime and the delivery go,
  # Claude's program stays, and the next MC adopts it, wake and all (#3108). Or the
  # delivery had landed (`:landed`): the wake's run queued behind the user's message
  # ("wait for me", which the fake holds open), and the next MC adopts the program in
  # that turn. Either way it delivers the wake again, under the same message id, so a
  # landed one is not sent twice. The wake's run, and the user's when it landed.
  def restarted(n, how) do
    runs = run_count()
    HalC2.Prop.put_env(:wake_hook, {__MODULE__, :hold_wake, [self()]})
    claude_says(assistant("m-restarted-#{runs}", "The build passed"))
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    task = held_wake()

    if how == :landed do
      send_message(n, "wait for me")
      await(fn -> match?([_], running()) end)
      send(task, :go)
      await(fn -> Enum.any?(StreamState.list(current(), "run"), &(&1["status"] == "queued")) end)
      HalC2.Prop.put_env(:wake_hook, nil)
      :ok = HalC2.Orchestration.Wake.drain()
    end

    runtime = runtime_pid()
    session = Process.monitor(:sys.get_state(runtime).session)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)

    receive do
      {:DOWN, ^session, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the session outlived its runtime"
    end

    Process.exit(task, :kill)
    HalC2.Prop.put_env(:wake_hook, nil)

    # The next boot adopts the program; settling the thread would cancel a queued wake
    # run as lost (`Recovery`).
    [] = Recovery.run()
    Recovery.start_reattach()
    if runtime_pid() in [nil, runtime], do: raise("the program was not adopted")
    :ok = HalC2.Orchestration.Wake.drain()

    if how == :landed do
      claude_says(assistant("m-restarted-answer-#{runs}", "Done"))
      claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
      settled(runs + 2)
    else
      settled(runs + 1)
    end
  end

  defp held_wake do
    receive do
      {:wake_held, task, _command} -> task
    after
      @wait_ms -> raise "the wake was never delivered"
    end
  end

  # The `:wake_hook` holding a wake's first try until the driver's `:go`, then taking it.
  def hold_wake(driver, command) do
    if Process.put(:wake_tried, true) == nil do
      send(driver, {:wake_held, self(), command})
      ref = Process.monitor(driver)

      receive do
        :go -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        @wait_ms -> :ok
      end
    end

    :ok
  end

  # `hal_c2_thread_wait` on the thread, as an agent outside any thread waits.
  defp thread_wait do
    :ok = HalC2.Streams.flush_shell(@tid)
    caller = %{row: %{"id" => nil, "projectId" => nil}, max_wait_ms: @wait_ms}

    Task.async(fn ->
      HalC2.Mcp.Tools.run("hal_c2_thread_wait", %{"threadId" => @tid}, caller)
    end)
  end

  # The run the wait ended with, timed out or not, and the thread's latest run.
  defp waited(wait) do
    {:ok, result} = Task.await(wait, @wait_ms + 5_000)
    latest = HalC2.Projection.Shell.latest_run(StreamState.list(current(), "run"))
    {if(result["timedOut"], do: :timed_out, else: result["runId"]), latest["id"]}
  end

  # A wake launching command `tool` in the background, which its run replays; the
  # thread waits on it when `awaited`. The wake's run.
  defp command_wake(tool, awaited) do
    before = run_ids()
    Enum.each(background_command(tool), &claude_says/1)
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    settled(length(before) + 1)
    task = "task-#{tool}"

    if awaited,
      do: {:ok, [^task]} = HalC2.Claude.ThreadRuntime.await_background(@tid, [task], true)

    [run] = run_ids() -- before
    run
  end

  # The `:wake_hook` of a wake the thread refuses: its first try waits for the driver's
  # `:go`, so Claude can say more in the wake first, and every try fails.
  def refuse_wake(driver, command) do
    if Process.put(:wake_tried, true) == nil do
      send(driver, {:wake_held, self(), command})
      ref = Process.monitor(driver)

      receive do
        :go -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end

    {:error, "refused"}
  end

  def no_pause(_attempt), do: 0

  defp run_ids, do: Enum.map(StreamState.list(current(), "run"), & &1["id"])

  defp notice(tool),
    do: %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-#{tool}",
      "tool_use_id" => tool,
      "status" => "completed",
      "summary" => "Built"
    }

  # The status and output the command's item ended with, or the subagent and its result.
  defp ended(:subagent, tool) do
    current()
    |> StreamState.list("subagent")
    |> Enum.find_value(fn sub ->
      if sub["nativeTaskId"] == "task-#{tool}", do: {sub["status"], sub["result"]}
    end)
  end

  defp ended(:command, tool) do
    current()
    |> StreamState.list("turn-item")
    |> Enum.find_value(fn item ->
      if item["nativeItemRef"]["nativeId"] == tool, do: {item["status"], item["output"]}
    end)
  end

  # --- the runtime ------------------------------------------------------------------

  # Once the thread has `count` runs and none is still going: their statuses, the
  # user messages Claude got, and the runtime's turn and wake. A run that never ends
  # fails the wait.
  defp settled(count) do
    await(fn ->
      runs = StreamState.list(current(), "run")

      length(runs) == count and
        Enum.all?(runs, &(&1["status"] in ["completed", "failed", "interrupted", "cancelled"]))
    end)

    runtime =
      case runtime_pid() do
        nil -> {nil, nil, []}
        pid -> pid |> :sys.get_state() |> then(&{&1.turn, &1.wake, &1.notices})
      end

    %{
      statuses: current() |> StreamState.list("run") |> Enum.map(& &1["status"]),
      subagents: running_subagents(),
      commands: running_commands(),
      prompts: prompts(),
      runtime: runtime,
      # Where the conversation Claude holds now began.
      since:
        current()
        |> StreamState.list("provider-thread")
        |> Enum.map(& &1["nativeSinceRunOrdinal"])
        |> List.first()
    }
  end

  defp prompts do
    case File.read(Process.get(:prompts)) do
      {:ok, log} -> log |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  defp assistant(id, text),
    do: %{
      "type" => "assistant",
      "message" => %{"id" => id, "content" => [%{"type" => "text", "text" => text}]}
    }

  # Claude launching a subagent in the background, and registering its task.
  defp launch(agent),
    do: [
      %{
        "type" => "assistant",
        "message" => %{
          "id" => "m-#{agent}",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => agent,
              "name" => "Agent",
              "input" => %{
                "description" => "Check",
                "prompt" => "Check",
                "run_in_background" => true
              }
            }
          ]
        }
      },
      %{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-#{agent}",
        "tool_use_id" => agent,
        "description" => "Check",
        "task_type" => "local_agent",
        "is_backgrounded" => true
      }
    ]

  # Claude launching a command in the background, and registering its task.
  defp background_command(tool),
    do: [
      %{
        "type" => "assistant",
        "message" => %{
          "id" => "m-#{tool}",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => tool,
              "name" => "Bash",
              "input" => %{"command" => "npm run build", "run_in_background" => true}
            }
          ]
        }
      },
      %{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-#{tool}",
        "tool_use_id" => tool,
        "description" => "Build",
        "task_type" => "local_bash",
        "is_backgrounded" => true
      },
      %{
        "type" => "user",
        "message" => %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => tool,
              "content" => "Command running in background with ID: task-#{tool}",
              "is_error" => false
            }
          ]
        }
      }
    ]

  defp running_work, do: running_commands() ++ running_subagents()

  defp running_subagents,
    do: for(%{"status" => "running"} = sub <- StreamState.list(current(), "subagent"), do: sub)

  defp running_commands,
    do:
      for(
        %{"type" => "command_execution", "status" => "running"} = item <-
          StreamState.list(current(), "turn-item"),
        do: item
      )

  defp flush_traces(pid) do
    receive do
      {:trace, ^pid, _, _} -> flush_traces(pid)
    after
      0 -> :ok
    end
  end

  # A result reports its usage, as Claude's do and the fake's (`FAKE_CLAUDE_USAGE`).
  defp claude_says(%{"type" => "result"} = message) when not is_map_key(message, "usage"),
    do: claude_says(Map.put(message, "usage", %{"input_tokens" => 1000, "output_tokens" => 50}))

  defp claude_says(message) do
    pid = runtime_pid()
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  defp running,
    do: Enum.filter(StreamState.list(current(), "run"), &(&1["status"] == "running"))

  defp run_count, do: length(StreamState.list(current(), "run"))

  defp send_message(n, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })
  end

  # Claude's program is durable, so it outlives a runtime the services' stop leaves
  # behind: the case stops the runtime itself, and the program with it.
  defp stop_runtime do
    with pid when is_pid(pid) <- runtime_pid() do
      ref = Process.monitor(pid)
      session = :sys.get_state(pid).session
      session_ref = session && Process.monitor(session)
      GenServer.stop(pid, :shutdown)
      assert_receive {:DOWN, ^ref, :process, _, _}, @wait_ms
      if session_ref, do: assert_receive({:DOWN, ^session_ref, :process, _, _}, @wait_ms)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp runtime_pid do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # Until `fun` gives a truthy value, rechecked on each change to the thread's stream.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    if value = fun.() do
      value
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never got there"
      end
    end
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
