defmodule HalC2.ClaudeGoalPropTest do
  @moduledoc """
  A state machine over a Claude thread's goal (`/goal`, `HalC2.Claude.ThreadRuntime`)
  on the fake CLI in `test/support/fake_claude.py`: the user sets a goal Claude works
  on in the turn (one check comes back unmet first) or one Claude hands to a
  background subagent, sends an ordinary turn, has a turn stopped by a hook of their
  own, clears the goal, or sends `/goal pause` or `/goal resume`; a background
  subagent finishes, which Claude answers in a turn of its own; and Claude goes down
  before saving the prompt it was sent, or the MC cannot confirm the history it handed
  over reached Claude, so the next turn starts a new conversation. A goal may also have
  delegated a task, which is still working as its turn ends: other turns come meanwhile,
  and the task completes, fails, is cancelled on its own, loses its thread or ends with the
  user's Stop.

  The promise: the thread shows the goal Claude has, active until a turn Claude worked
  in ends normally with no background subagent left running, then complete
  (Upstream #15592, #16598); a pause or resume is refused and never reaches Claude
  (Upstream #25426); a goal is held, unchecked, while a delegated task is still to wake
  its thread, and goes on in one turn once the task ends, with a result or without,
  unless the user stopped it (Upstream #30646); a goal lost with the conversation it lived in is shown as none;
  and every run ends.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Delegation

  @moduletag timeout: :infinity

  @tid "claude-goal-thread"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a Claude goal is complete only once a turn ends normally with no background subagent",
    numtests: HalC2.Prop.numtests(30),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            System.delete_env("CLAUDE_CONFIG_DIR")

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
    home = HalC2.Prop.scratch_home("claude-goal")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    prompts = Path.join(home, "prompts.log")
    Process.put(:prompts, prompts)
    gate = Path.join(home, "gate")
    File.mkdir_p!(gate)
    Process.put(:gate, Path.join(gate, "goal-turn"))
    # Where the fake keeps its transcripts, and where the MC looks for them.
    System.put_env("CLAUDE_CONFIG_DIR", Path.join(home, "claude"))

    Application.put_env(:hal_c2, :claude_command, [
      "env",
      "FAKE_SESSIONS=1",
      "FAKE_CLAUDE_PROMPT_LOG=#{prompts}",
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
      Supervisor.child_spec({Registry, keys: :duplicate, name: Delegation.Waits},
        id: Delegation.Waits
      ),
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
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    Process.put(:work, work)
    create_thread(@tid)
  end

  defp create_thread(id) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => "Claude",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => Process.get(:work)
      })

    :ok
  end

  # --- model ----------------------------------------------------------------------

  # n: the next message number. turns: the messages the fake got. fake_turns: those the
  # running fake got (it numbers its tool calls by them). runs: the thread's run
  # statuses. goal: nil or {objective, status, checks}. background: the background
  # subagents still running, oldest first. said_background: whether a message said "in
  # the background", which a new conversation's history would repeat to the fake.
  # lost: the next turn starts a new conversation, as Claude went down before saving the
  # prompt it was sent or the MC does not know the history it handed over reached Claude.
  # task: the delegated task still working. held: whether the goal is held for one.
  def initial_state,
    do: %{
      n: 1,
      turns: 0,
      fake_turns: 0,
      runs: [],
      goal: nil,
      background: [],
      said_background: false,
      lost: false,
      task: nil,
      held: false
    }

  # After a loss the next turn is an ordinary one: the fake reads a new conversation's
  # history and message as one text, and would not see a command in it.
  def command(%{n: n, lost: true}), do: {:call, __MODULE__, :user_turn, [n]}

  def command(%{n: n} = state) do
    frequency(
      [
        {3, {:call, __MODULE__, :set_goal, [n, oneof([:in_the_turn, :in_the_background])]}},
        {2, {:call, __MODULE__, :user_turn, [n]}},
        {1, {:call, __MODULE__, :hook_stop, [n]}},
        {1, {:call, __MODULE__, :clear_goal, [n]}},
        {1, {:call, __MODULE__, :pause_or_resume, [n, oneof(["pause", "resume"])]}}
      ] ++
        if(state.background == [],
          do: [],
          else: [{3, {:call, __MODULE__, :subagent_finishes, [hd(state.background)]}}]
        ) ++
        if(state.background == [] and state.task == nil,
          do: [{3, {:call, __MODULE__, :set_goal, [n, :for_a_task]}}],
          else: []
        ) ++
        if(state.task,
          do: [
            {3, {:call, __MODULE__, :task_ends, [state.task, oneof(task_ends(state))]}}
          ],
          else: []
        ) ++
        if(delegating?(state), do: [{2, {:call, __MODULE__, :look_at_goal, [n]}}], else: []) ++
        if(
          state.turns > 0 and state.background == [] and not state.said_background and
            state.task == nil,
          do: [
            {1, {:call, __MODULE__, :lose_session, []}},
            {1, {:call, __MODULE__, :replace_conversation, []}}
          ],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, :subagent_finishes, [agent]}),
    do: agent in state.background and not state.lost and not delegating?(state)

  def precondition(state, {:call, _, :set_goal, [_n, :for_a_task]}),
    do: state.background == [] and state.task == nil and not state.lost

  def precondition(state, {:call, _, :task_ends, [task, how]}),
    do: state.task == task and not state.lost and how in task_ends(state)

  def precondition(state, {:call, _, :look_at_goal, [_n]}),
    do: delegating?(state) and not state.lost

  def precondition(state, {:call, _, name, []})
      when name in [:lose_session, :replace_conversation],
      do:
        state.turns > 0 and state.background == [] and not state.said_background and
          state.task == nil and not state.lost

  def precondition(%{lost: true}, {:call, _, name, _}), do: name == :user_turn
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :set_goal, [n, how]}) do
    state = message_sent(state, "completed")

    case how do
      :in_the_turn ->
        ended(%{state | goal: {"objective #{n}", "active", 1}, held: false})

      :for_a_task ->
        goal = {"objective #{n} with a delegated task", "active", 0}
        %{state | goal: goal, task: "task-#{n}", held: true}

      :in_the_background ->
        %{
          state
          | goal: {"objective #{n} in the background", "active", 0},
            held: false,
            background: state.background ++ ["agent-#{state.fake_turns}"],
            said_background: true
        }
    end
  end

  def next_state(state, _result, {:call, _, :user_turn, [_n]}),
    do: state |> message_sent("completed") |> ended()

  def next_state(state, _result, {:call, _, :hook_stop, [_n]}),
    do: message_sent(state, "completed")

  def next_state(state, _result, {:call, _, :clear_goal, [_n]}),
    do: %{message_sent(state, "completed") | goal: nil, held: false}

  # Claude Code answers itself: the goal, and what it waits for, stay as they are.
  def next_state(state, _result, {:call, _, :look_at_goal, [_n]}),
    do: message_sent(state, "completed")

  # The user's Stop leaves the goal for them to go on with.
  def next_state(state, _result, {:call, _, :task_ends, [_task, :stopped]}),
    do: %{state | task: nil, held: false}

  # With no result to give, the task's end starts a turn only for a goal it held.
  def next_state(%{held: false} = state, _result, {:call, _, :task_ends, [_task, how]})
      when how in [:cancelled, :deleted],
      do: %{state | task: nil}

  def next_state(state, _result, {:call, _, :task_ends, [_task, _how]}) do
    state = %{state | task: nil, turns: state.turns + 1, fake_turns: state.fake_turns + 1}
    ended(%{state | runs: state.runs ++ ["completed"]})
  end

  # Refused before Claude sees it: the fake's turn count stays.
  def next_state(state, _result, {:call, _, :pause_or_resume, [_n, _word]}),
    do: %{state | n: state.n + 1, runs: state.runs ++ ["failed"]}

  def next_state(state, _result, {:call, _, :subagent_finishes, [agent]}),
    do:
      ended(%{state | runs: state.runs ++ ["completed"], background: state.background -- [agent]})

  # The goal still shows until the next turn finds the conversation gone.
  def next_state(state, _result, {:call, _, name, []})
      when name in [:lose_session, :replace_conversation],
      do: %{state | lost: true, fake_turns: 0}

  # A turn after a loss starts a new conversation, which holds no goal.
  defp message_sent(state, status) do
    state = if state.lost, do: %{state | goal: nil, lost: false, held: false}, else: state

    %{
      state
      | n: state.n + 1,
        turns: state.turns + 1,
        fake_turns: state.fake_turns + 1,
        runs: state.runs ++ [status]
    }
  end

  # The user's Stop finds the thread at rest: with a background subagent running it stops
  # that one too, which is not what is asked here.
  defp task_ends(%{background: []}), do: [:completed, :failed, :cancelled, :deleted, :stopped]
  defp task_ends(_state), do: [:completed, :failed, :cancelled, :deleted]

  # Whether the goal is one Claude delegated for, whose turns end through the Stop hooks.
  defp delegating?(%{goal: {objective, "active", _}}), do: objective =~ "with a delegated task"
  defp delegating?(_state), do: false

  # A turn Claude worked in ended normally: the goal's check passed unless background
  # work deferred it. A goal that delegated is checked twice, unmet first, unless the task
  # is still working.
  defp ended(%{goal: {objective, "active", checks}, background: []} = state) do
    cond do
      not delegating?(state) -> %{state | goal: {objective, "complete", checks}}
      state.task -> %{state | held: true}
      true -> %{state | goal: {objective, "complete", checks + 1}, held: false}
    end
  end

  defp ended(state), do: state

  def postcondition(state, call, seen) do
    next = next_state(state, seen, call)

    seen.statuses == next.runs and seen.goal == (next.goal && Tuple.to_list(next.goal)) and
      length(seen.prompts) == next.turns and seen.held == next.held and
      not Enum.any?(seen.prompts, &(&1 in ["/goal pause", "/goal resume"])) and
      seen.runtime == nil and
      not (match?([_, "complete", _], seen.goal) and next.background != [])
  end

  # --- commands -------------------------------------------------------------------

  # "/goal OBJECTIVE": Claude works, a check comes back unmet, and Claude ends the turn
  # normally; or Claude hands the work to a background subagent and ends the turn.
  def set_goal(n, :in_the_turn) do
    runs = run_count()
    send_message(n, "/goal objective #{n}")
    await(fn -> goal_now() == ["objective #{n}", "active", 1] end)
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    settled(runs + 1)
  end

  def set_goal(n, :in_the_background) do
    runs = run_count()
    send_message(n, "/goal objective #{n} in the background")
    settled(runs + 1)
  end

  # Claude delegates a task, which is still working when the goal's turn ends.
  def set_goal(n, :for_a_task) do
    runs = run_count()
    objective = "objective #{n} with a delegated task"
    File.rm(Process.get(:gate))
    send_message(n, "/goal " <> objective)
    await(fn -> goal_now() == [objective, "active", 0] end)
    run = Enum.max_by(StreamState.list(current(), "run"), & &1["ordinal"])

    create_thread("child-#{n}")
    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => @tid}

    {:ok, _} =
      HalC2.Streams.commit("child-#{n}", :thread, [
        {"thread", "child-#{n}", %{"s" => %{"lineage" => lineage}}}
      ])

    commit_task("task-#{n}", %{
      "id" => "task-#{n}",
      "origin" => "app_owned",
      "childThreadId" => "child-#{n}",
      "completionWake" => "always",
      "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
      "status" => "running",
      "runId" => run["id"],
      "startedAt" => "2026-09-23T10:00:00.000Z"
    })

    {:ok, _} =
      HalC2.Streams.commit(@tid, :thread, [
        {"node", "task-#{n}",
         %{"s" => %{"id" => "task-#{n}", "kind" => "subagent", "status" => "running"}}}
      ])

    File.touch!(Process.get(:gate))
    settled(runs + 1)
  end

  def look_at_goal(n) do
    runs = run_count()
    send_message(n, "/goal")
    settled(runs + 1)
  end

  # The task ends and the thread is asked for what it is owed, as
  # `HalC2.Orchestration.OwedResults` does.
  def task_ends(task, :stopped) do
    # The answer is that no turn runs; what the thread delegated is stopped all the same.
    {:error, "no running turn"} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @tid,
        "stopDelegated" => true
      })

    await(fn ->
      entity = StreamState.get(current(), "subagent")[task]
      entity["status"] == "cancelled" and entity["stopRequestedAt"] == nil
    end)

    Delegation.flush_pending(@tid)
    settled(run_count())
  end

  def task_ends(task, :cancelled) do
    runs = run_count()
    held = if held?(), do: 1, else: 0
    delivery = %{"state" => "disposed", "observedByRunId" => nil}
    commit_task(task, %{"status" => "cancelled", "completionDelivery" => delivery})
    Delegation.flush_pending(@tid)
    settled(runs + held)
  end

  # The task's thread is deleted before it ran, so nothing in it says how the task ended.
  def task_ends("task-" <> n = task, :deleted) do
    runs = run_count()
    held = if held?(), do: 1, else: 0
    gone = %{"s" => %{"deletedAt" => "2026-09-23T10:05:00.000Z"}}
    {:ok, _} = HalC2.Streams.commit("child-#{n}", :thread, [{"thread", "child-#{n}", gone}])
    Delegation.child_gone("child-#{n}")
    await(fn -> StreamState.get(current(), "subagent")[task]["status"] == "failed" end)
    Delegation.flush_pending(@tid)
    settled(runs + held)
  end

  def task_ends(task, status) do
    runs = run_count()
    commit_task(task, %{"status" => to_string(status), "result" => "What it found"})
    Delegation.flush_pending(@tid)
    settled(runs + 1)
  end

  def user_turn(n) do
    runs = run_count()
    send_message(n, "hello")
    settled(runs + 1)
  end

  # Claude answers part of the turn and a Stop hook of the user's ends it.
  def hook_stop(n) do
    runs = run_count()
    send_message(n, "answer halfway")
    await(fn -> answered_halfway?() end)

    claude_says(%{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "terminal_reason" => "stop_hook_prevented"
    })

    settled(runs + 1)
  end

  def clear_goal(n) do
    runs = run_count()
    send_message(n, "/goal clear")
    settled(runs + 1)
  end

  def pause_or_resume(n, word) do
    runs = run_count()
    send_message(n, "/goal #{word}")
    settled(runs + 1)
  end

  # The subagent ends, and Claude answers that in a turn of its own.
  def subagent_finishes(agent) do
    runs = run_count()

    claude_says(%{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-#{agent}",
      "tool_use_id" => agent,
      "status" => "completed",
      "summary" => "Surveyed"
    })

    claude_says(%{
      "type" => "assistant",
      "message" => %{
        "id" => "m-done-#{agent}",
        "content" => [%{"type" => "text", "text" => "The survey is done"}]
      }
    })

    await(fn -> run_count() == runs + 1 end)
    claude_says(%{"type" => "result", "subtype" => "success", "is_error" => false})
    settled(runs + 1)
  end

  # The runtime lets go of Claude between turns, as when the MC restarts, and the
  # transcript Claude kept holds none of the prompts it was sent.
  def lose_session do
    pid = runtime_pid()
    ref = Process.monitor(pid)
    :ok = GenServer.call(pid, :release)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the runtime did not let go"
    end

    for path <-
          Path.wildcard(Path.join(System.get_env("CLAUDE_CONFIG_DIR"), "projects/*/*.jsonl")) do
      kept = path |> File.stream!() |> Enum.reject(&(JSON.decode!(&1)["type"] == "user"))
      File.write!(path, kept)
    end

    settled(run_count())
  end

  # The MC could not confirm that the history its last turn handed over reached Claude,
  # so the next turn starts a new conversation with the whole thread
  # (`HalC2.Orchestration.Handoff.plan/6`).
  def replace_conversation do
    run =
      current()
      |> StreamState.list("run")
      |> Enum.filter(&(&1["providerThreadId"] && &1["startedAt"]))
      |> Enum.max_by(& &1["ordinal"])

    {:ok, _} =
      HalC2.Streams.commit(@tid, :thread, [
        {"provider-thread", run["providerThreadId"], %{"s" => %{"unconfirmedRunId" => run["id"]}}}
      ])

    settled(run_count())
  end

  # --- the runtime ------------------------------------------------------------------

  # Once the thread has `count` runs and none is still going: their statuses, the
  # goal it shows, and the runtime's turn.
  defp settled(count) do
    await(fn ->
      runs = StreamState.list(current(), "run")

      length(runs) == count and
        Enum.all?(runs, &(&1["status"] in ["completed", "failed", "interrupted"]))
    end)

    %{
      statuses:
        current()
        |> StreamState.list("run")
        |> Enum.sort_by(& &1["ordinal"])
        |> Enum.map(& &1["status"]),
      goal: goal_now(),
      held: held?(),
      runtime: if(pid = runtime_pid(), do: :sys.get_state(pid).turn),
      prompts: prompts()
    }
  end

  defp goal_now do
    case current() |> StreamState.list("provider-thread") |> Enum.find_value(& &1["goal"]) do
      nil -> nil
      goal -> [goal["objective"], goal["status"], goal["checks"]]
    end
  end

  defp held?,
    do: Enum.any?(StreamState.list(current(), "provider-thread"), & &1["goalHeldAfter"])

  defp commit_task(id, fields) do
    {:ok, _} = HalC2.Streams.commit(@tid, :thread, [{"subagent", id, %{"s" => fields}}])
  end

  defp answered_halfway? do
    case Enum.find(StreamState.list(current(), "run"), &(&1["status"] == "running")) do
      nil ->
        false

      run ->
        Enum.any?(
          StreamState.list(current(), "message"),
          &(&1["runId"] == run["id"] and &1["text"] == "Half an answer")
        )
    end
  end

  # The user messages Claude got, in order.
  defp prompts do
    case File.read(Process.get(:prompts)) do
      {:ok, log} -> HalC2.Test.Jsonl.decode(log)
      {:error, :enoent} -> []
    end
  end

  defp claude_says(message) do
    pid = runtime_pid()
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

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
