defmodule HalC2.CodexGoalsPropTest do
  @moduledoc """
  A state machine over one Codex goal's run (`HalC2.Codex.ThreadRuntime`): the user
  sets a goal with `/goal`, its first turn ends with the goal still active, and from
  there Codex starts turns of its own for it, changes the goal (completes it, pauses
  it, runs out of budget), or does not go on before the grace runs out; the user may
  press Stop; the app-server may exit; and once the run has ended Codex may still
  start a turn for the goal, or a grace armed before it ended may still fire. At any
  point Codex may report the usage of one of the goal's turns, the running one or one
  that ended, a run that ended included, or of a turn or thread that is not the
  conversation's.

  The promise: the goal's turns are one run, running until the goal stops being
  active between turns, the grace runs out, or the user stops it, and each turn
  Codex starts for it is a provider turn of that run. A run that ends with the goal
  still active (the grace, or Stop) pauses it, and a turn Codex starts for it after
  that is stopped; a goal Codex itself took out of active is left as it is, and so
  are its later turns. A run whose app-server exits fails, and a grace that fires
  after leaves the thread's runtime and its run as they were. A usage report lands on
  the provider turn it names, whether a turn is running or not
  (`HalC2.Orchestration.Handoff.room/3` counts it there), stamped with the time it was
  reported, and fills the context meter; a provider turn Codex reports none for keeps
  none, never an earlier turn's, and a report of a turn the MC never recorded or of
  another thread changes nothing.

  The goal runs on the fake app-server in `test/support/fake_codex.py` with
  FAKE_CODEX_GOAL_STALL set, so Codex never goes on by itself: the test plays its
  side, and fires the grace timer itself (the runtime's own is set far off). The goal's
  first turn leaves a command running in the background (FAKE_CODEX_GOAL_BACKGROUND).

  A command a goal's turn leaves running in the background may finish during a later
  turn of the run, between two of its turns, or after the run. Each result reaches
  Codex exactly once, never both ways: during a turn it is steered into that turn,
  and nothing waits behind the run for it (upstream #33268); between turns it waits
  for Codex's next turn and is steered into it as it starts (#3328), or, when the run
  ends first (the goal stops being active, the grace runs out, the user stops it, the
  app-server exits), it is delivered after the run; after the run it is delivered in
  a run of its own, after which a turn Codex starts for the goal is left as it is.
  A command the user stopped by a signal to its process reaches Codex not at all, however
  its end finds the run; a signal that did not get to it, or that was for another
  thread's command, changes nothing.

  A turn of the goal may delegate a task. One that completes while the task's result is
  still to come ends the run with the goal paused at once, rather than waiting for
  Codex's next turn, and a turn Codex starts for it then is stopped (upstream #34898).
  The next turn that is not a goal command resumes a goal paused so, and pauses it again
  while the result is still out; looking at the goal with `/goal` leaves it waiting. One
  Codex refuses to take up again waits for the turn after. A goal that was not paused for
  the task is left as it is.

  Or Codex has already worked the goal to its end, in turns of its own, by the time
  the runtime reads its answer to the activation (FAKE_CODEX_GOAL_ANSWER_LAST): what
  Codex said after it was asked is not dropped as stale, so the run ends with the goal
  complete, and a turn Codex starts later is left as it is.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-goal-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @objective "ship the fix"

  # What a goal Codex reports shows as on the provider thread.
  @shown %{"complete" => "complete", "paused" => "paused", "budgetLimited" => "budget_limited"}

  property "a Codex goal's turns are one run, which pauses a goal it leaves active",
    numtests: HalC2.Prop.numtests(25),
    max_size: 12 do
    forall answered_last <- frequency([{3, false}, {1, true}]) do
      forall cmds <- commands(__MODULE__, initial(answered_last)) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              started = start(answered_last)
              {history, state, result} = run_commands(__MODULE__, cmds)
              HalC2.Prop.stop_services()

              for key <- [:codex_command, :codex_goal_grace_ms],
                  do: Application.delete_env(:hal_c2, key)

              for key <-
                    ~w(FAKE_CODEX_TRACE FAKE_CODEX_KEEP_TURN FAKE_CODEX_PROCESS_TURN_IDS FAKE_CODEX_GOAL_STALL FAKE_CODEX_GOAL_BACKGROUND FAKE_CODEX_GOAL_ANSWER_LAST FAKE_CODEX_GOAL_REFUSE),
                  do: System.delete_env(key)

              (started == started(answered_last) and result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> when_fail(IO.puts("started as #{inspect(started)}"))
              |> aggregate(command_names(cmds))
            end,
            fn -> %{answered_last: answered_last, cmds: cmds} end
          )
        end
      end
    end
  end

  # Starts the goal's run, and returns what it shows once started.
  defp start(answered_last) do
    home = HalC2.Prop.scratch_home("codex-goals")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    trace = Path.join(home, "codex.log")
    Process.put(:trace, trace)
    System.put_env("FAKE_CODEX_TRACE", trace)
    # A turn the test plays goes on after a steer, until the test ends it.
    keep_turn = Path.join(home, "keep-turn")
    File.touch!(keep_turn)
    System.put_env("FAKE_CODEX_KEEP_TURN", keep_turn)
    refuse = Path.join(home, "refuse-goal")
    Process.put(:refuse_goal, refuse)
    System.put_env("FAKE_CODEX_GOAL_REFUSE", refuse)
    # A run after the app-server exits gets a new one, whose turns must not take the
    # names of the old one's, as a real Codex's never do.
    System.put_env("FAKE_CODEX_PROCESS_TURN_IDS", "1")

    if answered_last,
      do: System.put_env("FAKE_CODEX_GOAL_ANSWER_LAST", "1"),
      else: System.put_env(%{"FAKE_CODEX_GOAL_STALL" => "1", "FAKE_CODEX_GOAL_BACKGROUND" => "1"})

    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    Application.put_env(:hal_c2, :codex_goal_grace_ms, 3_600_000)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Orchestration.Wake,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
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
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "/goal #{@objective}",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    Process.delete(:late)
    Process.delete(:stale_hold)
    [%{"id" => goal_run}] = StreamState.list(current(@tid), "run")
    Process.put(:goal_run, goal_run)

    if answered_last do
      # The fake's two turns for the goal, the last completing it.
      Process.put(:goal_turns, 2)
      await_until(fn -> observed().run != "running" end, "the goal's run never ended")
      {_, %{native_thread_id: thread}} = runtime()
      Process.put(:native_thread, thread)
    else
      Process.put(:goal_turns, 0)

      # The goal's first turn (the fake's scripted reply) ends with the goal active.
      await_until(
        fn ->
          case runtime() do
            {_, %{goal_hold: hold, native_thread_id: thread}} when hold != nil ->
              Process.put(:native_thread, thread)
              observed().run == "running"

            _ ->
              false
          end
        end,
        "the goal's first turn never ended"
      )
    end

    # The provider turns the run has so far, by their native ids: the goal's first
    # turn, then those Codex started for it.
    first =
      for %{"id" => "provider-turn:codex:" <> native} <-
            StreamState.list(current(@tid), "provider-turn"),
          not String.starts_with?(native, "goal-turn-"),
          do: native

    goal_turns = for n <- 1..Process.get(:goal_turns)//1, do: "goal-turn-#{n}"
    Process.put(:native_turns, first ++ goal_turns)
    Process.put(:command_turn, List.first(first))

    settle_runtime()
    observed()
  end

  # What `start/1` should find: the model's initial state, as `observed/0` reads it.
  defp started(answered_last) do
    answered_last
    |> initial()
    |> Map.take([:run, :goal, :turns, :late, :usage, :meter, :steers])
    |> Map.merge(%{runs: 1, wakes: []})
  end

  # --- model ---------------------------------------------------------------------

  # phase: :held (between the goal's turns, waiting for Codex's next), :turn (a turn
  # Codex started for the goal is running), :ended (the run ended) or :exited (the
  # app-server exited, so nothing more comes from Codex). turns: the
  # run's provider turns. stops: whether a turn Codex starts after the run is stopped.
  # usage: the tokens each provider turn (by its index) last reported. bg: a command a
  # goal's turn started, `:running` in it, `:left` running in the background after
  # it, or `:pending`, finished between the goal's turns with its result not yet told.
  # steers: the turn/steers Codex was sent. wakes: the runs a background command's
  # result was delivered in and those of the user's messages, after the goal's. stopped: whether the user is stopping the
  # command `bg` is of. task: whether a delegated task's result is still to come. waits:
  # whether the goal is paused for it. shows: the runs of a `/goal` that looked at it.
  # `:resumed`: the task's result came to a goal that waited, and its run holds for
  # Codex's next turn as the goal's did.
  def initial_state, do: initial(false)

  defp initial(false),
    do: %{
      phase: :held,
      run: "running",
      goal: "active",
      turns: 1,
      stops: false,
      late: nil,
      usage: %{},
      meter: nil,
      bg: :left,
      stopped: false,
      steers: 0,
      wakes: 0,
      task: false,
      waits: false,
      shows: 0
    }

  defp initial(true),
    do: %{
      phase: :ended,
      run: "completed",
      goal: "complete",
      turns: 3,
      stops: false,
      late: nil,
      usage: %{},
      meter: nil,
      bg: nil,
      stopped: false,
      steers: 0,
      wakes: 0,
      task: false,
      waits: false,
      shows: 0
    }

  def command(%{phase: :held} = state) do
    frequency([
      {8, {:call, __MODULE__, :continue_goal, []}},
      {2, {:call, __MODULE__, :grace, []}},
      {2, {:call, __MODULE__, :goal_update, [oneof(Map.keys(@shown))]}},
      {1, {:call, __MODULE__, :stop, []}},
      {1, {:call, __MODULE__, :exit_app_server, []}},
      {2, report_usage(state)}
      | background(state)
    ])
  end

  def command(%{phase: :turn} = state) do
    frequency([
      {if(state.task, do: 12, else: 4), {:call, __MODULE__, :finish_turn, []}},
      {2, {:call, __MODULE__, :goal_update, [oneof(Map.keys(@shown))]}},
      {1, {:call, __MODULE__, :stop, []}},
      {1, {:call, __MODULE__, :exit_app_server, []}},
      {2, report_usage(state)}
      | background(state) ++
          if(state.task, do: [], else: [{8, {:call, __MODULE__, :delegate_task, []}}])
    ])
  end

  def command(%{phase: :ended} = state),
    do:
      frequency([
        {1, {:call, __MODULE__, :late_turn, []}},
        {1, report_usage(state)},
        {1, {:call, __MODULE__, :show_goal, []}},
        {if(state.waits and not state.task, do: 12, else: 1),
         {:call, __MODULE__, :send_message, []}}
        | background(state) ++
            if(state.task, do: [{6, {:call, __MODULE__, :finish_task, [boolean()]}}], else: [])
      ])

  def command(%{phase: :resumed} = state), do: report_usage(state)

  def command(%{phase: :exited}), do: {:call, __MODULE__, :stale_grace, []}

  def precondition(state, {:call, _, call, []})
      when call in [:late_turn, :show_goal, :send_message],
      do: state.phase == :ended

  def precondition(state, {:call, _, :delegate_task, []}),
    do: state.phase == :turn and not state.task

  def precondition(state, {:call, _, :finish_task, [_taken]}),
    do: state.phase == :ended and state.task

  def precondition(state, {:call, _, :start_command, []}),
    do: state.phase == :turn and state.bg == nil

  def precondition(state, {:call, _, :finish_command, []}),
    do: state.phase in [:held, :turn, :ended] and state.bg == :left

  def precondition(state, {:call, _, :stop_command, [_stop]}),
    do: state.phase != :exited and state.bg in [:running, :left]

  def precondition(state, {:call, _, :report_usage, [whose, _used]}),
    do: state.phase != :exited and reported_turn(whose) < goal_turns(state)

  def precondition(state, {:call, _, :stale_grace, []}), do: state.phase == :exited
  def precondition(state, {:call, _, :continue_goal, []}), do: state.phase == :held
  def precondition(state, {:call, _, :grace, []}), do: state.phase == :held
  def precondition(state, {:call, _, :finish_turn, []}), do: state.phase == :turn
  def precondition(state, {:call, _, _, _}), do: state.phase in [:held, :turn]

  def next_state(state, _result, {:call, _, :start_command, []}),
    do: %{state | bg: :running, stopped: false}

  def next_state(state, _result, {:call, _, :stop_command, [stop]}),
    do: %{state | stopped: if(stop == :another, do: state.stopped, else: stop == :sent)}

  # The user stopped it: nobody is told.
  def next_state(%{stopped: true} = state, _result, {:call, _, :finish_command, []}),
    do: %{state | bg: nil, stopped: false}

  def next_state(%{phase: :turn} = state, _result, {:call, _, :finish_command, []}),
    do: %{state | bg: nil, steers: state.steers + 1}

  # Between the goal's turns there is no turn to steer into: the result waits for the
  # next one, and nothing is queued behind the run.
  def next_state(%{phase: :held} = state, _result, {:call, _, :finish_command, []}),
    do: %{state | bg: :pending}

  def next_state(state, _result, {:call, _, :finish_command, []}),
    do: next_turn(%{state | bg: nil}, true)

  def next_state(state, _result, {:call, _, :send_message, []}), do: next_turn(state, true)

  # A result that waited for the turn is steered into it as it starts.
  def next_state(%{bg: :pending} = state, _result, {:call, _, :continue_goal, []}),
    do: %{
      state
      | phase: :turn,
        turns: state.turns + 1,
        late: nil,
        bg: nil,
        steers: state.steers + 1
    }

  def next_state(state, _result, {:call, _, :continue_goal, []}),
    do: %{state | phase: :turn, turns: state.turns + 1, late: nil}

  def next_state(state, _result, {:call, _, :grace, []}),
    do: state |> ended("completed", "paused", true) |> after_run()

  def next_state(%{phase: :held} = state, _result, {:call, _, :goal_update, [status]}),
    do: state |> ended("completed", @shown[status], false) |> after_run()

  def next_state(state, _result, {:call, _, :goal_update, [status]}),
    do: %{state | goal: @shown[status]}

  def next_state(state, _result, {:call, _, :delegate_task, []}), do: %{state | task: true}

  def next_state(state, _result, {:call, _, :show_goal, []}),
    do: %{state | shows: state.shows + 1, stops: false}

  def next_state(state, _result, {:call, _, :finish_task, [taken]}),
    do: next_turn(%{state | task: false}, taken)

  # The task's result is what the goal goes on with.
  def next_state(%{goal: "active", task: true} = state, _result, {:call, _, :finish_turn, []}),
    do: ended(%{state | bg: left(state.bg), waits: true}, "completed", "paused", true)

  # A command still running when its turn completes goes on in the background.
  def next_state(%{goal: "active"} = state, _result, {:call, _, :finish_turn, []}),
    do: %{state | phase: :held, bg: left(state.bg)}

  def next_state(state, _result, {:call, _, :finish_turn, []}),
    do: ended(%{state | bg: left(state.bg)}, "completed", state.goal, false)

  # Stop pauses a goal still active; between turns it ends the run at once. It stops
  # the commands the run left running; a result already in still reaches Codex.
  def next_state(%{goal: "active"} = state, _result, {:call, _, :stop, []}),
    do: %{state | bg: stopped(state.bg)} |> ended("interrupted", "paused", true) |> after_run()

  def next_state(state, _result, {:call, _, :stop, []}),
    do: %{state | bg: stopped(state.bg)} |> ended("interrupted", state.goal, false) |> after_run()

  def next_state(state, _result, {:call, _, :exit_app_server, []}),
    do: after_run(%{state | phase: :exited, run: "failed", late: nil, bg: stopped(state.bg)})

  def next_state(state, _result, {:call, _, :late_turn, []}), do: %{state | late: state.stops}

  def next_state(state, _result, {:call, _, :report_usage, [turn, used]}) when is_integer(turn),
    do: %{state | usage: Map.put(state.usage, turn, used), meter: used}

  # Neither the turn nor the meter is that report's.
  def next_state(state, _result, {:call, _, :report_usage, [_foreign, _used]}), do: state

  def next_state(state, _result, _call), do: state

  # A turn after the goal's run, in a run whose one provider turn it is. A goal that waited
  # goes on in it when Codex takes it up again (`taken`), and waits again after it while the
  # task's result is still out. A turn Codex starts for the goal after any other such run is
  # not one it started before it heard of the pause, so it is left as it is.
  defp next_turn(state, taken) do
    state = %{state | wakes: state.wakes + 1, turns: state.turns + 1, stops: false}

    cond do
      not (state.waits and taken) -> state
      state.task -> %{state | stops: true}
      true -> %{state | phase: :resumed, goal: "active", waits: false}
    end
  end

  defp ended(state, run, goal, stops),
    do: %{state | phase: :ended, run: run, goal: goal, stops: stops, late: nil}

  defp left(:running), do: :left
  defp left(bg), do: bg

  defp stopped(:pending), do: :pending
  defp stopped(_bg), do: nil

  # A result that waited for a goal turn that never came is delivered once the run has
  # ended, in a run of its own.
  defp after_run(%{bg: :pending} = state),
    do: %{state | bg: nil, wakes: state.wakes + 1, turns: state.turns + 1, stops: false}

  defp after_run(state), do: state

  # The status of each run a result was delivered in. One starts once the goal's run has
  # ended, and the app-server's exit ends it from a goal still active: Codex keeps
  # that goal, so the run of a result it had waited for works it on, waiting for
  # Codex's next turn as the goal's did.
  defp wake_runs(%{phase: :exited, wakes: 1}), do: ["running"]

  defp wake_runs(%{phase: :resumed} = state),
    do: List.duplicate("completed", state.wakes + state.shows - 1) ++ ["running"]

  defp wake_runs(state), do: List.duplicate("completed", state.wakes + state.shows)

  # The provider turns of the goal's run.
  defp goal_turns(state), do: state.turns - state.wakes

  defp background(%{bg: nil, phase: :turn}),
    do: [{2, {:call, __MODULE__, :start_command, []}}]

  defp background(%{bg: :running, phase: :turn}), do: [stop_command()]

  defp background(%{bg: :left, phase: phase}) when phase != :exited,
    do: [stop_command(), {3, {:call, __MODULE__, :finish_command, []}}]

  defp background(_state), do: []

  defp stop_command,
    do:
      {2,
       {:call, __MODULE__, :stop_command, [frequency([{3, :sent}, {1, :failed}, {1, :another}])]}}

  def postcondition(state, {:call, _, :stale_grace, []} = call, {alive, seen}),
    do: alive and postcondition(state, call, seen)

  def postcondition(state, call, seen) do
    expected = next_state(state, nil, call)

    seen == %{
      runs: 1 + expected.wakes + expected.shows,
      wakes: wake_runs(expected),
      steers: expected.steers,
      run: expected.run,
      goal: expected.goal,
      turns: expected.turns,
      late: expected.late,
      usage: expected.usage,
      meter: expected.meter
    }
  end

  defp reported_turn({:other_thread, turn}), do: turn
  defp reported_turn(:unknown), do: 0
  defp reported_turn(turn), do: turn

  # Codex reports the usage of one of the run's provider turns so far, or of a turn the
  # MC never recorded (`:unknown`), or of one of the run's turns' ids on another thread
  # (`{:other_thread, turn}`).
  defp report_usage(state) do
    turn = integer(0, goal_turns(state) - 1)
    whose = frequency([{4, turn}, {1, :unknown}, {1, {:other_thread, turn}}])
    {:call, __MODULE__, :report_usage, [whose, integer(1, 150_000)]}
  end

  # --- commands ------------------------------------------------------------------

  # Codex starts its next turn for the goal.
  def continue_goal do
    n = Process.get(:goal_turns) + 1
    Process.put(:goal_turns, n)
    Process.put(:native_turn, "goal-turn-#{n}")
    Process.put(:native_turns, Process.get(:native_turns) ++ ["goal-turn-#{n}"])
    # The turn is the one a steer reaches from its start: a result that waited for it
    # is steered in as it starts. Answered once the fake has read what came before.
    {_, runtime} = runtime()

    HalC2.JsonRpc.Connection.call(runtime.conn, "test/turn", %{
      "threadId" => Process.get(:native_thread),
      "turnId" => "goal-turn-#{n}"
    })

    notify("turn/started", %{"turn" => %{"id" => "goal-turn-#{n}", "status" => "inProgress"}})
    settle_runtime()
    delivered()
    observed()
  end

  # The running goal turn starts a command that runs on in a background terminal.
  def start_command do
    Process.put(:command_turn, Process.get(:native_turn))

    notify("item/started", %{
      "turnId" => Process.get(:native_turn),
      "item" => command_item("inProgress")
    })

    settle_runtime()
    observed()
  end

  # The goal's turn delegates a task, as `HalC2.Orchestration.Delegation` records one.
  def delegate_task do
    commit_task(%{
      "id" => "task-1",
      "origin" => "app_owned",
      "runId" => Process.get(:goal_run),
      "status" => "running",
      "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
    })

    observed()
  end

  # The task ends, and its result wakes the thread. `taken`: whether Codex takes up a goal
  # again in that turn, or refuses to.
  def finish_task(taken) do
    commit_task(%{
      "status" => "completed",
      "completionDelivery" => %{"state" => "delivered", "observedByRunId" => nil}
    })

    if not taken, do: File.touch!(Process.get(:refuse_goal))
    seen = say("The worker is done")
    File.rm(Process.get(:refuse_goal))
    seen
  end

  def send_message, do: say("Carry on")

  # The user looks at the goal.
  def show_goal, do: say("/goal")

  defp commit_task(fields) do
    :ok =
      HalC2.Streams.transact(@tid, :thread, fn state ->
        {[Orchestration.upsert(state, "subagent", "task-1", &Map.merge(&1 || %{}, fields))], :ok}
      end)
  end

  defp say(text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    settle_runtime()
    delivered()
    observed()
  end

  # The user stops the command's process: the signal is on its way, did not get there
  # after all, or is for a command of another thread.
  def stop_command(:sent), do: tell_stop("cmd-goal-bg", :sent)
  def stop_command(:failed), do: tell_stop("cmd-goal-bg", :failed)
  def stop_command(:another), do: tell_stop("cmd-of-another-thread", :sent)

  defp tell_stop(command, stop) do
    :ok = HalC2.Codex.ThreadRuntime.command_stop(command, stop)
    settle_runtime()
    observed()
  end

  # The command a goal's turn left in the background exits, and Codex reports it.
  def finish_command do
    notify("item/completed", %{
      "turnId" => Process.get(:command_turn),
      "item" =>
        Map.merge(command_item("completed"), %{
          "exitCode" => 0,
          "aggregatedOutput" => "42 passed\n"
        })
    })

    settle_runtime()
    delivered()
    observed()
  end

  # Behind every result the runtime handed on: sent, and a run it started ended.
  defp delivered do
    :ok = HalC2.Orchestration.Wake.drain()

    await_until(
      fn ->
        Enum.all?(observed().wakes, &(&1 in ~w(completed failed interrupted))) or
          match?({_, %{goal_hold: hold}} when hold != nil, runtime())
      end,
      "the result's run never ended or waited for the goal"
    )

    settle_runtime()
  end

  defp command_item(status),
    do: %{
      "type" => "commandExecution",
      "id" => "cmd-goal-bg",
      "command" => "npm test -- --watch",
      "processId" => "4276",
      "source" => "unifiedExecStartup",
      "status" => status
    }

  # The grace runs out with no turn from Codex.
  def grace do
    {pid, %{goal_hold: hold}} = runtime()
    send(pid, {:goal_grace, hold})
    await_until(fn -> observed().run != "running" end, "the run never ended")
    settle_runtime()
    delivered()
    observed()
  end

  # Codex reports the goal as `status`: done, paused or out of budget.
  def goal_update(status) do
    notify("thread/goal/updated", %{
      "goal" => %{"objective" => @objective, "status" => status, "tokensUsed" => 10}
    })

    settle_runtime()
    delivered()
    observed()
  end

  def finish_turn do
    notify("turn/completed", %{
      "turn" => %{"id" => Process.get(:native_turn), "status" => "completed"}
    })

    settle_runtime()
    observed()
  end

  # The user presses Stop. A running turn ends once Codex reports it interrupted,
  # as the fake does for every turn/interrupt.
  def stop do
    {pid, _} = runtime()
    :ok = GenServer.call(pid, :interrupt)
    await_until(fn -> observed().run != "running" end, "the run never stopped")
    settle_runtime()
    delivered()
    observed()
  end

  # Codex starts another turn for the goal after the run ended.
  def late_turn do
    n = Process.get(:goal_turns) + 1
    Process.put(:goal_turns, n)
    Process.put(:late, "goal-turn-#{n}")
    notify("turn/started", %{"turn" => %{"id" => "goal-turn-#{n}", "status" => "inProgress"}})
    settle_runtime()
    # The runtime does not wait on Codex's answer to a stop; a call of our own through
    # the same app-server, after it, is answered once the fake has read the stop.
    {_, runtime} = runtime()
    HalC2.JsonRpc.Connection.call(runtime.conn, "test/ping", %{})
    observed()
  end

  # Codex reports `used` tokens for the run's `turn`th provider turn, named by its id,
  # or for a turn or thread that is not the conversation's.
  def report_usage(whose, used) do
    {thread, turn} =
      case whose do
        :unknown -> {Process.get(:native_thread), "an-unrecorded-turn"}
        {:other_thread, turn} -> {"another-thread", Enum.at(Process.get(:native_turns), turn)}
        turn -> {Process.get(:native_thread), Enum.at(Process.get(:native_turns), turn)}
      end

    notify("thread/tokenUsage/updated", %{
      "threadId" => thread,
      "turnId" => turn,
      "tokenUsage" => %{
        "last" => %{"totalTokens" => used, "inputTokens" => used},
        "modelContextWindow" => 200_000
      }
    })

    settle_runtime()
    observed()
  end

  # The app-server exits (killed by the pid its connection started, never by name).
  def exit_app_server do
    {pid, %{conn: conn, goal_hold: hold}} = runtime()
    Process.put(:stale_hold, hold || Process.get(:stale_hold))
    ref = Process.monitor(conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> :ok
    end

    await_until(fn -> observed().run != "running" end, "the run never failed")
    # Behind the runtime's handling of its connection's end.
    _ = :sys.get_state(pid)
    delivered()
    observed()
  end

  # A grace armed before the app-server exited fires after.
  def stale_grace do
    {pid, _} = runtime()
    send(pid, {:goal_grace, Process.get(:stale_hold)})

    # Behind the grace in the runtime's mailbox.
    alive =
      try do
        is_map(:sys.get_state(pid))
      catch
        :exit, _ -> false
      end

    {alive, observed()}
  end

  # --- the real side ---------------------------------------------------------------

  # As the app-server would send it; the `:settle` call after rides behind it,
  # so what is read back is what its handling committed.
  defp notify(method, params) do
    {pid, runtime} = runtime()
    params = Map.put_new(params, "threadId", Process.get(:native_thread))
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  defp settle_runtime do
    case runtime() do
      {pid, _} -> GenServer.call(pid, :settle)
      nil -> :ok
    end
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  defp observed do
    state = current(@tid)
    runs = StreamState.list(state, "run")
    thread = state |> StreamState.list("provider-thread") |> List.first()
    turns = StreamState.get(state, "provider-turn")

    # A turn's usage must carry when it was reported; one without shows as such.
    usage =
      for {native, index} <- Enum.with_index(Process.get(:native_turns, [])),
          kept = get_in(turns, ["provider-turn:codex:#{native}", "tokenUsage"]),
          into: %{},
          do:
            {index,
             case kept do
               %{"usedTokens" => used, "updatedAt" => at} when is_binary(at) -> used
               _ -> {:unstamped, kept}
             end}

    {[goal_run], wakes} = Enum.split_with(runs, &(&1["id"] == Process.get(:goal_run)))

    %{
      runs: length(runs),
      wakes: Enum.map(wakes, & &1["status"]),
      steers: steers(),
      run: goal_run["status"],
      goal: get_in(thread, ["goal", "status"]),
      turns: map_size(turns),
      late: late_stopped(),
      usage: usage,
      meter: get_in(thread, ["contextUsage", "usedTokens"])
    }
  end

  # The turn/steers Codex was sent.
  defp steers, do: Enum.count(trace(), &match?(%{"in" => %{"method" => "turn/steer"}}, &1))

  defp trace do
    Process.get(:trace)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  # Whether the late turn, if there was one, was stopped: the fake logs every
  # message it reads before it answers, so a stop the runtime sent is there.
  defp late_stopped do
    case Process.get(:late) do
      nil ->
        nil

      late ->
        Enum.any?(
          trace(),
          &match?(
            %{"in" => %{"method" => "turn/interrupt", "params" => %{"turnId" => ^late}}},
            &1
          )
        )
    end
  end

  # Wakes on the stream's own commits; what it waited for never happening is
  # the failure the postcondition then shows, so it returns rather than raises.
  defp await_until(fun, _what, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, nil, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
end
