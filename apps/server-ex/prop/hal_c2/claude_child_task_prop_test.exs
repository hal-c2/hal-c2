defmodule HalC2.ClaudeChildTaskPropTest do
  @moduledoc """
  A state machine over one delegated task whose child runs on Claude
  (`HalC2.Claude.ThreadRuntime`), on the fake CLI in `test/support/fake_claude.py`,
  which the driver speaks for as Claude Code 2.1.355 does. In a turn, the child starts
  background commands, waiting on them (`hal_c2_background_wait`) or not. A command may
  end at any time, and its notice is due until the turn's next model request hears it;
  one still due when the turn ends gets a turn of Claude's own right after. Of several
  due, all but the last get an empty turn, and the last one's is answered or empty too.
  With nothing left due, Claude goes idle. The MC restarts anywhere, at most twice, and
  its project continues the child or does not; a process resumed to continue first
  reports, in an empty turn, what the last one left.

  The promise (hal-c2#3649): the task runs while a turn of its child runs, is owed for a
  notice, or waits on a command, and across a restart that continues the child; it ends
  once none of that is so, with the last answer the child gave, or interrupted when
  nothing continued the child. Its caller is told once, and nothing changes it after.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, Streams, StreamState}
  alias HalC2.Orchestration.Recovery

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  @child "child"
  @task "node:subagent:task"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  @max_restarts 2

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a Claude child's task ends once, when the child has nothing left to say",
    numtests: HalC2.Prop.numtests(30),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            last = if result == :ok, do: finish(state), else: :ok
            # A case that failed while the MC stopped (`restart/2`) must not leave it so.
            Recovery.leaving(false)
            HalC2.Prop.stop_services()

            (result == :ok and last == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, {result, last})))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # turn: whether a turn Claude has something to say in runs, `:prompt` for the one the
  # MC asked for and `:own` for Claude's. open: commands running. due: the commands whose
  # notice waits for the model; silent: those whose own turn was empty. n: the number the
  # next answer or command takes. answer: the last answer. ended: how the task ended.
  def initial_state,
    do: %{
      turn: :prompt,
      idle: false,
      open: [],
      due: [],
      silent: [],
      n: 1,
      answer: nil,
      restarts: 0,
      ended: nil
    }

  def command(state) do
    for({weight, call} <- calls(state), precondition(state, call), do: {weight, call})
    |> frequency()
  end

  # Weighted to a child whose turn ended with commands running, whose notices are what
  # may end its task early.
  defp calls(state) do
    [
      {if(length(state.open) < 2, do: 20, else: 2),
       {:call, __MODULE__, :launch, [state.n, oneof([true, true, false])]}},
      {3, {:call, __MODULE__, :request, []}},
      {if(state.open == [], do: 1, else: 12),
       {:call, __MODULE__, :answer, [state.n, state.turn]}},
      {12, {:call, __MODULE__, :empty_turn, [List.first(state.due)]}},
      {4, {:call, __MODULE__, :own_turn, []}},
      {4, {:call, __MODULE__, :idle, []}},
      {1, {:call, __MODULE__, :restart, [state.restarts, oneof([true, true, false])]}},
      {1, {:call, __MODULE__, :look, []}}
    ] ++ for id <- state.open, do: {8, {:call, __MODULE__, :command_ends, [id]}}
  end

  def precondition(state, {:call, _, :launch, [n, _waits]}),
    do: state.turn != nil and n == state.n

  def precondition(state, {:call, _, :request, []}), do: state.turn != nil

  def precondition(state, {:call, _, :answer, [n, turn]}),
    do: state.turn != nil and turn == state.turn and n == state.n

  # A notice's own turn: empty for all but the last of those due.
  def precondition(state, {:call, _, :empty_turn, [id]}),
    do: state.turn == nil and id != nil and id == List.first(state.due)

  def precondition(state, {:call, _, :own_turn, []}),
    do: state.turn == nil and match?([_], state.due)

  def precondition(state, {:call, _, :idle, []}),
    do: state.turn == nil and state.due == [] and not state.idle

  def precondition(state, {:call, _, :restart, [restarts, _continue]}),
    do: restarts == state.restarts and restarts < @max_restarts

  def precondition(state, {:call, _, :command_ends, [id]}), do: id in state.open
  def precondition(_state, {:call, _, :look, []}), do: true

  def next_state(state, _result, {:call, _, :launch, [n, _waits]}),
    do: %{state | n: n + 1, open: state.open ++ [n]}

  def next_state(state, _result, {:call, _, :command_ends, [id]}),
    do: settled(%{state | open: state.open -- [id], due: state.due ++ [id]})

  def next_state(state, _result, {:call, _, :request, []}), do: %{state | due: []}

  def next_state(state, _result, {:call, _, :answer, [n, _turn]}),
    do: settled(%{state | n: n + 1, turn: nil, idle: false, answer: answer(n)})

  def next_state(state, _result, {:call, _, :empty_turn, [id]}),
    do: %{state | idle: false, due: state.due -- [id], silent: state.silent ++ [id]}

  def next_state(state, _result, {:call, _, :own_turn, []}),
    do: %{state | turn: :own, idle: false, due: [], silent: []}

  def next_state(state, _result, {:call, _, :idle, []}),
    do: settled(%{state | idle: true, silent: []})

  def next_state(%{ended: nil} = state, _result, {:call, _, :restart, [restarts, continue]}) do
    state = %{state | restarts: restarts + 1, open: [], due: [], silent: [], idle: false}

    if continue,
      do: %{state | turn: :prompt},
      else: %{state | turn: nil, idle: true, ended: "interrupted"}
  end

  def next_state(state, _result, {:call, _, :restart, [restarts, _continue]}),
    do: %{state | restarts: restarts + 1, idle: true}

  def next_state(state, _result, {:call, _, :look, []}), do: state

  defp settled(%{ended: nil} = state),
    do: if(owed?(state), do: state, else: %{state | ended: "completed"})

  defp settled(state), do: state

  defp owed?(state),
    do: state.turn != nil or state.open != [] or state.due != [] or state.silent != []

  def postcondition(state, call, seen), do: seen == expected(next_state(state, seen, call))

  # What `look/0` gives: the task's status, and once it ended its answer (an interrupted
  # child's is not promised) and the number of results its caller was sent.
  defp expected(%{ended: nil}), do: {"running", nil, 0}
  defp expected(%{ended: "completed"} = state), do: {"completed", state.answer, 1}
  defp expected(%{ended: "interrupted"}), do: {"interrupted", nil, 1}

  # --- commands -------------------------------------------------------------------

  # The child starts a background command, and says it waits on it
  # (`hal_c2_background_wait`) or does not.
  def launch(n, waits) do
    seen = says(launched(n))
    task = "task-#{n}"

    if waits,
      do: {:ok, [^task]} = HalC2.Claude.ThreadRuntime.await_background(@child, [task], true)

    seen
  end

  # A command ends. Claude, idle, starts on its notice.
  def command_ends(id), do: says([notice(id)])

  # The turn asks the model again, which hears the notices due.
  def request, do: says([requesting()])

  # The turn ends with an answer: the MC's prompt's names it, Claude's own its notice.
  def answer(n, turn) do
    origin =
      case turn do
        # A turn whose prompt a notice's turn followed on is Claude's own by now.
        :own -> %{"origin" => %{"kind" => "task-notification"}}
        :prompt -> %{"user_message_uuids" => [runtime().turn.prompt.uuid]}
      end

    says([text(answer(n)), Map.merge(result(answer(n)), origin)])
  end

  # A notice's own turn that asks the model nothing.
  def empty_turn(_id) do
    says([
      activity("running"),
      init(),
      Map.merge(result(""), %{"num_turns" => 0, "origin" => %{"kind" => "task-notification"}})
    ])
  end

  # The last notice's own turn begins, and asks the model.
  def own_turn, do: says([activity("running"), init(), requesting(), text("Looking")])

  def idle, do: says([activity("idle")])

  # The MC stops, Claude's process with it, and starts again, its project continuing
  # threads or not. A continued child is back once Claude started the prompt.
  def restart(_restarts, continue) do
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(%{"continueThreadsAfterServerUpdate" => continue}, version)

    working = status() == "running"
    services = [HalC2.Orchestration.TurnWatch, HalC2.Codex.Supervisor, Orchestration.Wake]
    Recovery.leaving(true)
    for id <- services ++ [HalC2.Shell, Streams], do: HalC2.Prop.stop_service(id)
    Recovery.leaving(false)

    for id <- [Streams, HalC2.Shell] ++ Enum.reverse(services),
        do: HalC2.Prop.start_service(id)

    for id <- [@parent, @child] do
      :ok = Streams.subscribe(id, self(), nil)
      Streams.flush_shell(id)
    end

    Recovery.run()
    Recovery.continue()

    if working and continue do
      await(@child, &prompt_started?/0)
      says([activity("running")])
    else
      look()
    end
  end

  # The task once everything asked for so far is done.
  def look do
    quiesce()

    case {status(), task()["result"], length(results())} do
      {"interrupted", _, told} -> {"interrupted", nil, told}
      {"running", _, told} -> {"running", nil, told}
      seen -> seen
    end
  end

  # Claude says all it still has to, and goes idle: the task has ended, as the child did.
  defp finish(%{ended: nil} = state) do
    call = finishing(state)
    seen = apply(__MODULE__, elem(call, 2), elem(call, 3))

    if postcondition(state, call, seen),
      do: finish(next_state(state, seen, call)),
      else: {:finishing, call, seen, expected(next_state(state, seen, call))}
  end

  defp finish(state) do
    child = stream(@child)

    running =
      for %{"status" => "running"} = item <- StreamState.list(child, "turn-item"), do: item

    runs = for run <- StreamState.list(child, "run"), run["completedAt"] == nil, do: run

    case {look() == expected(state), running, runs} do
      {true, [], []} -> :ok
      left -> {:left, left}
    end
  end

  defp finishing(state) do
    name =
      cond do
        state.open != [] -> {:command_ends, [hd(state.open)]}
        state.turn != nil and state.due != [] -> {:request, []}
        state.turn != nil -> {:answer, [state.n, state.turn]}
        match?([_], state.due) -> {:own_turn, []}
        state.due != [] -> {:empty_turn, [hd(state.due)]}
        true -> {:idle, []}
      end

    {:call, __MODULE__, elem(name, 0), elem(name, 1)}
  end

  # --- the real side ----------------------------------------------------------------

  defp start do
    home = HalC2.Prop.scratch_home("claude-child-task")
    work = Path.join(home, "work")
    gate = Path.join(home, "gate")
    Enum.each([work, gate], &File.mkdir_p!/1)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    # A resumed process reports its orphan, starts the prompt, and says no more: the
    # gate its answer waits for never opens.
    HalC2.Prop.put_env(:claude_command, [
      "env",
      "FAKE_CLAUDE_USAGE=1",
      "FAKE_CLAUDE_GATE=#{gate}",
      "FAKE_CLAUDE_ORPHANED=task-old",
      "FAKE_CLAUDE_ORPHANED_SILENT=1",
      "python3",
      "-u",
      @fake_claude
    ])

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        Streams,
        {Registry, keys: :duplicate, name: Orchestration.Delegation.Waits},
        HalC2.Shell,
        HalC2.Orchestration.TurnWatch
      ] ++
        for registry <- [
              HalC2.Claude.Registry,
              HalC2.Codex.Registry,
              HalC2.Acp.Registry,
              HalC2.Pi.Registry
            ] do
          Supervisor.child_spec({Registry, keys: :unique, name: registry}, id: registry)
        end ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          Orchestration.Wake,
          HalC2.Settings
        ]
    )

    create(@parent, %{"instanceId" => "codex", "model" => "gpt-5.4"}, work)
    create(@child, %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"}, work)
    delegate()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @child,
        "messageId" => "m1",
        "text" => "start and wait",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await(@child, &prompt_started?/0)
    says([activity("running"), requesting()])
    :ok
  end

  defp create(id, selection, work) do
    :ok = Streams.subscribe(id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => id,
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # The caller's turn that delegated the task is over: the result wakes it.
  defp delegate do
    open = %{"status" => "running", "completedAt" => nil}

    commit(@parent, [
      {"run", "parent-run", %{"id" => "parent-run", "ordinal" => 1, "status" => "completed"}},
      {"subagent", @task,
       Map.merge(open, %{
         "id" => @task,
         "origin" => "app_owned",
         "runId" => "parent-run",
         "childThreadId" => @child,
         "title" => "Task",
         "completionWake" => "always",
         "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
       })},
      {"node", @task, Map.put(open, "id", @task)},
      {"turn-item", "turn-item:subagent:#{@task}",
       Map.merge(open, %{
         "id" => "turn-item:subagent:#{@task}",
         "type" => "subagent",
         "runId" => "parent-run",
         "nodeId" => @task,
         "ordinal" => 0
       })}
    ])

    commit(@child, [
      {"thread", @child,
       %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}}}
    ])
  end

  defp commit(id, entities) do
    {:ok, _} =
      Streams.commit(
        id,
        :thread,
        for({kind, eid, s} <- entities, do: {kind, eid, %{"s" => s}})
      )
  end

  # Claude says `messages`, and the runtime and what it asked for are done with them.
  defp says(messages) do
    pid = runtime_pid()
    session = :sys.get_state(pid).session
    for message <- messages, do: send(pid, {:claude, session, {:message, message}})
    look()
  end

  # Until nothing the runtime asked for is under way: a wake's delivery, the start of its
  # run, and the checks a run's end starts, each of which may ask for the next.
  defp quiesce(deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    if pid = runtime_pid(), do: :sys.get_state(pid)
    :ok = Orchestration.Wake.drain()
    refs = for pid <- Task.Supervisor.children(Streams.Tasks), do: Process.monitor(pid)

    for ref <- refs do
      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "a task never ended"
      end
    end

    state = if pid = runtime_pid(), do: :sys.get_state(pid)
    # A wake between turns has a run on its way (`Wake`).
    waiting = match?(%{turn: nil, wake: %{buffer: [_ | _]}}, state)
    if refs != [] or waiting, do: quiesce(deadline), else: :ok
  end

  defp prompt_started? do
    pid = runtime_pid()
    pid != nil and match?(%{turn: %{prompt: %{started: true}}}, :sys.get_state(pid))
  end

  defp runtime, do: :sys.get_state(runtime_pid())

  defp runtime_pid do
    case Registry.lookup(HalC2.Claude.Registry, @child) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp task, do: StreamState.get(stream(@parent), "subagent")[@task]
  defp status, do: task()["status"]

  defp results do
    for %{"text" => "<delegated_task_result" <> _} = message <-
          StreamState.list(stream(@parent), "message"),
        do: message
  end

  defp stream(id), do: Streams.Server.state(Streams.ensure(id))

  # Until `fun` gives a truthy value, rechecked on each change to the thread's stream.
  defp await(id, fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    fun.() ||
      receive do
        {:hal_c2_stream, ^id, _} -> await(id, fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never got there"
      end
  end

  # --- what Claude says ---------------------------------------------------------------

  defp answer(n), do: "answer #{n}"

  defp activity(state),
    do: %{"type" => "system", "subtype" => "session_state_changed", "state" => state}

  defp init, do: %{"type" => "system", "subtype" => "init", "session_id" => "s-1"}
  defp requesting, do: %{"type" => "system", "subtype" => "status", "status" => "requesting"}

  defp launched(n) do
    [
      assistant(%{
        "type" => "tool_use",
        "id" => "bash-#{n}",
        "name" => "Bash",
        "input" => %{"command" => "run #{n}", "run_in_background" => true}
      }),
      %{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-#{n}",
        "tool_use_id" => "bash-#{n}",
        "description" => "run #{n}",
        "task_type" => "local_bash",
        "is_backgrounded" => true
      },
      %{
        "type" => "user",
        "message" => %{
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "bash-#{n}",
              "content" => "Command running in background with ID: task-#{n}"
            }
          ]
        }
      }
    ]
  end

  defp notice(n),
    do: %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-#{n}",
      "tool_use_id" => "bash-#{n}",
      "status" => "completed",
      "summary" => "run #{n} completed (exit code 0)"
    }

  defp text(text), do: assistant(%{"type" => "text", "text" => text})

  defp assistant(block) do
    message = %{"id" => "m#{System.unique_integer([:positive])}", "content" => [block]}
    %{"type" => "assistant", "message" => message}
  end

  defp result(text),
    do: %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "num_turns" => 1,
      "result" => text,
      "usage" => %{"input_tokens" => 1000, "output_tokens" => 50}
    }
end
