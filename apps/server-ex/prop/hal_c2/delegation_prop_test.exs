defmodule HalC2.DelegationPropTest do
  @moduledoc """
  A state machine over one delegated task: how its child thread's runs start, queue,
  end (with an answer or without a word) and are rolled back, the background commands
  and provider subagents a run leaves running and their end, how each end is reported
  to the caller (at once, late, never, or again, and retried when a thread it reads
  fails or the stream registry restarts under it), the checks for a quiet child
  (Grok's background work ending, a delegated Codex child's subagent ending, the
  periodic check), and the MC restarting (`Delegation.reconcile/2` at boot), also
  when the restart interrupts the child's working run and nothing continues it
  (`Recovery`), or ends the background command the child's finished turn waited on, or
  asks the child to continue and that continuation is later sent (also while a check
  reads the child) or given up on.

  The child's runs are written to its stream as the turn writer leaves them, with no
  provider behind them; the caller has a turn running, so the result message a report
  delivers waits in its queue and starts nothing. After each command the test reads the
  task back and checks what the caller is promised:

  - the task, its node and its turn item agree on how it ended;
  - once settled the task never changes, and its result reaches the caller at most once;
  - it is never settled while its child has a run active or queued, a background
    command or provider subagent of a run not rolled back still running
    (hal-c2/hal-c2#508), or a restart's
    continuation still to be sent (upstream #15323); a monitor left running unmarked
    never holds it (upstream #27468);
  - it ended as and when the last of the child's runs not rolled back that started did,
    whatever was queued behind it and cancelled since (hal-c2#3844), never when a report
    got through or the MC started, with the child's last answer in such a run, after
    the failure when it failed (upstream #34915); a run
    that ended to wait on background work a restart ended was interrupted (upstream
    #19291);
  - a report, a check for a quiet child, or a restart settles it once the child is
    quiet, and a background command ending on a provider that wakes itself does not; a
    provider subagent left running at the child's last run settles it once it ends
    and the child is checked (hal-c2#2988);
  - the caller of a task whose child a restart cut short, with nothing continuing it, is
    sent its result (hal-c2#3649), whether the MC crashed or stopped cleanly first,
    whatever the caller was doing, however the turn that left the work had ended
    (hal-c2#3909), and though a sibling's result waits in the queue the
    restart holds, or the MC stopped again before its boot was done; one whose child had
    ended before is not, nor for a sibling that had;
  - a caller that is moving to another machine takes no result: the task ends with its
    delivery pending, and the caller is sent it once the move is called off, or at the
    next boot when the MC stops as the move ends (hal-c2#3759);
  - a result whose turn did not start, the caller's provider being turned off, is pending
    again, and the caller is sent it once the provider is on, though no turn of its own
    ends (hal-c2#3759);
  - a caller hears once that its child is left with only a held queue; one that takes no
    message then hears it once it does, if the queue is still held (hal-c2#3759);
  - a restart settles a task whose child had ended with its report lost, also when the
    caller's turn was rolled back since (hal-c2#3760);
  - a delivery that says the caller has the result is true: a message names the task, or
    a read or a wait returned its end;
  - a delegation without a task prompt is refused, whatever the task is doing, and
    starts nothing;
  - a child whose worktree is still being prepared is working, and a task whose child
    fails or is cancelled while preparing settles as that, with why, though no turn
    ever ran in it;
  - a task whose child's run its provider has yet to start reads `starting`, and
    `running` once the provider starts it or while its worktree is prepared
    (upstream #24475); nothing settles it in between but a start lost before its
    provider got it, which fails the run and settles the task failed at once;
  - a task that ended failed has stopped its child's provider (hal-c2/hal-c2#896);
  - a task that ended with its delivery still pending waits on a wake already with
    the caller for its run, never stranded with none in flight, and every wake
    names each of its tasks once, with the worst of their endings as its outcome;
  - cancelling a task that has not ended cancels it, disposes of its delivery and
    leaves the child nothing queued, whatever the child was doing (also nothing at
    all); cancelling one that ended is refused and changes nothing;
  - a check for a quiet child that comes at any step of a cancel does not undo it: the
    task ends cancelled and wakes no one, also for a child whose resume at a usage
    limit's reset the cancel just gave up. Only a check that comes before the cancel has
    begun ends the task as its child did, and the cancel is then refused;
  - the child's provider session ending with background work running, and no run to
    follow, settles the task at once (hal-c2#3831), as interrupted when the child's last
    turn had ended to wait on that work;
  - a result promised to a wait whose answer the caller's agent never gets, its turn
    steered or the tool call cancelled before or as the wait replies, is sent to the
    caller, once (hal-c2#3174);
  - the user stopping a child that never started a run cancels its task, which wakes
    no one;
  - the user stopping a child whose runs have all ended (the Agents panel's Stop, naming
    its last ended run) ends its task as that run did, whatever provider subagent still
    reads as running and nothing will report ended (upstream #32307): the task leaves
    the caller's running list, and its result reaches the caller at most once; a
    background command still running keeps it open, as it would without the Stop;
  - the user stopping the caller marks its task as being stopped before it is cancelled;
    a restart that comes between the two finishes the cancel, whether or not the child
    had finished, and does not continue the child (upstream #27222); a task that ended
    keeps no mark, so no later boot finishes that Stop again;
  - the caller's agent reading the task (`task_status`, by its id, its bare id or its
    subagent's thread, hal-c2#2612) changes nothing of it but,
    once it ended, acknowledges its delivery, so it wakes no one after
    (hal-c2#514); its work state says `interrupted` for a task that ended so, whose
    summary is not an answer (hal-c2#619), and `result_available` for any other end;
  - an interrupt of the caller's run that is not the user's Stop (an agent's
    `hal_c2_thread_interrupt`, a scheduled prompt's clean-up) leaves the task, the
    delivery of its result and its child as they were (hal-c2#3173);
  - the child carries a pull request from the start, and a settled task's result
    names it for the caller to watch (upstream #19801), also when a handover
    (`hand_over_pull_requests/1`, as `HalC2.PullRequests.Wakes` calls it on PR news
    for a quiet child) tombstoned the child's link and gave the caller its copy
    before the task settled;
  - a wake the MC queued for the child that a stop held for the user (a pull
    request's news, say) is not work the task owes: a report or check settles it from
    the run before, and once resumed the wake is a run like any other
    (upstream #17028, hal-c2#1757);
  - the periodic check meets a child that owes a background command no process is
    left to run, its own having gone, and ends the command: the task settles as
    interrupted rather than waiting on it forever (hal-c2#525);
  - an open task says where its child works (`checkout`) as that changes, and an ended
    one what it ended with;
  - a child stopped by a usage limit that resumes at its reset, as the settings or the
    user have it, is not done: its task stays open, reads `waiting_for_usage_limit` and
    until when, and ends as the resumed run does. One nothing resumes ends its task with
    the limit: at once with the setting off, once the user calls the resume off, or on
    a Stop (hal-c2#3188).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Delegation
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @parent "parent"
  @child "child"
  @task "node:subagent:task"
  @ended ~w(completed failed interrupted cancelled)
  # Turn items a task owes while they run: a background command, a provider's subagent.
  @owed_types ~w(command_execution subagent)
  # The tool call a wait answers, and how its answer is lost (`finish_wait_lost/3`).
  @call "call-1"
  @losses [:steer, :cancel_first, :cancel, :cancel_answered]
  @reset "2099-01-01T07:00:00.000Z"
  # `HalC2.Streams`'s default restart budget: three in five seconds.
  @max_crashes 3

  property "a delegated task settles once, as and when its child's work ended",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      settles_once(cmds, [])
    end
  end

  # From where the child's turn ended with a command still running, which few runs of the
  # property above come to: its session may end there (hal-c2#3831).
  @left_running [
    {:call, __MODULE__, :start, ["run-1"]},
    {:call, __MODULE__, :background, ["bg-1", "run-1"]},
    {:call, __MODULE__, :finish, ["run-1", "completed", :at_once, true, nil]}
  ]

  property "so does one whose child's turn left a command running",
    numtests: HalC2.Prop.numtests(50),
    max_size: 20 do
    forall cmds <- commands(__MODULE__, after_calls(@left_running)) do
      settles_once(cmds, @left_running)
    end
  end

  defp after_calls(calls), do: Enum.reduce(calls, initial_state(), &next_state(&2, nil, &1))

  # Runs `cmds` once the calls `before` have been made.
  defp settles_once(cmds, before) do
    trap_exit do
      HalC2.Prop.explain(
        fn ->
          home = HalC2.Prop.scratch_home("delegation")

          HalC2.Prop.start_services([
            {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
            HalC2.Streams,
            {Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
            HalC2.Settings,
            HalC2.Shell,
            HalC2.Orchestration.TurnWatch,
            HalC2.Orchestration.OwedResults
          ])

          setup()
          for {:call, module, call, args} <- before, do: apply(module, call, args)
          {history, state, result} = run_commands(__MODULE__, cmds)
          Application.delete_env(:hal_c2, :delegation_hook)
          HalC2.Prop.stop_services()

          (result == :ok)
          |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
          |> aggregate(command_names(cmds))
        end,
        fn -> %{cmds: cmds} end
      )
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: the child's runs in ordinal order, %{id, status, ended_as}, `ended_as` how
  # the run ended before any rollback, and `limited` on one a usage limit with a reset
  # ended; a wake held for the user is `held` until it is
  # resumed (`running`) or `discarded`; held: runs whose end is yet to be reported;
  # commands: background work, commands and provider subagents alike, %{id, run, open};
  # monitors: monitors left running
  # unmarked, which never owe; continuing: the run a restart interrupted and asked
  # the child to continue, while that continuation is unsent; crashes: the stream
  # registry crashes reports have injected; sibling: whether another task of the caller's
  # run has ended, `:told` with its result on its way to the caller or `:lost` with its
  # report; moving: whether the caller is moving to another machine; off: whether its
  # provider is turned off; auto: whether the settings resume a limited thread at its
  # reset. A message someone wrote the child that a stop holds is `held_said`, as `held`
  # but work the task owes.
  def initial_state,
    do: %{
      runs: [],
      held: [],
      commands: [],
      monitors: [],
      continuing: nil,
      crashes: 0,
      sibling: nil,
      moving: false,
      off: false,
      auto: false
    }

  def command(state) do
    running = for %{status: "running"} = run <- state.runs, do: run.id
    preparing = for %{status: "preparing"} = run <- state.runs, do: run.id
    starting = for %{status: "starting"} = run <- state.runs, do: run.id
    queued = for %{status: "queued"} = run <- state.runs, do: run.id
    ended = for %{status: s} = run <- state.runs, s in @ended, do: run.id
    reported = for %{ended_as: s} = run <- state.runs, s != nil, do: [run.id, s]
    held = held_runs(state)
    unreported = for [id, _] = args <- reported, id in state.held, do: args
    open = for %{open: true} = command <- state.commands, do: command.id
    # Mostly while the child works, so that the task ends with its caller moving.
    move_weight = if working?(state) and not state.moving, do: 5, else: 1
    # Mostly while the child waits for its usage limit to reset, which a check meets quiet
    # but for the resume.
    checked_weight = if limited_run(state) != nil and state.auto, do: 6, else: 1
    # Mostly while a turn that ended left work running, which a restart then cuts short.
    unresumed_weight = if open != [], do: 12, else: 1

    frequency(
      [
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :delegate_blank, [blank_task()]}},
        {1, {:call, __MODULE__, :check, []}},
        {1, {:call, __MODULE__, :sweep, []}},
        {2, {:call, __MODULE__, :hand_over, []}},
        {1, {:call, __MODULE__, :cancel, []}},
        {checked_weight, {:call, __MODULE__, :cancel_checked, [integer(1, 8)]}},
        {1, {:call, __MODULE__, :interrupt_caller, []}},
        {1, {:call, __MODULE__, :read_status, [task_ref()]}},
        {1, {:call, __MODULE__, :restart_stopped, []}},
        {1, {:call, __MODULE__, :stop_caller, []}},
        {move_weight, {:call, __MODULE__, :move, [not state.moving]}},
        {if(state.off, do: 3, else: 1), {:call, __MODULE__, :provider, [state.off]}},
        {2, {:call, __MODULE__, :settings, [not state.auto]}},
        {2, {:call, __MODULE__, :child_works_in, [oneof([nil, "/w/a", "/w/b"]), oneof(~w(a b))]}}
      ] ++
        case limited_run(state) do
          nil -> []
          id -> [{3, {:call, __MODULE__, :choose_resume, [id, bool()]}}]
        end ++
        if(state.off, do: [{4, {:call, __MODULE__, :wake_refused, []}}], else: []) ++
        if(state.moving and preparing == [],
          do: [{2, {:call, __MODULE__, :restart_moved_off, []}}],
          else: []
        ) ++
        if(holdable?(state),
          do: [{4, {:call, __MODULE__, :hold_message, [next(state)]}}],
          else: []
        ) ++
        if(state.runs == [], do: [{1, {:call, __MODULE__, :stop_child, []}}], else: []) ++
        case stopped_run(state) do
          nil -> []
          id -> [{2, {:call, __MODULE__, :stop_finished, [id]}}]
        end ++
        case held do
          [] ->
            if working?(state),
              do: [],
              else: [
                {if(limited_run(state) != nil and state.auto, do: 6, else: 2),
                 {:call, __MODULE__, :hold_wake, [next(state)]}}
              ]

          [id | _] ->
            if working?(state),
              do: [],
              else: [
                {2, {:call, __MODULE__, :resume_held, [id]}},
                {1, {:call, __MODULE__, :discard_held, [id]}}
              ]
        end ++
        if(state.sibling,
          do: [],
          else: [{3, {:call, __MODULE__, :sibling_ends, [oneof([:told, :lost])]}}]
        ) ++
        if(waitable?(state),
          do: [
            {2, {:call, __MODULE__, :finish_waited, [hd(running), oneof(@ended)]}},
            {2,
             {:call, __MODULE__, :finish_wait_lost, [hd(running), oneof(@ended), oneof(@losses)]}}
          ],
          else: []
        ) ++
        if(session_ends?(state),
          do: [{8, {:call, __MODULE__, :session_ends, []}}],
          else: []
        ) ++
        if(running == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :restart_unresumed, stop()}},
            {1, {:call, __MODULE__, :restart_continued, [hd(running)]}}
          ]
        ) ++
        if(ended != [] and not working?(state),
          do: [{unresumed_weight, {:call, __MODULE__, :restart_unresumed, stop()}}],
          else: []
        ) ++
        if(waiting?(state),
          do: [{3, {:call, __MODULE__, :restart_waiting, stop()}}],
          else: []
        ) ++
        if(state.continuing == nil,
          do: [],
          else: [
            {3, {:call, __MODULE__, :send_continuation, [state.continuing, next(state)]}},
            {2,
             {:call, __MODULE__, :check_while_sent,
              [state.continuing, next(state), oneof([:continuations, :continued])]}},
            {1, {:call, __MODULE__, :abandon_continuation, [state.continuing]}}
          ]
        ) ++
        if(working?(state) or held != [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :start, [next(state)]}},
            {1, {:call, __MODULE__, :start_preparing, [next(state)]}},
            {1, {:call, __MODULE__, :start_starting, [next(state)]}}
          ]
        ) ++
        if(starting == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :provider_starts, [hd(starting)]}},
            {1, {:call, __MODULE__, :start_lost, [hd(starting)]}}
          ]
        ) ++
        if(preparing == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :prepare_end, [hd(preparing), oneof(~w(failed cancelled))]}}
          ]
        ) ++
        if(running != [] and queued == [],
          do: [{2, {:call, __MODULE__, :queue, [next(state)]}}],
          else: []
        ) ++
        if(queued == [], do: [], else: [{4, {:call, __MODULE__, :cancel_queued, [hd(queued)]}}]) ++
        if(running == [],
          do: [],
          else: [
            {5,
             let(
               {status, failure} <- run_end(state.auto),
               do:
                 {:call, __MODULE__, :finish,
                  [
                    hd(running),
                    status,
                    frequency([{3, :at_once}, {2, :late}, {1, :lost}]),
                    frequency([{3, true}, {1, false}]),
                    failure
                  ]}
             )},
            {3,
             {:call, __MODULE__, :background, ["bg-#{length(state.commands) + 1}", hd(running)]}},
            {2,
             {:call, __MODULE__, :subagent, ["bg-#{length(state.commands) + 1}", hd(running)]}},
            {2, {:call, __MODULE__, :monitor, ["mon-#{length(state.monitors) + 1}", hd(running)]}}
          ]
        ) ++
        if(open == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :end_background, [oneof(open), oneof([:wakes, :quiet])]}}
          ]
        ) ++
        if(unreported == [],
          do: [],
          else: [
            {3,
             let(
               [id, s] <- oneof(unreported),
               do: {:call, __MODULE__, :report, [id, s, busy(state)]}
             )}
          ]
        ) ++
        if(reported == [],
          do: [],
          else: [
            {1,
             let(
               [id, s] <- oneof(reported),
               do: {:call, __MODULE__, :report, [id, s, busy(state)]}
             )}
          ]
        ) ++
        if(ended == [], do: [], else: [{2, {:call, __MODULE__, :roll_back, [oneof(ended)]}}])
    )
  end

  # How the caller's agent names the task: the id `delegate_task` returned, that id
  # without its prefix, or its subagent's thread, as a compacted context keeps it
  # (hal-c2#2612).
  defp task_ref, do: oneof([@task, String.replace_prefix(@task, "node:subagent:", ""), @child])

  # What an agent that mislabels or forgets the prompt sends as `delegate_task`'s input.
  defp blank_task do
    oneof([
      %{"prompt" => "Write the migration"},
      %{"title" => "Migration"},
      %{"task" => ""},
      %{"task" => " \n "},
      %{"task" => nil},
      %{"task" => 7}
    ])
  end

  # The thread whose check fails once in a report, before or after the task settles,
  # alone or with the stream registry restarting under it. `HalC2.Streams` gives up
  # past `@max_crashes` restarts in five seconds, taking the case's services with it,
  # so a case crashes the registry at most that often.
  defp busy(state) do
    frequency(
      [{3, nil}, {1, @child}, {1, @parent}] ++
        if(state.crashes < @max_crashes,
          do: [{1, {:registry, oneof([@child, @parent])}}],
          else: []
        )
    )
  end

  defp next(state), do: "run-#{length(state.runs) + 1}"

  # How the MC stops, what the caller's turn is doing then (`:rolled_back` leaves nothing
  # of the task in the caller's row), and whether the caller waited on the task. The MC
  # may stop again (the second how) once its boot settled what it found, before it acts
  # on it.
  defp stop do
    [
      oneof([[:crash], [:clean], [:crash, :crash], [:crash, :clean], [:clean, :crash]]),
      oneof([:working, :over, :rolled_back]),
      oneof(["always", "settled_only"])
    ]
  end

  # The child's one run works and owes nothing, so its end settles the task and answers
  # a wait on it.
  defp waitable?(state) do
    state.continuing == nil and not Enum.any?(state.commands, & &1.open) and
      match?([%{status: "running"}], Enum.filter(state.runs, &(&1.status in ~w(running queued))))
  end

  # The child's turn ended (completed) with a background command of it still running.
  defp waiting?(state) do
    latest = latest_run(state)

    not working?(state) and latest != nil and latest.status == "completed" and
      Enum.any?(state.commands, &(&1.open and &1.run == latest.id))
  end

  # The child is between turns, with background work left running.
  defp session_ends?(state),
    do: not working?(state) and held_runs(state) == [] and Enum.any?(state.commands, & &1.open)

  # The last run, but for those that never started: held for the user, or cancelled in the
  # queue or while their worktree was prepared.
  defp latest_run(state) do
    state.runs
    |> Enum.reject(
      &(&1.status in ~w(held held_said discarded) or
          (&1.status == "cancelled" and &1.ended_as == nil))
    )
    |> List.last()
  end

  defp held_runs(state),
    do: for(%{status: s, id: id} <- state.runs, s in ~w(held held_said), do: id)

  # The child's last turn ended and nothing of it works on, so a message held behind it is
  # all it is left with.
  defp holdable?(state) do
    not working?(state) and held_runs(state) == [] and
      Enum.any?(state.runs, &(&1.status in @ended)) and not Enum.any?(state.commands, & &1.open)
  end

  defp said_held?(state), do: Enum.any?(state.runs, &(&1.status == "held_said"))

  # The run the Agents panel's Stop names on a child with no run left working: its last
  # one that ran and ended (a queued run cancelled never ran). Nil while a run works,
  # queues or waits on a continuation, or before any ended.
  defp stopped_run(state) do
    ended = for %{status: s, id: id} <- state.runs, s in @ended, s != "cancelled", do: id
    if working?(state) or said_held?(state) or ended == [], do: nil, else: List.last(ended)
  end

  # The child's latest run, when a usage limit with a reset ended it and nothing works.
  defp limited_run(state) do
    latest = latest_run(state)

    if not working?(state) and match?(%{limited: true, status: "failed"}, latest), do: latest.id
  end

  defp working?(state),
    do:
      state.continuing != nil or
        Enum.any?(state.runs, &(&1.status in ~w(preparing starting running queued)))

  # While a run waits on its provider to start it, the model reads the task, checks it
  # and lets the provider start: a restart or a cancel in that window is the
  # preparing run's, which the model already has.
  @while_starting [
    :provider_starts,
    :start_lost,
    :read_status,
    :check,
    :sweep,
    :hand_over,
    :interrupt_caller,
    :delegate_blank
  ]

  # How a run ends, and what its error item says. A usage limit that names its reset is
  # what a child waits out, mostly while the settings resume it.
  defp run_end(auto) do
    frequency([
      {6, {"completed", nil}},
      {2, {oneof(@ended), oneof([nil, "provider", "limit", "limit_reset"])}},
      {if(auto, do: 6, else: 1), {"failed", "limit_reset"}}
    ])
  end

  def precondition(state, {:call, _, call, _} = command),
    do:
      (call in @while_starting or not Enum.any?(state.runs, &(&1.status == "starting"))) and
        admissible?(state, command)

  # A move waits for the caller's turn to end, so its agent neither reads nor waits then.
  defp admissible?(%{moving: true}, {:call, _, call, _})
       when call in [:read_status, :finish_waited, :finish_wait_lost],
       do: false

  defp admissible?(state, {:call, _, call, [id]}) when call in [:provider_starts, :start_lost],
    do: Enum.any?(state.runs, &(&1.id == id and &1.status == "starting"))

  defp admissible?(state, {:call, _, call, _})
       when call in [:start, :start_preparing, :start_starting, :hold_wake],
       do: not working?(state) and held_runs(state) == []

  defp admissible?(state, {:call, _, call, [id]}) when call in [:resume_held, :discard_held],
    do: not working?(state) and id in held_runs(state)

  defp admissible?(state, {:call, _, :restart_waiting, _}), do: waiting?(state)

  defp admissible?(state, {:call, _, :sibling_ends, _}), do: state.sibling == nil
  defp admissible?(state, {:call, _, :move, [moving]}), do: moving != state.moving

  # What boot does to a worktree still being prepared is not modelled.
  defp admissible?(state, {:call, _, :restart_moved_off, []}),
    do: state.moving and not Enum.any?(state.runs, &(&1.status == "preparing"))

  defp admissible?(state, {:call, _, :provider, [on]}), do: on == state.off
  defp admissible?(state, {:call, _, :wake_refused, []}), do: state.off
  defp admissible?(state, {:call, _, :hold_message, [_]}), do: holdable?(state)

  defp admissible?(state, {:call, _, :session_ends, []}), do: session_ends?(state)

  defp admissible?(state, {:call, _, call, [id | _]})
       when call in [:finish_waited, :finish_wait_lost],
       do: waitable?(state) and Enum.any?(state.runs, &(&1.id == id and &1.status == "running"))

  defp admissible?(state, {:call, _, :queue, _}),
    do: Enum.any?(state.runs, &(&1.status == "running"))

  defp admissible?(state, {:call, _, call, [id, run]}) when call in [:background, :subagent],
    do:
      Enum.any?(state.runs, &(&1.id == run and &1.status == "running")) and
        not Enum.any?(state.commands, &(&1.id == id))

  defp admissible?(state, {:call, _, :monitor, [id, run]}),
    do:
      Enum.any?(state.runs, &(&1.id == run and &1.status == "running")) and
        id not in state.monitors

  defp admissible?(state, {:call, _, :restart_continued, [id]}),
    do:
      state.continuing == nil and Enum.any?(state.runs, &(&1.id == id and &1.status == "running"))

  defp admissible?(state, {:call, _, call, [id | _]})
       when call in [:send_continuation, :check_while_sent, :abandon_continuation],
       do: state.continuing == id

  defp admissible?(state, {:call, _, :end_background, [id, _]}),
    do: Enum.any?(state.commands, &(&1.id == id and &1.open))

  defp admissible?(state, {:call, _, call, [id | _]})
       when call in [:cancel_queued, :finish, :roll_back, :report, :prepare_end] do
    case Enum.find(state.runs, &(&1.id == id)) do
      nil -> false
      run -> allowed?(call, run, state)
    end
  end

  defp admissible?(state, {:call, _, :stop_child, []}), do: state.runs == []

  defp admissible?(state, {:call, _, :stop_finished, [id]}), do: stopped_run(state) == id
  defp admissible?(state, {:call, _, :choose_resume, [id, _]}), do: limited_run(state) == id
  defp admissible?(state, {:call, _, :settings, [auto]}), do: auto != state.auto

  # Whether boot discards the wake held behind a limited run is not modelled: only the
  # cancel of a waiting task does.
  defp admissible?(state, {:call, _, :restart_stopped, []}),
    do:
      not Enum.any?(state.runs, &(&1.status == "preparing")) and
        (limited_run(state) == nil or held_runs(state) == [])

  defp admissible?(state, {:call, _, :stop_caller, []}),
    do: not Enum.any?(state.runs, &(&1.status == "preparing"))

  defp admissible?(_state, _call), do: true

  defp allowed?(:cancel_queued, run, _), do: run.status == "queued"
  defp allowed?(:finish, run, _), do: run.status == "running"
  defp allowed?(:prepare_end, run, _), do: run.status == "preparing"
  defp allowed?(:roll_back, run, _), do: run.status in @ended
  defp allowed?(:report, run, _), do: run.ended_as != nil

  def next_state(state, _result, {:call, _, :start, [id]}),
    do: %{state | runs: state.runs ++ [%{id: id, status: "running", ended_as: nil}]}

  def next_state(state, _result, {:call, _, :start_starting, [id]}),
    do: %{state | runs: state.runs ++ [%{id: id, status: "starting", ended_as: nil}]}

  def next_state(state, _result, {:call, _, :provider_starts, [id]}),
    do: update(state, id, &%{&1 | status: "running"})

  def next_state(state, _result, {:call, _, :start_lost, [id]}),
    do: update(state, id, &%{&1 | status: "failed", ended_as: "failed"})

  def next_state(state, _result, {:call, _, :start_preparing, [id]}),
    do: %{state | runs: state.runs ++ [%{id: id, status: "preparing", ended_as: nil}]}

  # Never reported again: its end is how the preparation ended, not a turn's answer.
  def next_state(state, _result, {:call, _, :prepare_end, [id, status]}),
    do: update(state, id, &%{&1 | status: status})

  def next_state(state, _result, {:call, _, :hold_wake, [id]}),
    do: %{state | runs: state.runs ++ [%{id: id, status: "held", ended_as: nil}]}

  def next_state(state, _result, {:call, _, :hold_message, [id]}),
    do: %{state | runs: state.runs ++ [%{id: id, status: "held_said", ended_as: nil}]}

  def next_state(state, _result, {:call, _, :resume_held, [id]}),
    do: update(state, id, &%{&1 | status: "running"})

  def next_state(state, _result, {:call, _, :discard_held, [id]}),
    do: update(state, id, &%{&1 | status: "discarded"})

  def next_state(state, _result, {:call, _, :queue, [id]}),
    do: %{state | runs: state.runs ++ [%{id: id, status: "queued", ended_as: nil}]}

  def next_state(state, _result, {:call, _, :cancel_queued, [id]}),
    do: update(state, id, &%{&1 | status: "cancelled"})

  def next_state(state, _result, {:call, _, :finish, [id, status, how, _said, failure]}) do
    limited = status == "failed" and failure == "limit_reset"
    ended = %{status: status, ended_as: status, limited: limited}
    state = update(state, id, &Map.merge(&1, ended))
    if how == :late, do: %{state | held: [id | state.held]}, else: state
  end

  def next_state(state, _result, {:call, _, call, [id, status | _]})
      when call in [:finish_waited, :finish_wait_lost],
      do: update(state, id, &%{&1 | status: status, ended_as: status})

  def next_state(state, _result, {:call, _, :session_ends, []}),
    do: %{state | commands: Enum.map(state.commands, &%{&1 | open: false})}

  def next_state(state, _result, {:call, _, :sibling_ends, [how]}), do: %{state | sibling: how}
  def next_state(state, _result, {:call, _, :move, [moving]}), do: %{state | moving: moving}
  def next_state(state, _result, {:call, _, :settings, [auto]}), do: %{state | auto: auto}
  def next_state(state, _result, {:call, _, :choose_resume, _}), do: state
  def next_state(state, _result, {:call, _, :provider, [on]}), do: %{state | off: not on}
  def next_state(state, _result, {:call, _, :wake_refused, []}), do: state

  def next_state(state, _result, {:call, _, :report, [id, _, busy]}) do
    crashes = if match?({:registry, _}, busy), do: state.crashes + 1, else: state.crashes
    %{state | held: List.delete(state.held, id), crashes: crashes}
  end

  def next_state(state, _result, {:call, _, :roll_back, [id]}),
    do: update(state, id, &%{&1 | status: "rolled_back"})

  def next_state(state, _result, {:call, _, call, [id, run]})
      when call in [:background, :subagent],
      do: %{state | commands: state.commands ++ [%{id: id, run: run, open: true}]}

  def next_state(state, _result, {:call, _, :monitor, [id, _run]}),
    do: %{state | monitors: state.monitors ++ [id]}

  def next_state(state, _result, {:call, _, :end_background, [id, _]}),
    do: %{
      state
      | commands: Enum.map(state.commands, &if(&1.id == id, do: %{&1 | open: false}, else: &1))
    }

  def next_state(state, _result, {:call, _, :restart, []}), do: state

  def next_state(state, _result, {:call, _, :check, []}), do: state
  def next_state(state, _result, {:call, _, :child_works_in, _}), do: state

  # The check looks at each of the caller's open tasks.
  def next_state(%{sibling: :lost} = state, _result, {:call, _, :sweep, []}),
    do: %{state | sibling: :told}

  def next_state(state, _result, {:call, _, :sweep, []}), do: state

  def next_state(state, _result, {:call, _, :hand_over, []}), do: state

  # The cancel cancels what the child queued and interrupts its active turn, ending an
  # undriven run as interrupted along with the open commands it left (hal-c2#2108). A
  # run still preparing its workspace ends interrupted before its agent starts, and like
  # a preparation's own end is never reported. A cancel refused (the task had ended) cancels nothing; the model takes the queue and
  # active run as ended all the same, which no check reads once the task has settled.
  def next_state(state, _result, {:call, _, :cancel, []}) do
    interrupted = MapSet.new(for %{status: "running", id: id} <- state.runs, do: id)

    runs =
      for run <- state.runs do
        case run.status do
          "running" -> %{run | status: "interrupted", ended_as: "interrupted"}
          "preparing" -> %{run | status: "interrupted"}
          "queued" -> %{run | status: "cancelled"}
          held when held in ["held", "held_said"] -> %{run | status: "discarded"}
          _ -> run
        end
      end

    commands =
      for command <- state.commands do
        if command.run in interrupted, do: %{command | open: false}, else: command
      end

    %{state | runs: runs, commands: commands}
  end

  def next_state(state, _result, {:call, _, :stop_child, []}), do: state

  # Nothing of the child works, so the Stop interrupts nothing; what still reads as
  # running stays so.
  def next_state(state, _result, {:call, _, :stop_finished, [_id]}), do: state

  def next_state(state, _result, {:call, _, :restart_stopped, []}) do
    state
    |> next_state(nil, {:call, __MODULE__, :cancel, []})
    |> next_state(nil, {:call, __MODULE__, :restart_unresumed, []})
  end

  def next_state(state, _result, {:call, _, call, _})
      when call in [:stop_caller, :cancel_checked],
      do: next_state(state, nil, {:call, __MODULE__, :cancel, []})

  def next_state(state, _result, {:call, _, :interrupt_caller, []}), do: state

  def next_state(state, _result, {:call, _, :read_status, [_ref]}), do: state

  def next_state(state, _result, {:call, _, :delegate_blank, _}), do: state

  def next_state(state, _result, {:call, _, :restart_unresumed, _}) do
    runs =
      for run <- state.runs do
        if run.status == "running",
          do: %{run | status: "interrupted", ended_as: "interrupted"},
          else: run
      end

    %{state | runs: runs, commands: Enum.map(state.commands, &%{&1 | open: false})}
  end

  def next_state(state, _result, {:call, _, :restart_moved_off, []}),
    do: next_state(%{state | moving: false}, nil, {:call, __MODULE__, :restart_unresumed, []})

  def next_state(state, _result, {:call, _, :restart_waiting, _}),
    do: next_state(state, nil, {:call, __MODULE__, :restart_unresumed, []})

  def next_state(state, _result, {:call, _, :restart_continued, [id]}) do
    state = next_state(state, nil, {:call, __MODULE__, :restart_unresumed, []})
    %{state | continuing: id}
  end

  def next_state(state, _result, {:call, _, :send_continuation, [_, id]}),
    do: %{
      state
      | continuing: nil,
        runs: state.runs ++ [%{id: id, status: "running", ended_as: nil}]
    }

  def next_state(state, _result, {:call, _, :check_while_sent, [interrupted, id, _]}),
    do: next_state(state, nil, {:call, __MODULE__, :send_continuation, [interrupted, id]})

  def next_state(state, _result, {:call, _, :abandon_continuation, _}),
    do: %{state | continuing: nil}

  defp update(state, id, fun),
    do: %{state | runs: Enum.map(state.runs, &if(&1.id == id, do: fun.(&1), else: &1))}

  @restarts [
    :restart,
    :restart_unresumed,
    :restart_waiting,
    :restart_continued,
    :restart_moved_off,
    :restart_stopped
  ]

  # A sibling whose report was lost is settled by a restart without a word to the caller.
  def postcondition(%{sibling: :lost} = state, {:call, _, call, _} = command, result)
      when call in @restarts,
      do: sibling_untold?() and postcondition(%{state | sibling: :told}, command, result)

  # A cancel ends the task at once, child working or not, and no result wakes the
  # caller; nothing the child queued is left to start and an undriven run is recorded as
  # interrupted (hal-c2#2108). One that ended stays as it was.
  def postcondition(_state, {:call, _, call, []}, {before, task, child})
      when call in [:cancel, :stop_child] do
    agree?(task) and unmarked?(task) and delivered_once?() and has_result?(task) and
      pending_has_wake?() and
      wakes_agree?() and
      failed_stops?(task, child) and
      if settled?(before),
        do: before == task,
        else:
          task["subagent"]["status"] == "cancelled" and
            task["subagent"]["completionDelivery"]["state"] == "disposed" and
            not Enum.any?(runs(child), &(&1["status"] in ~w(queued starting running waiting)))
  end

  # The Stop ends a task that had not ended as the child's last run did, though a
  # provider subagent still reads as running; a background command still running keeps
  # it open. One that ended stays as it was. Its result names the pull request only once
  # the caller holds it, which one that is moving cannot take.
  def postcondition(state, {:call, _, :stop_finished, [_id]}, {before, task, child}) do
    agree?(task) and unmarked?(task) and kept?(before, task) and
      as_ended?(before, task, child, not state.moving or holds_pull_request?()) and
      delivered_once?() and has_result?(task) and
      pending_has_wake?() and
      wakes_agree?() and failed_stops?(task, child) and
      settled?(task) == (settled?(before) or not owing?(child, ["command_execution"]))
  end

  def postcondition(state, {:call, module, call, []}, result)
      when call in [:stop_caller, :restart_stopped],
      do: postcondition(state, {:call, module, :cancel, []}, result)

  # A cancel refused found the task ended: before it, or by the check, which ends it only as
  # a check alone would have.
  def postcondition(state, {:call, module, :cancel_checked, _}, {before, task, {answer, child}}) do
    call = if answer == :refused and not settled?(before), do: :check, else: :cancel
    postcondition(state, {:call, module, call, []}, {before, task, child})
  end

  # Nothing of the task changes, its delivery included: the caller is still woken for it.
  # A cancel cascading from the interrupt would show here, or in the checks of the
  # commands after it (the task settled while its child works). With the caller's provider
  # off, what waited for its turn to end comes up now and is refused, so it is owed again.
  def postcondition(state, {:call, _, :interrupt_caller, []}, {before, task, _child}) do
    agree?(task) and unmarked?(task) and delivered_once?() and has_result?(task) and
      pending_has_wake?() and
      wakes_agree?() and
      (before == task or (state.off and owed_again?(before, task)))
  end

  # The read changes nothing but an ended task's delivery, which it acknowledges, and
  # tells how the task ended.
  def postcondition(state, {:call, _, :read_status, [_ref]}, {before, task, {read, child}}) do
    unread = fn task ->
      update_in(task, ["subagent"], &Map.drop(&1, ["completionDelivery", "updatedAt"]))
    end

    status = task["subagent"]["status"]
    delivery = get_in(task, ["subagent", "completionDelivery", "state"])
    # The task's own run is the child's first; a preparing one reads as running.
    starting = not settled?(task) and match?([%{status: "starting"} | _], state.runs)

    agree?(task) and unmarked?(task) and delivered_once?() and has_result?(task) and
      pending_has_wake?() and
      wakes_agree?() and
      unread.(before) == unread.(task) and
      read["status"] == if(starting, do: "starting", else: status) and
      if settled?(task),
        do:
          delivery in ~w(acknowledged disposed) and not Map.has_key?(read, "resumesAt") and
            read["workState"] ==
              if(status == "interrupted", do: "interrupted", else: "result_available"),
        else: before == task and read_open?(read, child, state)
  end

  # An open task says where its child works now, and nothing else of any task changes.
  def postcondition(_state, {:call, _, :child_works_in, [path, branch]}, {before, task, _}) do
    checkout = %{"worktreePath" => path, "branch" => branch}

    if settled?(before),
      do: before == task,
      else: task == put_in(before, ["subagent", "checkout"], checkout)
  end

  # The end of a move, the provider coming back or a wake that could not start changes
  # nothing of the task but what its caller is owed, which it is sent once it can take it.
  def postcondition(state, {:call, _, call, args}, {before, task, child})
      when (call == :move and args == [false]) or call in [:provider, :wake_refused] do
    agree?(task) and unmarked?(task) and delivered_once?() and has_result?(task) and
      pending_has_wake?() and wakes_agree?() and
      held_told?(call, task, child, waits?(state, child)) and
      untold(before) == untold(task)
  end

  # Every command returns the task before and after it, and the child's stream after.
  def postcondition(state, {:call, _, call, args} = command, {before, task, child}) do
    # A continuation still to be sent is work, however quiet the child's runs are.
    continuing = next_state(state, nil, command).continuing != nil
    waits = if call == :choose_resume, do: List.last(args), else: waits?(state, child)
    quiet = not continuing and quiet?(child) and not waits

    # The boot after a move's end sends what the caller refused before.
    kept? =
      if call == :restart_moved_off,
        do: not settled?(before) or untold(before) == untold(task),
        else: kept?(before, task)

    agree?(task) and unmarked?(task) and kept? and never_owing?(before, task, quiet) and
      held_told?(call, task, child, waits) and as_ended?(before, task, child) and
      delivered_once?() and has_result?(task) and
      pending_has_wake?() and
      wakes_agree?() and failed_stops?(task, child) and
      cut_short_told?(call, state, before, task, child) and
      lost_told?(call, state, before, task) and
      expected?(call, args, before, task, child, quiet)
  end

  # An open task says what it waits for: the reset, and until when, once its child's
  # resume is armed and nothing of the child works; that it is idle once nothing but the
  # user starts its child again; that it works on otherwise.
  defp read_open?(read, child, state) do
    cond do
      limited?(child) and recovery(child) == true and
          not Enum.any?(runs(child), &(&1["status"] in ~w(preparing starting running))) ->
        read["workState"] == "waiting_for_usage_limit" and read["resumesAt"] == @reset

      held_only?(child, state) ->
        read["workState"] == "idle" and not Map.has_key?(read, "resumesAt")

      true ->
        read["workState"] in ~w(preparing working waiting_for_children) and
          not Map.has_key?(read, "resumesAt")
    end
  end

  # The child is left with nothing but a queue held for the user: its turn ended, what
  # waits behind it is all held, and nothing it owes or goes on with starts it again
  # (upstream #36529). The same state the caller is told of (`held_told?/4`).
  defp held_only?(child, state) do
    queued = for run <- runs(child), run["status"] == "queued", do: run

    queued != [] and Enum.all?(queued, &held?/1) and state.continuing == nil and
      not Enum.any?(runs(child), &(&1["status"] in ~w(preparing starting running waiting))) and
      not owing?(child)
  end

  # Whether a check of the child finds it waiting for its usage limit to reset: it was to
  # be resumed before the command (`observe/1`), or nobody had said and the settings have it.
  defp waits?(state, child) do
    limited?(child) and
      case Process.get(:recovery_before) do
        {run, chosen} -> if run == latest(child)["id"], do: chosen, else: state.auto
        nil -> state.auto
      end
  end

  # The child's latest run, a rolled back one too but none that never started.
  defp latest(child), do: List.last(Enum.reject(runs(child), &never_started?/1)) || %{}

  # A usage limit that said when it resets ended the child's latest run.
  defp limited?(child) do
    run = latest(child)
    error = StreamState.get(child, "turn-item")["turn-item:error:#{run["id"]}"]
    run["status"] == "failed" and get_in(error || %{}, ["failure", "code"]) == "limit_reset"
  end

  # Whether the child's latest run is to be resumed, nil while nobody has said.
  defp recovery(child) do
    choice = StreamState.get(child, "thread")[@child]["limitRecovery"]
    if choice["runId"] == latest(child)["id"], do: choice["autoResume"]
  end

  # The task but for what its caller is owed of it.
  defp untold(task) do
    update_in(
      task,
      ["subagent"],
      &Map.drop(&1, ~w(completionDelivery heldNoticeOwed refusedWakeRunId updatedAt))
    )
  end

  # Nothing of the task changed but that its caller, told before, is owed it again: its
  # result, or the notice of the message its child was left with.
  defp owed_again?(before, task) do
    result = {delivery(before), delivery(task)} == {"delivered", "pending"} and results() == []
    notice = task["subagent"]["heldNoticeOwed"] != nil and notices() == []

    untold(before) == untold(task) and (result or delivery(before) == delivery(task)) and
      (notice or before["subagent"]["heldNoticeOwed"] == task["subagent"]["heldNoticeOwed"]) and
      (result or notice)
  end

  # A caller hears once of the message its child was left with (`hold_message/1`): at
  # once, or when it comes to take messages, while the message is held. Not while the
  # child waits for its usage limit to reset, which resumes the queue; then as the user
  # calls that resume off.
  defp held_told?(call, task, child, waits) do
    told = length(notices()) - Process.get(:notices, 0)
    new = length(notices()) - Process.get(:notices_before, 0)

    left? =
      Enum.any?(runs(child), &(&1["status"] == "queued" and &1["queueHeld"] == true)) and
        not quiet?(child) and not owing?(child) and not waits

    due? =
      call in [
        :hold_message,
        :move,
        :provider,
        :choose_resume,
        :restart_unresumed,
        :restart_moved_off
      ] and
        Process.get(:said_held) == true and left? and not settled?(task) and not refusing?()

    told <= 1 and (not due? or told == 1) and (not waits or new == 0)
  end

  # The notices of a held queue the caller has, but those whose turn its provider being
  # off kept from starting.
  defp notices do
    parent = stream(@parent)

    for message <- StreamState.list(parent, "message"),
        String.starts_with?(message["id"], "message:delegate-held:"),
        not refused?(parent, message),
        do: message
  end

  defp refused?(parent, message) do
    run = StreamState.get(parent, "run")[message["runId"]] || %{}
    run["status"] == "failed" and to_string(run["failure"]) =~ "is turned off on this MC"
  end

  # The caller takes no message now.
  defp refusing? do
    StreamState.get(stream(@parent), "thread")[@parent]["moving"] != nil or
      HalC2.Settings.provider_off("project-1", "codex") != nil
  end

  # Whether a stop would cut the child's work short. A command a rollback abandoned, its own
  # run's or the latest one's (`owing?/1`), is no longer the child's work.
  defp cut_short?(state) do
    rolled_back = for %{status: "rolled_back", id: id} <- state.runs, do: id

    Enum.any?(state.runs, &(&1.status in ~w(preparing running))) or
      (not match?(%{status: "rolled_back"}, latest_run(state)) and
         Enum.any?(state.commands, &(&1.open and &1.run not in rolled_back)))
  end

  # The caller of a task whose child a restart cut short, with nothing continuing it, is
  # sent the result it still waited for (hal-c2#3649).
  # So is one whose child an earlier stop cut short, a held message having kept its task
  # open since. One whose child had ended by then, its report lost, is not.
  defp cut_short_told?(call, state, before, task, child)
       when call in [:restart_unresumed, :restart_waiting, :restart_moved_off] do
    working = cut_short?(state) or stop_cut?(child)

    cond do
      settled?(before) or not settled?(task) or delivery(before) == "disposed" -> true
      working and (state.moving or state.off) -> delivery(task) in ~w(pending delivered)
      working -> delivery(task) != "disposed" and reaches_caller?()
      true -> delivery(task) == "disposed" and results() == []
    end
  end

  defp cut_short_told?(_call, _state, _before, _task, _child), do: true

  # The caller of a task whose wait was lost on it as the child ended is sent the result
  # (hal-c2#3174), once its provider is on.
  defp lost_told?(:finish_wait_lost, state, before, task) do
    settled?(before) or not settled?(task) or delivery(before) == "disposed" or state.off or
      results() != []
  end

  defp lost_told?(_call, _state, _before, _task), do: true

  # A stop cut short the last turn of the child's that started.
  defp stop_cut?(child), do: (List.last(kept_runs(child)) || %{})["cutOffBy"] != nil

  defp delivery(task), do: get_in(task, ["subagent", "completionDelivery", "state"])

  # A restart ends every wait, so its caller has the result only by a message, whose run
  # started or will: one held with the queue starts nothing.
  defp reaches_caller? do
    runs = StreamState.get(stream(@parent), "run")

    Enum.any?(results(), fn message ->
      match?(%{}, runs[message["runId"]]) and runs[message["runId"]]["queueHeld"] != true
    end)
  end

  # A delivery that says the caller has the result is true: a message names the task, or
  # a read or a wait that ended before the caller's turn did returned its end.
  defp has_result?(task) do
    case delivery(task) do
      "delivered" -> results() != []
      "acknowledged" -> Process.get(:returned) == true
      _ -> true
    end
  end

  # The restart sends nobody the result of the sibling, which had ended before it.
  defp sibling_untold? do
    parent = stream(@parent)
    sibling = StreamState.get(parent, "subagent")["sibling"]

    (not settled?(%{"subagent" => sibling}) or
       get_in(sibling, ["completionDelivery", "state"]) == "disposed") and
      not Enum.any?(StreamState.list(parent, "message"), fn message ->
        "sibling" in (get_in(message, ["delegatedCompletion", "taskIds"]) || [])
      end)
  end

  # The messages that bring the caller the task's result: not one whose turn its provider
  # being off kept from starting.
  defp results do
    parent = stream(@parent)

    for message <- StreamState.list(parent, "message"),
        @task in (get_in(message, ["delegatedCompletion", "taskIds"]) || []),
        not refused?(parent, message),
        do: message
  end

  # A task that ended failed stopped its child's provider, so nothing works on in the
  # child's checkout once the caller hears it failed (hal-c2/hal-c2#896).
  defp failed_stops?(task, child),
    do:
      task["subagent"]["status"] != "failed" or
        Enum.all?(StreamState.list(child, "provider-session"), &(&1["status"] == "stopped"))

  # A task that ended with its delivery still pending is waiting on a wake already
  # with the caller (queued or running) for the run that started it; it is never
  # stranded pending with nothing in flight, which through the caller's owed work
  # would keep the caller from ever settling. A caller that is moving, or whose provider
  # is off, takes no wake: the end of that (`move/1`, `provider/1`) sends it.
  defp pending_has_wake? do
    state = stream(@parent)
    messages = StreamState.get(state, "message")
    runs = StreamState.get(state, "run")

    refusing?() or
      Enum.all?(StreamState.list(state, "subagent"), fn task ->
        task["status"] not in @ended or
          get_in(task, ["completionDelivery", "state"]) != "pending" or
          Enum.any?(Map.values(messages), fn message ->
            get_in(message, ["delegatedCompletion", "parentRunId"]) == task["runId"] and
              (runs[message["runId"]] || %{})["status"] in ~w(queued preparing starting running waiting)
          end)
      end)
  end

  # Every wake names each of its tasks once, no task is in two wakes that ran or
  # wait, and a wake's outcome is the worst of its tasks' endings.
  defp wakes_agree? do
    state = stream(@parent)
    runs = StreamState.get(state, "run")
    tasks = StreamState.get(state, "subagent")

    wakes =
      for message <- StreamState.list(state, "message"),
          ids = get_in(message, ["delegatedCompletion", "taskIds"]),
          ids != nil,
          (runs[message["runId"]] || %{})["status"] != "cancelled",
          not refused?(state, message) do
        {message, ids}
      end

    named = Enum.flat_map(wakes, fn {_message, ids} -> ids end)

    length(named) == length(Enum.uniq(named)) and
      Enum.all?(wakes, fn {message, ids} ->
        ids == Enum.uniq(ids) and
          message["notification"]["outcome"] ==
            worst(Enum.map(ids, &(tasks[&1] || %{})["status"]))
      end)
  end

  defp worst(statuses) do
    cond do
      "failed" in statuses -> "failed"
      Enum.any?(statuses, &(&1 in ["cancelled", "interrupted"])) -> "cancelled"
      true -> "completed"
    end
  end

  defp agree?(%{"subagent" => s, "node" => n, "item" => i}),
    do: s["status"] == n["status"] and n["status"] == i["status"]

  defp kept?(before, task), do: not settled?(before) or before == task

  # Settled only once the child is quiet: nothing running, queued, or owed.
  defp never_owing?(before, task, quiet),
    do: settled?(before) or not settled?(task) or quiet

  # As the child's last run not rolled back ended, with its last answer in such a
  # run, or what a run that left no answer says for itself. The result also names
  # the pull request the child carries (setup), handed to the caller to watch,
  # whether the child still shows it or a handover already tombstoned its link
  # and left the caller its copy.
  defp as_ended?(before, task, child, named? \\ true) do
    settled?(before) or not settled?(task) or
      (task["subagent"]["status"] == ended_as(child) and
         task["subagent"]["completedAt"] == ended_at(child) and
         task["subagent"]["result"] ==
           Enum.join(
             Enum.reject(
               [
                 prepared(child) || with_last_word(failure_said(child), last_answer(child)) ||
                   last_answer(child) || no_answer(ended_as(child)),
                 if(named?,
                   do:
                     "Pull requests handed to you to watch: acme/app#7 at abc123 (checks pending)."
                 )
               ],
               &is_nil/1
             ),
             "\n\n"
           ))
  end

  defp holds_pull_request? do
    thread = StreamState.get(stream(@parent), "thread")[@parent]
    Enum.any?(thread["pullRequests"] || [], &(&1["number"] == 7))
  end

  # A failure leads, and the child's last answer before it follows (upstream #34915).
  defp with_last_word(nil, _answer), do: nil
  defp with_last_word(failure, nil), do: failure

  defp with_last_word(failure, answer),
    do: "#{failure}\n\nLast assistant message before the task failed:\n#{answer}"

  # A failed run's error item comes before its answer; a usage limit says it is one, and
  # when it resets when the provider said (hal-c2/hal-c2#2909).
  defp failure_said(child) do
    with "failed" <- ended_as(child),
         %{"id" => id} <- List.last(kept_runs(child)),
         %{"failure" => %{"code" => code}} <-
           StreamState.get(child, "turn-item")["turn-item:error:#{id}"] do
      %{
        "provider" => "Claude gave up after repeated API errors.",
        "limit" => "Usage limit reached: You've hit your weekly limit",
        "limit_reset" => "Usage limit reached: You've hit your weekly limit (resets at #{@reset})"
      }[code]
    else
      _ -> nil
    end
  end

  defp no_answer("completed"), do: "Child task completed without an assistant result."
  defp no_answer("interrupted"), do: "Child task ended with status interrupted."
  defp no_answer(_status), do: nil

  defp delivered_once? do
    results = results()
    answer = task()["subagent"]["result"] || "(no answer)"

    # The one result names its worker and carries the same answer the caller reads; one
    # shared with a sibling's names the first worker.
    length(results) <= 1 and
      Enum.all?(results, fn %{"notification" => notification, "text" => text} = message ->
        text =~ "<delegated_task_result" and text =~ answer and
          notification["detail"] =~ answer and
          (match?([_, _ | _], message["delegatedCompletion"]["taskIds"]) or
             notification["workerThreadId"] == @child)
      end)
  end

  # What checks for a quiet child settles an unsettled task once it is quiet; the rest
  # settles nothing. A background command ending on a provider that wakes itself is no
  # reason to check: its wake run, queued after, ends and reports.
  defp expected?(call, args, before, task, child, quiet) do
    checks =
      case {call, args} do
        {:finish, [_, _, :at_once, _, _]} ->
          true

        {:start_lost, _} ->
          true

        {:end_background, [_, :quiet]} ->
          true

        # Calling the resume off is the moment the child is known not to go on.
        {:choose_resume, [_, resume]} ->
          not resume

        {call, _} ->
          call in [
            :report,
            :finish_waited,
            :finish_wait_lost,
            :session_ends,
            :check,
            :prepare_end,
            :restart,
            :restart_unresumed,
            :restart_waiting,
            :restart_continued,
            :restart_moved_off,
            :check_while_sent,
            :abandon_continuation
          ]
      end

    cond do
      settled?(before) -> true
      # The periodic check looks only at the children of a caller still waiting.
      call == :sweep -> settled?(task) == (runs(child) != [] and quiet and caller_waiting?())
      # Handing a link over updates the child's thread, which checks a child its usage limit
      # keeps stopped; with no link left to hand over nothing does.
      call == :hand_over and limited?(child) -> quiet or not settled?(task)
      # Left for the end of the boot (`Recovery.continue/0`), which this restart is without.
      call == :restart and stop_cut?(child) -> not settled?(task)
      checks -> settled?(task) == (runs(child) != [] and quiet)
      true -> not settled?(task)
    end
  end

  defp settled?(task), do: task["subagent"]["status"] in @ended

  # A task that ended keeps no mark of a Stop: the Stop's cancel, or the boot that
  # finished it, cleared it, so no later boot finishes that Stop again.
  defp unmarked?(task),
    do: not settled?(task) or not Map.has_key?(task["subagent"], "stopRequestedAt")

  defp runs(child), do: StreamState.list(child, "run") |> Enum.sort_by(& &1["ordinal"])

  # The runs the caller hears of, the last as how the task ended: those not rolled back that
  # started. What never did was no work on the task, unless nothing else was ever asked of
  # the child: then its cancel is how the task ended.
  defp kept_runs(child) do
    kept = Enum.reject(runs(child), &(&1["status"] == "rolled_back"))

    with [] <- Enum.reject(kept, &never_started?/1),
         do: Enum.filter(kept, &(&1["status"] == "cancelled" and &1["queueHeld"] != true))
  end

  # Waiting in the queue, or cancelled there or while its worktree was prepared.
  defp never_started?(run),
    do: run["status"] in ~w(queued cancelled) and run["startedAt"] == nil

  # A wake held for the user is never started, so it is no work the task owes. A held
  # message someone wrote still is.
  defp quiet?(child) do
    messages = StreamState.get(child, "message")

    not Enum.any?(
      Enum.reject(runs(child), &held_wake?(messages, &1)),
      &(&1["status"] in ~w(preparing starting running queued))
    ) and not owing?(child)
  end

  defp held_wake?(messages, run),
    do:
      HalC2.Projection.Shell.held_never_started?(run) and run["status"] == "queued" and
        match?(%{"notification" => %{}}, messages[run["userMessageId"]])

  # A background command or provider subagent (of `types`) still running, of a run not
  # rolled back, after a latest run that was not.
  defp owing?(child, types \\ @owed_types) do
    rolled_back = for %{"status" => "rolled_back", "id" => id} <- runs(child), do: id

    List.last(runs(child))["status"] != "rolled_back" and
      Enum.any?(
        StreamState.list(child, "turn-item"),
        &(&1["type"] in types and &1["status"] == "running" and
            &1["runId"] not in rolled_back)
      )
  end

  # A run that ended to wait on background work a restart ended, its session's end, or the
  # periodic check once no process was left to run it, was interrupted: its own work, or
  # an earlier run's that ended after it did. Only commands and subagents count: a monitor
  # left running unmarked is never waited on, so a restart cutting it ends nothing.
  defp ended_as(child) do
    case List.last(kept_runs(child)) do
      %{"status" => "completed", "id" => id} = run ->
        rolled_back = for %{"status" => "rolled_back", "id" => id} <- runs(child), do: id

        cut? =
          Enum.any?(
            StreamState.list(child, "turn-item"),
            &((&1["runId"] == id or &1["completedAt"] >= run["completedAt"]) and
                &1["runId"] not in rolled_back and &1["type"] in @owed_types and
                &1["status"] == "interrupted" and
                &1["statusDetail"] =~
                  ~r/because the server (restarted|shut down)|because the provider's process stopped/)
          )

        if cut?, do: "interrupted", else: "completed"

      run ->
        (run || %{})["status"] || "cancelled"
    end
  end

  defp ended_at(child) do
    run = List.last(kept_runs(child)) || List.last(runs(child))
    run["completedAt"] || run["updatedAt"]
  end

  defp last_answer(child) do
    messages = StreamState.get(child, "message")

    kept_runs(child)
    |> Enum.map(&messages["answer-#{&1["id"]}"])
    |> Enum.reject(&is_nil/1)
    |> List.last(%{})
    |> Map.get("text")
  end

  # Why a child whose last run never started ended, as its preparation items say.
  defp prepared(child) do
    items = StreamState.get(child, "turn-item")
    id = (List.last(kept_runs(child)) || %{})["id"]

    cond do
      items["turn-item:workspace-preparation-failure:#{id}"] ->
        "Workspace preparation failed: no space left"

      items["turn-item:workspace-preparation:#{id}"]["status"] == "cancelled" ->
        "Workspace preparation was cancelled."

      true ->
        nil
    end
  end

  # --- the real side ----------------------------------------------------------------

  # The caller, with a turn running, and the task it delegated to a child thread.
  defp setup do
    Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :hook, []})
    for key <- [:returned, :notices, :said_held], do: Process.delete(key)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @parent,
        "projectId" => "project-1",
        "title" => "Caller",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    open = %{"status" => "running", "completedAt" => nil}

    commit(@parent, [
      {"run", "parent-run", %{"id" => "parent-run", "ordinal" => 1, "status" => "running"}},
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

    # The child opened a pull request its caller is to watch once the task ends.
    commit(@child, [
      {"thread", @child,
       %{
         "id" => @child,
         "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent},
         "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
         "pullRequests" => [
           %{
             "host" => "github.com",
             "repository" => "acme/app",
             "number" => 7,
             "url" => "https://github.com/acme/app/pull/7",
             "source" => "agent",
             "snapshot" => %{"headSha" => "abc123", "checksState" => "pending"}
           }
         ]
       }},
      # The child's provider, answering until something stops it.
      {"provider-session", "child-session",
       %{"id" => "child-session", "threadId" => @child, "status" => "ready"}}
    ])

    # Arming a resume reads from the caller's row whether it was put away.
    caught_up()
  end

  # The user turns resuming limited threads at their reset on or off.
  def settings(auto) do
    observe(fn ->
      {settings, version} = HalC2.Settings.get()

      {:ok, _} =
        HalC2.Settings.put(Map.put(settings, "autoResumeLimitedThreads", auto), version)

      caught_up()
    end)
  end

  # The user says whether the child, stopped by a usage limit, resumes at the reset. It is
  # refused while a message is queued, which a stop of the caller leaves a child whose
  # task was over already, though the model has it cancelled.
  def choose_resume(id, resume) do
    queued? = Enum.any?(runs(stream(@child)), &(&1["status"] == "queued" and not held?(&1)))

    observe(fn ->
      answer =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.metadata.update",
          "threadId" => @child,
          "limitRecovery" => %{"runId" => id, "resetAt" => @reset, "autoResume" => resume}
        })

      assert match?({:error, _}, answer) == queued?
    end)
  end

  defp held?(run), do: run["queueHeld"] == true

  # A delegation without a task prompt is refused and starts nothing (hal-c2/hal-c2#258).
  def delegate_blank(input) do
    observe(fn ->
      tasks = fn -> Enum.map(StreamState.list(stream(@parent), "subagent"), & &1["id"]) end
      before = tasks.()

      assert {:error, "invalid_task", _} =
               Delegation.delegate(%{"id" => @parent}, "codex", input)

      assert tasks.() == before
    end)
  end

  def start(id), do: observe(fn -> commit(@child, [{"run", id, run(id, "running")}]) end)

  # A run handed to its provider, which has yet to start the turn.
  def start_starting(id),
    do: observe(fn -> commit(@child, [{"run", id, run(id, "starting")}]) end)

  def provider_starts(id), do: start(id)

  # The effects worker dies before the provider got the turn: the MC fails the run
  # (`TurnWatch.starting/2`), and its end reports.
  def start_lost(id) do
    observe(fn ->
      commit(@child, [{"run", id, ended(id, "failed")}])
      Delegation.finished(@child, id, "failed")
    end)
  end

  # A run waiting on its worktree, with the "Preparing workspace" item the MC gives it.
  def start_preparing(id) do
    observe(fn ->
      commit(@child, [
        {"run", id, run(id, "preparing")},
        {"turn-item", "turn-item:workspace-preparation:#{id}",
         %{
           "id" => "turn-item:workspace-preparation:#{id}",
           "ordinal" => item_ordinal(),
           "type" => "command_execution",
           "runId" => id,
           "input" => "Preparing workspace",
           "status" => "running"
         }}
      ])
    end)
  end

  # The worktree setup fails or is cancelled. The report to the caller comes from a
  # process of its own; its hook names it, and its exit is the receipt that it is done.
  def prepare_end(id, status) do
    observe(fn ->
      Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :reporting, [self()]})
      failure = if status == "failed", do: %{"message" => "no space left"}
      :ok = HalC2.Orchestration.fail_prepared(@child, id, status, failure)
      assert_receive {:reporter, reporter}, 5_000
      ref = Process.monitor(reporter)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :hook, []})
    end)
  end

  def reporting(pid, :reporting, _id), do: send(pid, {:reporter, self()})
  def reporting(_pid, _stage, _id), do: :ok

  def queue(id), do: observe(fn -> commit(@child, [{"run", id, run(id, "queued")}]) end)

  # A wake the MC queued for the child, news of its pull request, that a stop held for
  # the user to resume or discard.
  def hold_wake(id) do
    observe(fn ->
      message = "wake-#{id}"

      commit(@child, [
        {"message", message,
         %{
           "id" => message,
           "runId" => id,
           "role" => "user",
           "text" => "Checks passed on acme/app#7.",
           "notification" => %{"kind" => "pull_request", "outcome" => "completed"}
         }},
        {"run", id,
         Map.merge(run(id, "queued"), %{"queueHeld" => true, "userMessageId" => message})}
      ])
    end)
  end

  # A message the user wrote the child is held behind the turn that ended, and the check
  # that turn's end makes (`Delegation.finished/3`) finds the child left with it.
  def hold_message(id) do
    observe(fn ->
      Process.put(:notices, length(notices()))
      Process.put(:said_held, true)
      message = "said-#{id}"

      commit(@child, [
        {"message", message,
         %{"id" => message, "runId" => id, "role" => "user", "text" => "And the tests?"}},
        {"run", id,
         Map.merge(run(id, "queued"), %{"queueHeld" => true, "userMessageId" => message})}
      ])

      Delegation.held_queue(@child)
    end)
  end

  # The user resumes the queue: the wake starts.
  def resume_held(id),
    do:
      observe(fn ->
        commit(@child, [{"run", id, Map.put(run(id, "running"), "queueHeld", false)}])
      end)

  # The user discards it: it never starts.
  def discard_held(id),
    do: observe(fn -> commit(@child, [{"run", id, %{"status" => "cancelled"}}]) end)

  def cancel_queued(id),
    do: observe(fn -> commit(@child, [{"run", id, ended(id, "cancelled")}]) end)

  # The run ends with its answer, or without a word (a turn that only handled a
  # monitor's update); its end is reported to the caller at once, later (`report/1`),
  # or never, as a crash between the two would lose it. A failed run may leave an
  # error item: a provider error, or a usage limit with or without its reset.
  def finish(id, status, how, said, failure) do
    observe(fn ->
      answer =
        if said,
          do: [
            {"message", "answer-#{id}",
             %{"id" => "answer-#{id}", "runId" => id, "role" => "assistant", "text" => answer(id)}}
          ],
          else: []

      error =
        if status == "failed" and failure != nil,
          do: [{"turn-item", "turn-item:error:#{id}", error_item(id, failure)}],
          else: []

      commit(@child, answer ++ error ++ [{"run", id, ended(id, status)}])

      if how == :at_once, do: Delegation.finished(@child, id, status)
    end)
  end

  defp error_item(id, kind) do
    failure =
      case kind do
        "provider" ->
          %{"class" => "provider_error", "message" => "Claude gave up after repeated API errors."}

        "limit" ->
          %{
            "class" => "usage_limit",
            "message" => "You've hit your weekly limit",
            "resetAt" => nil
          }

        "limit_reset" ->
          %{
            "class" => "usage_limit",
            "message" => "You've hit your weekly limit",
            "resetAt" => @reset
          }
      end

    %{
      "id" => "turn-item:error:#{id}",
      "runId" => id,
      "type" => "error",
      "status" => "failed",
      "ordinal" => item_ordinal(),
      "failure" => Map.put(failure, "code", kind)
    }
  end

  # The run ends while the caller's agent waits on the task (`delegate_task`'s own wait),
  # which returns its end if it still holds the caller's turn. The hook ends the run
  # once the wait has begun.
  def finish_waited(id, status) do
    observe(fn ->
      waited("settled_only")
      Process.put(:ending, {id, status})
      {:ok, answer} = Delegation.wait(@parent, @task, 30_000)
      # A wait that had nothing to wait for never got there.
      if Process.get(:ending), do: hook(:waiting, @task)
      returned(answer)
    end)
  end

  # The run ends while the caller's agent waits on the task, and the wait's answer never
  # reaches the agent: its turn is steered once the end was promised to the wait, before
  # the wait replies, or the provider cancels the tool call the wait answers, while the
  # child works (`:cancel_first`), once the end was promised, or as the answer goes out.
  def finish_wait_lost(id, status, how) do
    observe(fn ->
      waited("settled_only")
      Process.put(:ending, {id, status, how})
      {:ok, _answer} = HalC2.Pump.run(__MODULE__, :called_wait)
      if Process.get(:ending), do: hook(:waiting, @task)
      if how == :cancel_answered, do: Delegation.cancel_wait(@parent, @call)
    end)
  end

  # The wait of a tool call, as the MC's MCP server runs it.
  def step(:called_wait, :start), do: Delegation.begin_wait(@parent, @task, 30_000, @call)
  def step(state, event), do: Delegation.step(state, event)

  # The child's provider session is released between turns, ending the work it ran. A stop
  # that found the task ended left the child's run going, which the model has as ended
  # (`next_state/3` of `cancel`): only then is the session still busy, and kept.
  def session_ends do
    observe(fn ->
      # What a stopped session left running is read off the child's row.
      HalC2.Streams.flush_shell(@child)
      released = HalC2.Orchestration.release_session(@child)
      busy? = Enum.any?(runs(stream(@child)), &(&1["status"] in ~w(starting running)))
      assert released == if(busy? and settled?(task()), do: :busy, else: :ok)
    end)
  end

  defp waited(wake) do
    unless settled?(task()),
      do: commit(@parent, [{"subagent", @task, %{"completionWake" => wake}}])
  end

  # What a read or a wait told the caller; a wait given up on (`waitEnded`) told nothing.
  defp returned(answer) do
    if answer["status"] in @ended and answer["waitEnded"] != true,
      do: Process.put(:returned, true)
  end

  # The caller starts to move to another machine, which it is refused messages for, or
  # the move is called off (`HalC2.ThreadMove` then sends it what waited).
  def move(true),
    do:
      observe(fn ->
        commit(@parent, [
          {"thread", @parent, %{"moving" => %{"id" => "move", "label" => "desktop"}}}
        ])
      end)

  def move(false) do
    observe(fn ->
      {:ok, _} =
        HalC2.Streams.commit(@parent, :thread, [{"thread", @parent, %{"u" => ["moving"]}}])

      Delegation.flush_pending(@parent)
    end)
  end

  # The MC stops as the move is called off, before the caller is sent what it refused.
  def restart_moved_off do
    observe(fn ->
      HalC2.Prop.stop_service(HalC2.Orchestration.OwedResults)

      {:ok, _} =
        HalC2.Streams.commit(@parent, :thread, [{"thread", @parent, %{"u" => ["moving"]}}])

      HalC2.Prop.restart_service(HalC2.Streams)
      for id <- [@parent, @child], do: HalC2.Streams.flush_shell(id)
      HalC2.Orchestration.Recovery.run()
      HalC2.Orchestration.Recovery.continue()
      HalC2.Prop.start_service(HalC2.Orchestration.OwedResults)
    end)
  end

  # The user turns the caller's provider off, or on again, which
  # `HalC2.Orchestration.OwedResults` hears.
  def provider(on) do
    observe(fn ->
      caught_up()
      {settings, version} = HalC2.Settings.get()

      {:ok, _} =
        HalC2.Settings.put(
          put_in(settings, [Access.key("providers", %{}), Access.key("codex", %{})], %{
            "enabled" => on
          }),
          version
        )

      caught_up()
    end)
  end

  # The caller's turn ends, and the first message the MC queued behind it comes up while
  # its provider is off: its run fails, as `Orchestration.begin_turn_now/2` has it.
  def wake_refused do
    observe(fn ->
      queued =
        stream(@parent)
        |> StreamState.list("run")
        |> Enum.filter(&(&1["status"] == "queued" and &1["queueHeld"] != true))
        |> Enum.min_by(& &1["ordinal"], fn -> nil end)

      if queued do
        commit(@parent, [
          {"run", "parent-run", %{"status" => "completed"}},
          {"run", queued["id"], %{"status" => "starting"}}
        ])

        HalC2.Orchestration.TurnWriter.abandon(@parent, queued["id"], "failed", %{
          "class" => "provider_error",
          "code" => "provider_turned_off",
          "message" => HalC2.Settings.provider_off("project-1", "codex"),
          "retryable" => false
        })

        caught_up()
      end
    end)
  end

  # The callers' rows reached what sends them what they are owed, and it did.
  defp caught_up do
    :ok = HalC2.Streams.flush_shell(@parent)
    :ok = HalC2.Shell.sync()
    :ok = HalC2.Orchestration.OwedResults.sync()

    for pid <- Task.Supervisor.children(HalC2.Streams.Tasks) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, _}, 30_000
    end
  end

  # Another task of the caller's run ends. Its result waits in the caller's queue while
  # that turn runs, and the task's own joins it there; or the report of its end is lost.
  def sibling_ends(how) do
    observe(fn ->
      open = %{"status" => "running", "completedAt" => nil}

      commit("sibling-child", [
        {"thread", "sibling-child",
         %{
           "id" => "sibling-child",
           "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}
         }},
        {"run", "sibling-run", ended("run-1", "completed") |> Map.put("id", "sibling-run")}
      ])

      commit(@parent, [
        {"subagent", "sibling",
         Map.merge(open, %{
           "id" => "sibling",
           "origin" => "app_owned",
           "runId" => "parent-run",
           "childThreadId" => "sibling-child",
           "title" => "Sibling",
           "completionWake" => "always",
           "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
         })},
        {"node", "sibling", Map.put(open, "id", "sibling")}
      ])

      if how == :told, do: Delegation.finished("sibling-child", "sibling-run", "completed")
    end)
  end

  # The end of run `id`, reported as it ended (`status`), whatever happened to it since.
  # With `busy`, the check of that thread exits the first time, as one restarting
  # under it would: the child's before its task can settle, the caller's (checked once the task ended)
  # after (`Delegation.report/5` retries). With `{:registry, thread}` the stream
  # registry crashes and restarts first. The report runs under `HalC2.Streams.Tasks`,
  # as the turn writer starts it, and its exit is the receipt that it is done.
  def report(id, status, busy) do
    observe(fn ->
      test = self()

      # It waits to be watched, so its exit cannot come first and read as `:noproc`.
      {:ok, reporter} =
        HalC2.Streams.Tasks.start(fn ->
          receive do
            :go -> :ok
          after
            30_000 -> exit(:unwatched)
          end

          Process.put(:busy, busy)
          send(test, {:reported, self(), Delegation.report(@child, id, status, 1, 0)})
        end)

      ref = Process.monitor(reporter)
      send(reporter, :go)
      assert_receive {:DOWN, ^ref, :process, ^reporter, reason}, 30_000
      assert reason == :normal
      assert_received {:reported, ^reporter, :ok}
    end)
  end

  # `Delegation`'s test hook: the check of the thread `report/3` names exits, once.
  def hook(:settling, id) do
    case Process.get(:busy) do
      ^id ->
        Process.delete(:busy)
        exit(:busy)

      {:registry, ^id} ->
        Process.delete(:busy)
        HalC2.Test.StreamsRegistry.crash!()
        exit(:busy)

      _ ->
        :ok
    end
  end

  # The wait of `finish_waited/2` or `finish_wait_lost/3` has begun: the run ends under it.
  def hook(:waiting, @task) do
    case Process.delete(:ending) do
      nil ->
        :ok

      {id, status} ->
        end_waited(id, status)

      {id, status, how} ->
        if how == :cancel_first, do: Delegation.cancel_wait(@parent, @call)
        end_waited(id, status)
        if how == :cancel, do: Delegation.cancel_wait(@parent, @call)
        if how == :steer, do: steer_caller()
    end
  end

  # A check racing the continuation (`check_while_sent/3`): it is sent, and its effect
  # gone, at the stage of the check that names it.
  def hook(stage, @child) when stage in [:continuations, :continued] do
    case Process.get(:sending) do
      {^stage, interrupted, id} ->
        Process.delete(:sending)
        sent(interrupted, id)

      _ ->
        :ok
    end
  end

  def hook(_stage, _id), do: :ok

  defp end_waited(id, status) do
    commit(@child, [{"run", id, ended(id, status)}])
    Delegation.finished(@child, id, status)
  end

  # The user writes into the turn that waits on the task.
  defp steer_caller do
    commit(@parent, [
      {"message", "steer",
       %{
         "id" => "steer",
         "runId" => "parent-run",
         "role" => "user",
         "createdBy" => "user",
         "text" => "Also update the docs"
       }}
    ])
  end

  # Run `run` starts a command that keeps running in the background.
  def background(id, run) do
    observe(fn ->
      commit(@child, [
        {"turn-item", id,
         %{
           "id" => id,
           "ordinal" => item_ordinal(),
           "type" => "command_execution",
           "runId" => run,
           "input" => "npm run dev",
           "status" => "running"
         }}
      ])
    end)
  end

  # Run `run` starts a subagent of the provider's own (a Codex `spawnAgent`) that carries
  # on after the run ends, as a background command does (hal-c2#2988).
  def subagent(id, run) do
    observe(fn ->
      commit(@child, [
        {"turn-item", id,
         %{
           "id" => id,
           "ordinal" => item_ordinal(),
           "type" => "subagent",
           "runId" => run,
           "prompt" => "List the modules in lib",
           "status" => "running"
         }}
      ])
    end)
  end

  # A monitor left running that the child never marked as work it waits on: it
  # runs until stopped, so it is never owed and the task still settles
  # (upstream #27468). The model's `owing?/1` counts only commands and subagents.
  def monitor(id, run) do
    observe(fn ->
      commit(@child, [
        {"turn-item", id,
         %{
           "id" => id,
           "ordinal" => item_ordinal(),
           "type" => "dynamic_tool",
           "toolName" => "Monitor",
           "runId" => run,
           "input" => %{"command" => "tail -f log/dev.log"},
           "status" => "running"
         }}
      ])
    end)
  end

  # The command or subagent ends. A provider that wakes itself for it (Codex, Claude)
  # starts a run about it, which this model starts as any other; one that does not
  # (Grok, or Codex for a subagent of a delegated child, hal-c2#2988) checks whether the
  # child is quiet now.
  def end_background(id, how) do
    observe(fn ->
      commit(@child, [{"turn-item", id, %{"status" => "completed"}}])
      if how == :quiet, do: Delegation.settle_if_quiet(@child)
    end)
  end

  # `task_cancel`, refused only for a task that ended.
  def cancel do
    observe(fn ->
      ended = settled?(task())
      preparing? = Enum.any?(runs(stream(@child)), &(&1["status"] == "preparing"))
      result = Delegation.cancel(@parent, @task)

      if ended do
        assert match?({:error, "task_not_cancellable", _}, result)
      else
        assert {:ok, %{"status" => "cancelled"} = status} = result
        unless preparing?, do: refute(Map.has_key?(status, "interruptFailed"))
      end
    end)
  end

  # `task_cancel`, with the periodic check of its child coming whole before the `nth` of the
  # cancel's calls to a stream (`streams_hook/2`), if it makes that many.
  def cancel_checked(nth) do
    {before, task, child} =
      observe(fn ->
        Process.put(:check_in, nth)
        Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :streams_hook, []})
        result = Delegation.cancel(@parent, @task)
        Application.delete_env(:hal_c2, :streams_hook)
        Process.delete(:check_in)

        case result do
          {:ok, %{"status" => "cancelled"}} -> Process.put(:answer, :cancelled)
          {:error, "task_not_cancellable", _} -> Process.put(:answer, :refused)
        end
      end)

    {before, task, {Process.delete(:answer), child}}
  end

  # `HalC2.Streams`'s test hook, in the process that calls the stream: the check comes at
  # the call `cancel_checked/1` names, and none of its own calls count.
  def streams_hook(_stage, _id) do
    case Process.get(:check_in) do
      nil ->
        :ok

      1 ->
        Process.delete(:check_in)
        Delegation.settle_if_quiet(@child)

      nth ->
        Process.put(:check_in, nth - 1)
    end
  end

  # The user presses Stop on the child thread.
  def stop_child do
    observe(fn ->
      ended = settled?(task())
      result = HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @child})
      # A Stop of a task that already ended has nothing left to stop, and is answered
      # (hal-c2#2432).
      if ended, do: assert({:ok, _} = result)
    end)
  end

  # The user presses Stop on the child's last ended run in the Agents panel, which
  # sends it with what the child delegated. It is answered, or, with nothing ended,
  # refused as a Stop of a turn that is over (a run that failed or was interrupted).
  def stop_finished(id) do
    observe(fn ->
      result =
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => @child,
          "runId" => id,
          "stopDelegated" => true
        })

      assert match?({:ok, _}, result) or match?({:error, "no " <> _}, result) or
               match?({:error, "This run is not interruptible" <> _}, result)
    end)
  end

  # The caller's agent reads the task with `task_status`, by any name it takes.
  def read_status(ref) do
    {before, task, child} =
      observe(fn ->
        assert {:ok, %{"taskId" => @task} = read} =
                 Delegation.task_status(@parent, ref, acknowledge: true)

        returned(read)
        Process.put(:read, read)
      end)

    {before, task, {Process.delete(:read), child}}
  end

  # An agent's `hal_c2_thread_interrupt` of the caller's turn, not the user's Stop.
  def interrupt_caller do
    observe(fn ->
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @parent,
        "runId" => "parent-run"
      })
    end)
  end

  # The periodic check for a child no provider process drives.
  def check, do: observe(fn -> Delegation.settle_if_quiet(@child) end)

  # The child's worktree is made or renamed, or it moves to another.
  def child_works_in(path, branch) do
    observe(fn ->
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.metadata.update",
          "threadId" => @child,
          "worktreePath" => path,
          "branch" => branch
        })
    end)
  end

  # The periodic check as `HalC2.Orchestration.IdleSessions` runs it, from the rows: it
  # reads the caller's open tasks once and checks only their children.
  def sweep do
    observe(fn ->
      for id <- [@parent, @child], do: HalC2.Streams.flush_shell(id)
      row = HalC2.Projection.Shell.thread_shell(stream(@parent))
      # A caller waits while its turn runs, and after it while background work it waits
      # on, such as a task it did not wait for, holds it.
      waiting = row["activeRunId"] != nil or (row["pendingBackgroundTasks"] || []) != []
      Process.put(:caller_waiting, waiting)
      HalC2.Orchestration.IdleSessions.settle_quiet_tasks()
    end)
  end

  defp caller_waiting?, do: Process.delete(:caller_waiting) == true

  # PR news for the child (`HalC2.PullRequests.Wakes`): a quiet child's links are
  # handed to its caller then, settle or not, which tombstones the child's link.
  def hand_over, do: observe(fn -> Delegation.hand_over_pull_requests(@child) end)

  def roll_back(id),
    do: observe(fn -> commit(@child, [{"run", id, %{"status" => "rolled_back"}}]) end)

  def restart do
    observe(fn ->
      HalC2.Prop.restart_service(HalC2.Streams)
      Delegation.reconcile(@parent)
    end)
  end

  # The MC stops, cleanly (`Recovery.shut_down/0`) or not, and its boot interrupts what
  # still worked in the child, which the project does not continue. The caller's turn
  # works on, is over or was rolled back, and it may have waited on the task: that wait
  # goes with the MC. With a second stop the boot is itself cut short.
  def restart_unresumed(stops, caller, wake) do
    observe(fn ->
      waited(wake)

      case caller do
        :working -> :ok
        :over -> commit(@parent, [{"run", "parent-run", %{"status" => "completed"}}])
        :rolled_back -> commit(@parent, [{"run", "parent-run", %{"status" => "rolled_back"}}])
      end

      for how <- stops do
        if how == :clean, do: :ok = HalC2.Orchestration.Recovery.shut_down()
        HalC2.Prop.restart_service(HalC2.Streams)
        for id <- [@parent, @child], do: HalC2.Streams.flush_shell(id)
        HalC2.Orchestration.Recovery.run()
      end

      HalC2.Orchestration.Recovery.continue()
    end)
  end

  # The user stops the caller: its task is marked as being stopped, then cancelled
  # (`Delegation.stop_delegated/2`, which cancels in a process of its own).
  def stop_caller do
    observe(fn ->
      ended = settled?(task())

      unless ended do
        at = HalC2.Orchestration.Entities.now()
        commit(@parent, [{"subagent", @task, %{"stopRequestedAt" => at}}])
      end

      result = Delegation.cancel(@parent, @task)
      if ended, do: assert(match?({:error, "task_not_cancellable", _}, result))
    end)
  end

  # The user stopped the caller, which marked its task as being stopped
  # (`Delegation.stop_delegated/2`), and the MC stopped before the task was cancelled.
  # Boot finishes the cancel. A task that had ended is not marked.
  def restart_stopped do
    observe(fn ->
      unless settled?(task()) do
        at = HalC2.Orchestration.Entities.now()
        commit(@parent, [{"subagent", @task, %{"stopRequestedAt" => at}}])
      end

      commit(@parent, [{"run", "parent-run", %{"status" => "interrupted"}}])
      HalC2.Prop.restart_service(HalC2.Streams)
      for id <- [@parent, @child], do: HalC2.Streams.flush_shell(id)
      HalC2.Orchestration.Recovery.run()
      HalC2.Orchestration.Recovery.continue()
    end)
  end

  # The child's turn had ended to wait on its background command when the MC stopped:
  # boot ends the command, and nothing continues the child.
  def restart_waiting(stops, caller, wake), do: restart_unresumed(stops, caller, wake)

  # Boot interrupts the child's working run and asks it to continue: the continuation's
  # effect waits in the outbox (`Recovery.continue/0`), and the boot checks the caller's
  # tasks before the one and after the other (`Delegation.reconcile/2`).
  def restart_continued(id) do
    observe(fn ->
      commit(@parent, [{"run", "parent-run", %{"status" => "completed"}}])
      HalC2.Prop.restart_service(HalC2.Streams)
      Delegation.reconcile(@parent)
      interrupt = ended(id, "interrupted")

      items =
        for item <- StreamState.list(stream(@child), "turn-item"),
            item["status"] == "running",
            do: {"turn-item", item["id"], %{"status" => "interrupted"}}

      commit(@child, [{"run", id, interrupt} | items])
      put_continuation(id, "pending")
      Delegation.reconcile(@parent, false)
    end)
  end

  # The continuation is sent: its message and the run it starts are in, then its
  # effect is done and gone, as the outbox leaves it.
  def send_continuation(interrupted, id), do: observe(fn -> sent(interrupted, id) end)

  # The periodic check runs as the continuation is sent: after its first read of the
  # child, before it reads the child's continuations (`:continuations`) or between that
  # and its newer read of the child (`:continued`).
  def check_while_sent(interrupted, id, stage) do
    observe(fn ->
      Process.put(:sending, {stage, interrupted, id})
      Delegation.settle_if_quiet(@child)
      # The check reaches that stage only when the child looked quiet first.
      if Process.delete(:sending), do: sent(interrupted, id)
    end)
  end

  defp sent(interrupted, id) do
    message = "message:restart-continuation:#{interrupted}"

    commit(@child, [
      {"message", message,
       %{
         "id" => message,
         "runId" => id,
         "role" => "user",
         "text" => "Continue",
         "notification" => %{"summary" => "HAL-C2 restarted and resumed this turn"}
       }},
      {"run", id, run(id, "running")}
    ])

    :ok = HalC2.Store.delete_meta(continuation_key(interrupted))
  end

  # Its tries run out: the effect is kept as failed and the periodic check settles.
  def abandon_continuation(interrupted) do
    observe(fn ->
      put_continuation(interrupted, "failed")
      Delegation.settle_if_quiet(@child)
    end)
  end

  defp put_continuation(interrupted, status) do
    record = %{
      "id" => "effect-continue-#{interrupted}",
      "threadId" => @child,
      "type" => "provider-runtime.continue",
      "lane" => "provider",
      "status" => status,
      "createdAt" => "2026-01-01T01:00:00.000Z",
      "args" => %{"command" => %{"messageId" => "message:restart-continuation:#{interrupted}"}}
    }

    :ok = HalC2.Store.put_meta(continuation_key(interrupted), JSON.encode!(record))
  end

  defp continuation_key(interrupted),
    do: "effect:#{@child}:effect-continue-#{interrupted}"

  # Runs a command and what it reports in processes of its own, whose exits are the
  # receipt; keeps what was said of the child's resume before it for `waits?/2`, and the
  # notices the caller had for `held_told?/4`.
  defp observe(fun) do
    before = task()
    choice = StreamState.get(stream(@child), "thread")[@child]["limitRecovery"]
    Process.put(:recovery_before, choice && {choice["runId"], choice["autoResume"]})
    Process.put(:notices_before, length(notices()))
    fun.()

    for pid <- Task.Supervisor.children(HalC2.Streams.Tasks) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, _}, 30_000
    end

    {before, task(), stream(@child)}
  end

  defp task do
    state = stream(@parent)

    %{
      "subagent" => StreamState.get(state, "subagent")[@task],
      "node" => StreamState.get(state, "node")[@task],
      "item" => StreamState.get(state, "turn-item")["turn-item:subagent:#{@task}"]
    }
  end

  defp run(id, status) do
    ordinal = id |> String.trim_leading("run-") |> String.to_integer()
    run = %{"id" => id, "ordinal" => ordinal, "status" => status, "updatedAt" => at(ordinal, 0)}
    if status == "running", do: Map.put(run, "startedAt", at(ordinal, 0)), else: run
  end

  # A run's end is a time of its own, so the task's tells which run it was.
  defp ended(id, status) do
    run = run(id, status)
    end_at = at(run["ordinal"], 30)
    Map.merge(run, %{"completedAt" => end_at, "updatedAt" => end_at})
  end

  defp at(ordinal, second),
    do: "2026-01-01T00:#{pad(ordinal)}:#{pad(second)}.000Z"

  defp pad(n), do: String.pad_leading("#{n}", 2, "0")

  defp answer(id), do: "answer of #{id}"

  defp commit(id, entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        id,
        :thread,
        for({kind, eid, s} <- entities, do: {kind, eid, %{"s" => s}})
      )
  end

  # Turn items are numbered, as the MC numbers them (`Orchestration.next_ordinal/1`).
  defp item_ordinal, do: HalC2.Orchestration.next_ordinal(stream(@child))

  defp stream(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
end
