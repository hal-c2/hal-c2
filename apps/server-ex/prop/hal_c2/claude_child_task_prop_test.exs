defmodule HalC2.ClaudeChildTaskPropTest do
  @moduledoc """
  A state machine over one delegated task whose child runs on Claude
  (`HalC2.Claude.ThreadRuntime`), on the fake CLI in `test/support/fake_claude.py`,
  which the driver speaks for as Claude Code 2.1.355 does. In a turn, the child starts
  background commands and subagents of Claude's own, waiting on them
  (`hal_c2_background_wait`) or not; what follows says "command" for either. A command may
  end at any time, and its notice is due until the turn's next model request hears it;
  one still due when the turn ends gets a turn of Claude's own right after. Of several
  due, all but the last get an empty turn, and the last one's is answered or empty too.
  With nothing left due, Claude goes idle; a command may end just then, and its notice
  gets a turn after all or never does. An answer may come only in the turn's result, and
  a turn may fail or be cut short, which its result says in more ways than one. The MC restarts anywhere, at most twice, and
  its project continues the child or does not; a process resumed to continue first
  reports, in an empty turn, what the last one left.

  The promise (hal-c2#3649): the task runs while a turn of its child runs, is owed for a
  notice, or waits on a command, and across a restart that continues the child; it ends
  once none of that is so, with the last answer the child gave, as its last turn did when
  that failed or was cut short, or interrupted when nothing continued the child. Its caller
  is told once, and nothing changes it after, nor does a check whether the child is done
  end it early (hal-c2#3719). The child's process goes once the task completed, unless a
  monitor, which holds no task, still runs in it (upstream #34934).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, Streams, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Test.Mc.World
  alias HalC2.Test.StateWait

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  @child "child"
  @task "node:subagent:task"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  @max_restarts 2

  # The ways a turn ends without an answer, as its result says it, and the task then.
  @unfinished %{
    error: {%{"is_error" => true, "subtype" => "error_during_execution"}, "failed"},
    budget: {%{"terminal_reason" => "budget_exhausted"}, "failed"},
    rate_limited: {%{"api_error_status" => 429}, "failed"},
    overloaded: {%{"api_error_status" => 529}, "failed"},
    aborted: {%{"terminal_reason" => "aborted_streaming"}, "interrupted"}
  }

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
  # said: whether the turn said anything yet. held: whether its run waits for the turn of
  # a notice that was due as the last one ended. monitor: whether one runs. released:
  # whether the task's end let the process go. continued: whether a restart had the child,
  # its task ended, go on about the monitor it cut off: a run the task waits no more for.
  def initial_state,
    do: %{
      turn: :prompt,
      said: false,
      held: false,
      idle: false,
      open: [],
      due: [],
      silent: [],
      n: 1,
      answer: nil,
      restarts: 0,
      continued: false,
      ended: nil,
      monitor: false,
      released: false
    }

  def command(state) do
    for({weight, call} <- calls(state), precondition(state, call), do: {weight, call})
    |> frequency()
  end

  # Weighted to a child whose turn ended with commands running, whose notices are what
  # may end its task early.
  defp calls(state) do
    [
      {if(length(state.open ++ state.due) < 2, do: 20, else: 2),
       {:call, __MODULE__, :launch,
        [state.n, oneof([:command, :subagent]), oneof([true, true, false])]}},
      {4, {:call, __MODULE__, :monitor, [state.restarts]}},
      {3, {:call, __MODULE__, :request, []}},
      {if(state.open == [] and state.due == [] and not state.held, do: 1, else: 12),
       {:call, __MODULE__, :answer, [state.n, state.turn, ending(state)]}},
      {12, {:call, __MODULE__, :empty_turn, [List.first(state.due)]}},
      {2,
       {:call, __MODULE__, :failed_empty_turn,
        [List.first(state.due), oneof(Map.keys(@unfinished))]}},
      {if(state.held, do: 20, else: 4),
       {:call, __MODULE__, :own_turn, [oneof([true, false, false])]}},
      {4, {:call, __MODULE__, :idle, []}},
      {1, {:call, __MODULE__, :restart, [state.restarts, oneof([true, true, false])]}},
      {1, {:call, __MODULE__, :look, []}},
      {if(state.due == [], do: 2, else: 8), {:call, __MODULE__, :check, []}}
    ] ++
      Enum.flat_map(state.open, fn id ->
        [
          {if(state.due == [], do: 16, else: 4), {:call, __MODULE__, :command_ends, [id]}},
          {if(state.silent == [], do: 2, else: 12),
           {:call, __MODULE__, :ends_as_idle, [id, boolean()]}}
        ]
      end)
  end

  # How a turn ends: its answer a message of its own or only in the result, or none.
  defp ending(state) do
    unfinished = for how <- Map.keys(@unfinished), do: {1, how}
    frequency([{12, :said}, {if(state.said, do: 0, else: 24), :result_only}] ++ unfinished)
  end

  def precondition(state, {:call, _, :launch, [n, _kind, _waits]}),
    do: state.turn != nil and n == state.n

  def precondition(state, {:call, _, :monitor, [restarts]}),
    do: state.turn != nil and not state.monitor and restarts == state.restarts

  def precondition(state, {:call, _, :request, []}), do: state.turn != nil

  def precondition(state, {:call, _, :answer, [n, turn, how]}),
    do:
      state.turn != nil and turn == state.turn and n == state.n and
        not (state.said and how == :result_only)

  # A notice's own turn: empty for all but the last of those due.
  def precondition(state, {:call, _, :empty_turn, [id]}),
    do: state.turn == nil and id != nil and id == List.first(state.due)

  def precondition(state, {:call, _, :failed_empty_turn, [id, _how]}),
    do: precondition(state, {:call, __MODULE__, :empty_turn, [id]})

  def precondition(state, {:call, _, :own_turn, [_says]}),
    do: state.turn == nil and match?([_], state.due)

  def precondition(state, {:call, _, :ends_as_idle, [id, _answered]}),
    do:
      state.turn == nil and state.due == [] and not state.idle and not state.held and
        id in state.open

  def precondition(state, {:call, _, :idle, []}),
    do: state.turn == nil and state.due == [] and not state.idle and not state.released

  def precondition(state, {:call, _, :restart, [restarts, _continue]}),
    do: restarts == state.restarts and restarts < @max_restarts

  def precondition(state, {:call, _, :command_ends, [id]}), do: id in state.open
  def precondition(_state, {:call, _, look, []}) when look in [:look, :check], do: true

  def next_state(state, _result, {:call, _, :launch, [n, _kind, _waits]}),
    do: %{state | n: n + 1, open: state.open ++ [n]}

  def next_state(state, _result, {:call, _, :command_ends, [id]}),
    do: settled(%{state | open: state.open -- [id], due: state.due ++ [id]})

  def next_state(state, _result, {:call, _, :monitor, [_restarts]}), do: %{state | monitor: true}
  def next_state(state, _result, {:call, _, :request, []}), do: %{state | due: []}

  def next_state(state, _result, {:call, _, :answer, [n, _turn, how]})
      when is_map_key(@unfinished, how),
      do: unfinished(%{state | n: n + 1}, how)

  def next_state(state, _result, {:call, _, :answer, [n, _turn, _how]}),
    do:
      settled(%{
        state
        | n: n + 1,
          turn: nil,
          held: state.due != [],
          idle: false,
          answer: answer(n)
      })

  def next_state(state, _result, {:call, _, :empty_turn, [id]}),
    do: %{state | idle: false, due: state.due -- [id], silent: state.silent ++ [id]}

  def next_state(state, _result, {:call, _, :failed_empty_turn, [_id, how]}),
    do: unfinished(state, how)

  def next_state(state, _result, {:call, _, :own_turn, [says]}),
    do: %{state | turn: :own, said: says, idle: false, due: [], silent: []}

  def next_state(state, _result, {:call, _, :idle, []}),
    do: settled(%{state | idle: true, held: false, silent: []})

  def next_state(state, _result, {:call, _, :ends_as_idle, [id, true]}),
    do: %{state | open: state.open -- [id], due: [id], silent: []}

  def next_state(state, _result, {:call, _, :ends_as_idle, [id, false]}),
    do: settled(%{state | open: state.open -- [id], silent: [], idle: true})

  def next_state(%{ended: nil} = state, _result, {:call, _, :restart, [restarts, continue]}) do
    state = %{state | restarts: restarts + 1, open: [], due: [], silent: []}
    state = %{state | idle: false, held: false, said: false, monitor: false}

    if continue,
      do: %{state | turn: :prompt},
      else: %{state | turn: nil, idle: true, ended: "interrupted"}
  end

  def next_state(state, _result, {:call, _, :restart, [restarts, continue]}) do
    continued = continue and (state.monitor or state.continued)
    %{state | restarts: restarts + 1, idle: true, monitor: false, continued: continued}
  end

  def next_state(state, _result, {:call, _, look, []}) when look in [:look, :check], do: state

  defp unfinished(state, how) do
    {_, status} = @unfinished[how]

    %{state | turn: nil, held: false, idle: true, open: [], due: [], silent: []}
    |> Map.merge(%{ended: status, monitor: false})
  end

  defp settled(%{ended: nil} = state),
    do:
      if(owed?(state),
        do: state,
        else: %{state | ended: "completed", released: not state.monitor}
      )

  defp settled(state), do: state

  defp owed?(state),
    do: state.turn != nil or state.open != [] or state.due != [] or state.silent != []

  def postcondition(state, call, result) do
    next = next_state(state, result, call)

    shown?(call, result, expected(next)) and
      cond do
        next.released -> runtime_pid() == nil
        next.monitor -> runtime_pid() != nil
        true -> true
      end
  end

  # A turn that answered shows its own context, not that of the turn its run held on from.
  defp shown?({:call, _, :answer, [n, _turn, how]}, {seen, used}, expected),
    do: seen == expected and (how not in [:said, :result_only] or used == used(n, how))

  defp shown?(_call, seen, expected), do: seen == expected

  # What the context holds after answer `n`: as the request that gave it says, or, with
  # the answer only in the result, as that says.
  defp used(n, :result_only), do: 1000 * n + 500
  defp used(n, _how), do: 1000 * n

  # What `look/0` gives: the task's status, and once it ended its answer (that of a child
  # which did not finish is not promised) and the number of results its caller was sent.
  defp expected(%{ended: nil}), do: {"running", nil, 0}
  defp expected(%{ended: "completed"} = state), do: {"completed", state.answer, 1}
  defp expected(%{ended: status}), do: {status, nil, 1}

  # --- commands -------------------------------------------------------------------

  # The child starts a command or a subagent in the background, and says it waits on it
  # (`hal_c2_background_wait`) or does not.
  def launch(n, kind, waits) do
    seen = says(launched(n, kind))
    task = "task-#{n}"

    if waits,
      do: {:ok, [^task]} = HalC2.Claude.ThreadRuntime.await_background(@child, [task], true)

    seen
  end

  # A command ends. Claude, idle, starts on its notice.
  def command_ends(id), do: says([notice(id)])

  # The child starts a monitor, and does not say it waits on it.
  def monitor(restarts) do
    id = "mon-#{restarts}"

    says([
      assistant(%{
        "type" => "tool_use",
        "id" => id,
        "name" => "Monitor",
        "input" => %{"command" => "tail -f dev.log", "persistent" => false}
      }),
      %{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-#{id}",
        "tool_use_id" => id,
        "description" => "Watch the dev log",
        "task_type" => "monitor"
      },
      %{
        "type" => "user",
        "message" => %{
          "content" => [
            %{"type" => "tool_result", "tool_use_id" => id, "content" => "Monitor started"}
          ]
        }
      }
    ])
  end

  # The turn asks the model again, which hears the notices due.
  def request, do: says([requesting()])

  # A command ends as Claude goes idle, whose notice Claude then has a turn for, or none:
  # then the time a held notice has runs out.
  def ends_as_idle(id, true), do: says([notice(id), activity("idle")])

  def ends_as_idle(id, false) do
    HalC2.Prop.put_env(:claude_notice_hold_ms, 0)
    says([notice(id), activity("idle")])
    await(@child, fn -> match?(none when none in [nil, []], runtime()[:notices]) end)
    HalC2.Prop.put_env(:claude_notice_hold_ms, 30_000)
    look()
  end

  # The turn ends: the MC's prompt's names it, Claude's own its notice.
  def answer(n, turn, how) do
    origin =
      case turn do
        # A turn whose prompt a notice's turn followed on is Claude's own by now.
        :own -> %{"origin" => %{"kind" => "task-notification"}}
        :prompt -> %{"user_message_uuids" => [runtime().turn.prompt.uuid]}
      end

    {extra, _} = Map.get(@unfinished, how, {%{}, nil})
    said = if how == :result_only, do: [], else: [text(answer(n), usage(used(n, how)))]
    billed = %{"usage" => usage(used(n, :result_only))}
    end_of_turn = answer(n) |> result() |> Map.merge(billed) |> Map.merge(origin)
    {says(said ++ [Map.merge(end_of_turn, extra)]), used_tokens()}
  end

  defp usage(input), do: %{"input_tokens" => input, "output_tokens" => 0}

  # What the child's last turn shows the context to hold.
  defp used_tokens do
    turns = StreamState.list(stream(@child), "provider-turn")
    get_in(List.last(turns), ["tokenUsage", "usedTokens"])
  end

  # A notice's own turn that asks the model nothing.
  def empty_turn(_id), do: says(empty_turn_with(%{}))

  # One that ends before it asks the model, on a limit or an error.
  def failed_empty_turn(_id, how), do: says(empty_turn_with(elem(@unfinished[how], 0)))

  defp empty_turn_with(extra) do
    empty = %{"num_turns" => 0, "origin" => %{"kind" => "task-notification"}}
    [activity("running"), init(), result("") |> Map.merge(empty) |> Map.merge(extra)]
  end

  # The last notice's own turn begins, and asks the model, which says something at once
  # or not.
  def own_turn(says),
    do:
      says(
        [activity("running"), init(), requesting()] ++ if(says, do: [text("Looking")], else: [])
      )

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

    cond do
      working and continue ->
        await_prompt()
        says([activity("running")])

      # The child goes on about its monitor. A restart before that run started would queue
      # it again, its project continuing threads or not.
      Enum.any?(StreamState.list(stream(@child), "run"), &(&1["completedAt"] == nil)) ->
        await_prompt()
        look()

      true ->
        look()
    end
  end

  # Whether the child is done is looked at anew, as `HalC2.Orchestration.IdleSessions`
  # does at any time: a task that still runs goes on.
  def check do
    Orchestration.Delegation.settle_if_quiet(@child)
    look()
  end

  # The task once everything asked for so far is done.
  def look do
    quiesce()

    case {status(), task()["result"], length(results())} do
      {"completed", _, _} = seen -> seen
      {status, _, told} -> {status, nil, told}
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
      for kind <- ["turn-item", "subagent"],
          %{"status" => "running"} = item <- StreamState.list(child, kind),
          not (state.monitor and item["toolName"] == "Monitor"),
          do: item

    runs =
      for run <- StreamState.list(child, "run"),
          run["completedAt"] == nil,
          not state.continued,
          do: run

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
        state.turn != nil -> {:answer, [state.n, state.turn, :said]}
        match?([_], state.due) -> {:own_turn, [true]}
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

    await_prompt()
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
    runtime()
    :ok = Orchestration.Wake.drain()
    refs = for pid <- Task.Supervisor.children(Streams.Tasks), do: Process.monitor(pid)

    for ref <- refs do
      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "a task never ended"
      end
    end

    state = runtime()
    # A wake between turns has a run on its way (`Wake`).
    waiting = match?(%{turn: nil, wake: %{buffer: [_ | _]}}, state)
    if refs != [] or waiting, do: quiesce(deadline), else: :ok
  end

  defp await_prompt do
    @child |> await(&runtime_pid/0) |> StateWait.until(&World.prompt_started?/1, @wait_ms)
  end

  # Nil once the runtime is gone, which the end of the task lets go at any time.
  defp runtime do
    with pid when pid != nil <- runtime_pid(), do: :sys.get_state(pid)
  catch
    :exit, {reason, {:sys, :get_state, _}} when reason != :timeout -> nil
  end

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
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "never got there: #{inspect(whereabouts(id))}"
      end
  end

  # What a wait that ran out names: the thread's runs, and the prompt its runtime is at.
  defp whereabouts(id) do
    runs = for run <- StreamState.list(stream(id), "run"), do: Map.take(run, ~w(status error))
    state = runtime()
    {runs, state && state.turn && state.turn[:prompt], state && state.notices}
  end

  # --- what Claude says ---------------------------------------------------------------

  defp answer(n), do: "answer #{n}"

  defp activity(state),
    do: %{"type" => "system", "subtype" => "session_state_changed", "state" => state}

  defp init, do: %{"type" => "system", "subtype" => "init", "session_id" => "s-1"}
  defp requesting, do: %{"type" => "system", "subtype" => "status", "status" => "requesting"}

  defp launched(n, kind) do
    {name, input, type, launched} =
      case kind do
        :command ->
          {"Bash", %{"command" => "run #{n}"}, "local_bash",
           "Command running in background with ID: task-#{n}"}

        :subagent ->
          {"Agent", %{"description" => "run #{n}", "prompt" => "run #{n}"}, "local_agent",
           "Async agent launched"}
      end

    [
      assistant(%{
        "type" => "tool_use",
        "id" => "tool-#{n}",
        "name" => name,
        "input" => Map.put(input, "run_in_background", true)
      }),
      %{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-#{n}",
        "tool_use_id" => "tool-#{n}",
        "description" => "run #{n}",
        "task_type" => type,
        "is_backgrounded" => true
      },
      %{
        "type" => "user",
        "message" => %{
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "tool-#{n}",
              "content" => launched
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
      "tool_use_id" => "tool-#{n}",
      "status" => "completed",
      "summary" => "run #{n} completed (exit code 0)"
    }

  defp text(text), do: assistant(%{"type" => "text", "text" => text})

  defp text(text, usage), do: put_in(text(text), ["message", "usage"], usage)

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
