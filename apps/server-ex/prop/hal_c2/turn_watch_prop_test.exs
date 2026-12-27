defmodule HalC2.TurnWatchPropTest do
  @moduledoc """
  A state machine over `HalC2.Orchestration.TurnWatch` and the ends it records
  (`HalC2.Orchestration.TurnWriter.abandon/5`), on one thread whose runs share a
  provider instance and are driven, one at a time, by a runtime process the test
  plays. The runtime claims each run it starts, starts work in it (a provider
  subagent, a background command, a task delegated through HAL-C2), completes it or
  hands over an end the store did not record, with some of that work it ended. The
  store can refuse the thread's writes and take them again, and the runtime can exit,
  crashing or stopping, at any point: while its run runs, while its end waits on the
  store, while a try at recording it runs, and after that try recorded the run but
  before TurnWatch heard its answer, with the next run started on a new runtime in
  between. A turn start can also fail its last try with nothing recorded, the run
  still starting and no runtime claiming it, which hands the run's end to TurnWatch
  (`fail_start/1`).

  A start is first with the effects worker (`hand_start/0`), which can crash at any point
  (`crash_worker/1`), the user having asked to stop the turn or not, and just as a runtime
  takes the start (`race_start/2`).

  The promise: a run is driven while its runtime lives and claims it, and while its
  end waits on the store; TurnWatch monitors exactly the runtimes of the runs it
  holds a claim for. A held end keeps its runtime's claim until it records, whatever
  releases the run meanwhile. An end the store recorded fails the run and the work
  its runtime ended, and leaves the rest running. A runtime that crashed while it
  drove a run, or went, by any exit, before the run's end recorded, takes the work it
  kept running with it: that of its run and of the instance's earlier runs, but never
  a later run's, and never a delegated task. A runtime that stops with no run of its
  own left alone changes nothing. A start that failed leaves its run starting until its
  end records, and then the run has failed with one "Turn failed to start" in the
  thread (#14424, #36635). So does a start whose worker crashed with it, or it ends
  interrupted if the user had stopped it (#4225); a start a runtime took first goes on,
  and no work of an earlier run ends with a start.

  A provider subagent's work runs in a thread of its own. A Stop of a run whose
  runtime crashed can race TurnWatch's end of it (`stop_crashed/0`): the end that
  settles the work in the subagents' threads is the one that ends the run, so they
  read alike, and so is one the store refused after those threads took it, ahead of a
  Stop that comes once the store recovers (`late_stop/0`) (review of #1398). The next
  run's runtime can resume a subagent an earlier run started (Claude's SendMessage),
  the lost run itself among them, before the lost runtime's last try: that try leaves
  it, its records and the work in its thread running (`recover/3`).

  A run's agent can leave its Stop unanswered (`ignore_stop/1`), and the streams can
  restart alone at any point (`restart_streams/0`), also while that Stop's time runs out
  (`stop_due/1`). Once its time is up the Stop of a run still going is marked unanswered,
  whatever the streams did meanwhile; no other Stop is.

  TurnWatch itself can crash alone (`restart_watch/1`): the runtimes and the streams go on,
  a runtime may go while it is down, or hand over its run's end, and its supervisor
  starts it again. Nothing it held is lost by that (#1370), so nothing the thread shows
  tells it from a watch that never crashed.

  A run can say enough (`say/0`) for the runs before it to leave memory
  (`HalC2.StreamState`, "Hot and cold"), with the work they left running, which goes with
  its runtime all the same (#1444). And the store can drop the resume of a subagent
  (`drop_resume/1`): then none of what the subagent does next is recorded, in its own
  thread either, so its records read as the earlier run's end left them (#1465).

  TurnWatch's mailbox is traced, so each step waits on the messages it receives (a
  runtime's `:DOWN`, a try's answer, a state read) rather than on time.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{Effects, Entities, TurnWatch, TurnWriter}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "watch-thread"
  @instance "codex"
  @wait_ms 10_000
  @kinds [:native, :command, :delegated]

  property "TurnWatch keeps each run driven and its end takes only what its runtime held",
    numtests: HalC2.Prop.numtests(200),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            stop()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # Two recoveries in a row each resume the subagent, the second one already running.
  test "a subagent resumed by a second recovery while it runs" do
    m = __MODULE__

    cmds = [
      {:set, {:var, 1}, {:call, m, :start_run, [false]}},
      {:set, {:var, 2}, {:call, m, :add_work, [:native]}},
      {:set, {:var, 3}, {:call, m, :complete, []}},
      {:set, {:var, 4}, {:call, m, :start_run, [false]}},
      {:set, {:var, 5}, {:call, m, :stop_crashed, []}},
      {:set, {:var, 6}, {:call, m, :start_run, [false]}},
      {:set, {:var, 7}, {:call, m, :complete, []}},
      {:set, {:var, 8}, {:call, m, :start_run, [false]}},
      {:set, {:var, 9}, {:call, m, :refuse, []}},
      {:set, {:var, 10}, {:call, m, :fail_unrecorded, [[]]}},
      {:set, {:var, 11}, {:call, m, :recover, [:after_answer, :mid, [1]]}},
      {:set, {:var, 12}, {:call, m, :refuse, []}},
      {:set, {:var, 13}, {:call, m, :fail_unrecorded, [[]]}},
      {:set, {:var, 14}, {:call, m, :recover, [:during_try, :mid, [1]]}},
      {:set, {:var, 15}, {:call, m, :exit_runtime, [:crash]}}
    ]

    Process.flag(:trap_exit, true)
    start()
    {_history, _state, result} = run_commands(__MODULE__, cmds)
    stop()
    assert result == :ok
  end

  defp start do
    flush_traces()

    for key <- [:runs, :work, :runtime, :spawned, :due, :marked],
        do: Process.delete({__MODULE__, key})

    home = HalC2.Prop.scratch_home("turn-watch")
    Application.put_env(:hal_c2, :unrecorded_retry_ms, 1)
    Application.put_env(:hal_c2, :stream_hot_items, 1)

    HalC2.Prop.start_services([
      HalC2.Heir,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Prop.crashable(Effects),
      TurnWatch
    ])

    :erlang.trace(Process.whereis(TurnWatch), true, [:receive])
    seed([Orchestration.create("thread", @tid, %{"id" => @tid, "title" => "Watched"})])
  end

  defp stop do
    for pid <- Process.get({__MODULE__, :spawned}, []), do: Process.exit(pid, :kill)
    HalC2.Prop.stop_services()

    for key <- ~w(store_hook unrecorded_retry_ms stream_hot_items streams_hook abandon_hook)a,
        do: Application.delete_env(:hal_c2, key)

    flush_traces()
  end

  # --- model ---------------------------------------------------------------------

  # runs: each run by ordinal, the latest last, with its status (:running, :held while
  # its end waits on the store, :completed, :failed, :interrupted), its runtime, whether
  # its runtime went before the end recorded (`lost`) and the work the runtime ended
  # (`ended`). A run whose start is with the effects worker is :handed; one whose start
  # ends it is `starting`, and `stopped` if the user had asked for that.
  # work: each piece by id, with its run, kind and status. claimed: the runs TurnWatch
  # holds a runtime's claim for, and handed: those whose start it holds the effects
  # worker to. runtime: the live runtime, if any, numbered from 1 by `runtimes`.
  # stops: the runs whose agent left a Stop unanswered: `:watched` while its time may
  # still run, `:marked` once it was up with the run going.
  def initial_state,
    do: %{
      refusing: false,
      runtime: nil,
      runtimes: 0,
      runs: %{},
      work: %{},
      claimed: MapSet.new(),
      handed: MapSet.new(),
      stops: %{}
    }

  def command(state) do
    open =
      for {id, %{status: :running, kind: kind}} <- state.work, kind != :delegated, do: id

    driving = driving(state)
    watched = watched(state)

    frequency(
      [
        {if(active(state) == nil, do: 1, else: 3),
         {:call, __MODULE__, if(state.refusing, do: :accept, else: :refuse), []}},
        {1, {:call, __MODULE__, :restart_streams, []}},
        {if(active(state) == nil, do: 1, else: 2),
         {:call, __MODULE__, :restart_watch, [between(state, open)]}}
      ] ++
        if(stoppable?(state),
          do: [{3, {:call, __MODULE__, :ignore_stop, [oneof([1, 30])]}}],
          else: []
        ) ++
        if(due?(state),
          do: [{4, {:call, __MODULE__, :stop_due, [oneof([:up, :down])]}}],
          else: []
        ) ++
        if(active(state) == nil and not state.refusing,
          do: [{6, {:call, __MODULE__, :start_run, [boolean()]}}],
          else: []
        ) ++
        if(active(state) == nil,
          do: [
            {1, {:call, __MODULE__, :fail_start, [boolean()]}},
            {3, {:call, __MODULE__, :hand_start, []}}
          ],
          else: []
        ) ++
        [{1, {:call, __MODULE__, :crash_worker, [false]}}] ++
        if(handed?(state),
          do: [{4, {:call, __MODULE__, :crash_worker, [boolean()]}}],
          else: []
        ) ++
        if(handed?(state) and not state.refusing,
          do: [
            {3, {:call, __MODULE__, :take_start, []}},
            {4,
             {:call, __MODULE__, :race_start, [oneof([:start_first, :end_first]), integer(1, 3)]}}
          ],
          else: []
        ) ++
        case driving do
          :running ->
            if(state.refusing,
              do: [],
              else: [
                {4, {:call, __MODULE__, :add_work, [oneof(@kinds)]}},
                {if(earlier_work?(state), do: 4, else: 1), {:call, __MODULE__, :say, []}},
                {2, {:call, __MODULE__, :complete, []}},
                {1, {:call, __MODULE__, :stop_crashed, []}}
              ]
            ) ++
              if(not state.refusing and natives(state) != [],
                do: [
                  {if(ended_native?(state), do: 8, else: 1),
                   {:call, __MODULE__, :drop_resume, [oneof(natives(state))]}}
                ],
                else: []
              ) ++
              [
                {if(state.refusing, do: 4, else: 1),
                 {:call, __MODULE__, :fail_unrecorded, [ended(open)]}}
              ]

          # The store holds its first write to the thread there, which is to be the try's
          # and not a Stop's mark.
          :held when watched == nil ->
            [
              {10,
               {:call, __MODULE__, :recover,
                [
                  oneof([:during_try, :after_answer]),
                  oneof([false, true, :mid]),
                  resumable(state)
                ]}}
            ]

          :held ->
            []

          nil ->
            if(late_stop?(state), do: [{4, {:call, __MODULE__, :late_stop, []}}], else: [])
        end ++
        if(state.runtime != nil,
          do: [
            {if(earlier_work?(state), do: 3, else: 1),
             {:call, __MODULE__, :exit_runtime,
              [if(driving == :running, do: :crash, else: oneof([:crash, :normal]))]}}
          ],
          else: []
        )
    )
  end

  # What happens while the watch is down: nothing, its runtime crashes, or that hands over
  # its run's end, or the effects worker crashes with a start.
  defp between(state, open) do
    oneof(
      [:nothing] ++
        if(state.runtime != nil, do: [:crash], else: []) ++
        if(driving(state) == :running, do: [{:fail, ended(open)}], else: []) ++
        if(handed?(state), do: [:crash_worker], else: [])
    )
  end

  defp ended([]), do: []
  defp ended(open), do: let(ids <- resize(3, list(oneof(open))), do: Enum.uniq(ids))

  # Provider subagents the next run can resume once the held end records: those an
  # earlier end failed, and those that end fails, its own run's among them.
  defp resumable(state), do: state |> natives() |> ended()

  # A run before the one in progress left work running, which the runtime's end takes.
  defp earlier_work?(state) do
    ordinal = map_size(state.runs)

    active(state) != nil and
      Enum.any?(state.work, fn {_, piece} ->
        piece.run < ordinal and piece.status == :running and piece.kind != :delegated
      end)
  end

  # A dropped resume shows once what ended the subagent is over: nothing ends it again.
  defp ended_native?(state), do: Enum.any?(natives(state), &(state.work[&1].status == :failed))

  defp natives(state), do: for({id, %{kind: :native}} <- state.work, do: id)

  # The run in progress lost its runtime while the store refused its end.
  defp late_stop?(state),
    do: state.refusing and match?(%{status: :held, lost: true}, active(state))

  # The run in progress has no Stop yet, and a store that would take one.
  defp stoppable?(state),
    do:
      not state.refusing and driving(state) == :running and
        not is_map_key(state.stops, map_size(state.runs))

  # The run in progress goes on past a Stop whose time may still run.
  defp due?(state), do: not state.refusing and watched(state) != nil

  defp watched(state) do
    ordinal = map_size(state.runs)
    if active(state) && state.stops[ordinal] == :watched, do: ordinal
  end

  # The start of the run in progress is with the effects worker.
  defp handed?(state), do: match?(%{status: :handed}, active(state))

  # The thread's run in progress, the latest: starting, running, or its end held.
  defp active(state) do
    case state.runs[map_size(state.runs)] do
      %{status: status} = run when status in [:handed, :running, :held] -> run
      _ -> nil
    end
  end

  # How the live runtime drives the run in progress, if it does.
  defp driving(state) do
    case active(state) do
      %{runtime: runtime, status: status} when runtime == state.runtime -> status
      _ -> nil
    end
  end

  def precondition(state, {:call, _, :start_run, [_delayed]}),
    do: active(state) == nil and not state.refusing

  def precondition(state, {:call, _, :fail_start, [_answered]}), do: active(state) == nil
  def precondition(state, {:call, _, :hand_start, []}), do: active(state) == nil

  def precondition(state, {:call, _, :crash_worker, [stopped?]}),
    do: not stopped? or handed?(state)

  def precondition(state, {:call, _, :take_start, []}), do: handed?(state) and not state.refusing

  def precondition(state, {:call, _, :race_start, [_order, _nth]}),
    do: handed?(state) and not state.refusing

  def precondition(state, {:call, _, cmd, _})
      when cmd in [:add_work, :say, :complete, :stop_crashed],
      do: not state.refusing and driving(state) == :running

  def precondition(state, {:call, _, :fail_unrecorded, [ended]}),
    do:
      driving(state) == :running and
        Enum.all?(
          ended,
          &match?(%{status: :running, kind: kind} when kind != :delegated, state.work[&1])
        )

  def precondition(state, {:call, _, :recover, [_at, _next, resumed]}),
    do:
      state.refusing and state.runtime != nil and driving(state) == :held and
        watched(state) == nil and
        Enum.all?(resumed, &match?(%{kind: :native}, state.work[&1]))

  def precondition(state, {:call, _, :drop_resume, [id]}),
    do:
      not state.refusing and driving(state) == :running and
        match?(%{kind: :native}, state.work[id])

  def precondition(state, {:call, _, :late_stop, []}),
    do: late_stop?(state) and driving(state) == nil

  def precondition(state, {:call, _, :exit_runtime, [reason]}),
    do: state.runtime != nil and (reason == :crash or driving(state) != :running)

  def precondition(_state, {:call, _, :restart_streams, []}), do: true
  def precondition(_state, {:call, _, :restart_watch, [:nothing]}), do: true
  def precondition(state, {:call, _, :restart_watch, [:crash]}), do: state.runtime != nil
  def precondition(state, {:call, _, :restart_watch, [:crash_worker]}), do: handed?(state)

  def precondition(state, {:call, mod, :restart_watch, [{:fail, ended}]}),
    do: precondition(state, {:call, mod, :fail_unrecorded, [ended]})

  def precondition(state, {:call, _, :ignore_stop, [_after_ms]}), do: stoppable?(state)
  def precondition(state, {:call, _, :stop_due, [_streams]}), do: due?(state)
  def precondition(state, {:call, _, :refuse, []}), do: not state.refusing
  def precondition(state, {:call, _, :accept, []}), do: state.refusing

  def next_state(state, _result, {:call, _, :refuse, []}), do: %{state | refusing: true}

  def next_state(state, _result, {:call, _, :accept, []}) do
    held = for {ordinal, %{status: :held}} <- state.runs, do: ordinal
    Enum.reduce(held, %{state | refusing: false}, &recorded(&2, &1))
  end

  def next_state(state, _result, {:call, _, :restart_streams, []}), do: state
  def next_state(state, _result, {:call, _, :restart_watch, [:nothing]}), do: state

  def next_state(state, result, {:call, mod, :restart_watch, [:crash]}),
    do: next_state(state, result, {:call, mod, :exit_runtime, [:crash]})

  def next_state(state, result, {:call, mod, :restart_watch, [:crash_worker]}),
    do: next_state(state, result, {:call, mod, :crash_worker, [false]})

  def next_state(state, result, {:call, mod, :restart_watch, [{:fail, ended}]}),
    do: next_state(state, result, {:call, mod, :fail_unrecorded, [ended]})

  def next_state(state, _result, {:call, _, :say, []}), do: state
  def next_state(state, _result, {:call, _, :drop_resume, [_id]}), do: state

  def next_state(state, _result, {:call, _, :ignore_stop, [_after_ms]}),
    do: put_in(state.stops[map_size(state.runs)], :watched)

  def next_state(state, _result, {:call, _, :stop_due, [_streams]}),
    do: put_in(state.stops[map_size(state.runs)], :marked)

  def next_state(state, _result, {:call, _, :start_run, [_delayed]}),
    do: taken(state, map_size(state.runs) + 1)

  # The start's end waits on the store, held by no runtime.
  def next_state(state, _result, {:call, _, :fail_start, [answered?]}) do
    ordinal = map_size(state.runs) + 1
    run = %{status: :held, runtime: nil, lost: false, ended: MapSet.new(), starting: true}
    state = put_in(state.runs[ordinal], run)
    state = if answered?, do: state, else: update_in(state.handed, &MapSet.put(&1, ordinal))
    if state.refusing, do: state, else: recorded(state, ordinal)
  end

  def next_state(state, _result, {:call, _, :hand_start, []}) do
    ordinal = map_size(state.runs) + 1
    run = %{status: :handed, runtime: :worker, lost: false, ended: MapSet.new()}
    %{state | runs: Map.put(state.runs, ordinal, run), handed: MapSet.put(state.handed, ordinal)}
  end

  # Only a start still with the worker ends with it: one a runtime took goes on, and one
  # whose end was handed over keeps that end.
  def next_state(state, _result, {:call, _, :crash_worker, [stopped?]}) do
    ordinal = map_size(state.runs)
    handed? = handed?(state)
    state = %{state | handed: MapSet.new()}

    if handed? do
      lost = %{status: :held, runtime: nil, starting: true, stopped: stopped?}
      state = update_in(state.runs[ordinal], &Map.merge(&1, lost))
      if state.refusing, do: state, else: recorded(state, ordinal)
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :take_start, []}),
    do: taken(state, map_size(state.runs))

  def next_state(state, _result, {:call, _, :race_start, [:start_first, _nth]}),
    do: taken(state, map_size(state.runs))

  # The runtime lives on, with no run.
  def next_state(state, _result, {:call, mod, :race_start, [:end_first, _nth]}) do
    {runtime, runtimes} = live_runtime(state)
    state = %{state | runtime: runtime, runtimes: runtimes}
    next_state(state, nil, {:call, mod, :crash_worker, [false]})
  end

  def next_state(state, _result, {:call, _, :add_work, [kind]}) do
    piece = %{run: map_size(state.runs), kind: kind, status: :running}
    put_in(state.work[map_size(state.work) + 1], piece)
  end

  def next_state(state, _result, {:call, _, :complete, []}) do
    ordinal = map_size(state.runs)
    state = put_in(state.runs[ordinal].status, :completed)
    %{state | claimed: MapSet.delete(state.claimed, ordinal)}
  end

  def next_state(state, _result, {:call, _, :fail_unrecorded, [ended]}) do
    ordinal = map_size(state.runs)

    state =
      update_in(state.runs[ordinal], &%{&1 | status: :held, ended: MapSet.new(ended)})

    if state.refusing, do: state, else: recorded(state, ordinal)
  end

  # TurnWatch's end of the crashed runtime settles the subagents' threads first, so it
  # ends the run, as on a crash alone.
  def next_state(state, result, {:call, mod, :stop_crashed, []}),
    do: next_state(state, result, {:call, mod, :exit_runtime, [:crash]})

  def next_state(state, _result, {:call, _, :exit_runtime, [reason]}) do
    ordinal = map_size(state.runs)
    driving = driving(state)
    state = %{state | runtime: nil}

    if driving == :held or (driving == :running and reason == :crash) do
      state = %{
        state
        | runs: Map.update!(state.runs, ordinal, &%{&1 | status: :held, lost: true}),
          claimed: MapSet.delete(state.claimed, ordinal)
      }

      if state.refusing, do: state, else: recorded(state, ordinal)
    else
      state
    end
  end

  # The Stop ends the run as the try the store refused chose: failed.
  def next_state(state, result, {:call, mod, :late_stop, []}),
    do: next_state(state, result, {:call, mod, :accept, []})

  # A subagent the next run resumed is that run's runtime's, whether it resumed it
  # during the try or after it.
  def next_state(state, _result, {:call, _, :recover, [_at, next?, resumed]}) do
    ordinal = map_size(state.runs)
    state = put_in(state.runs[ordinal].lost, true)
    state = recorded(%{state | refusing: false, runtime: nil}, ordinal)

    if next? != false do
      state = next_state(state, nil, {:call, __MODULE__, :start_run, [false]})

      state =
        Enum.reduce(@kinds, state, fn kind, state ->
          next_state(state, nil, {:call, __MODULE__, :add_work, [kind]})
        end)

      Enum.reduce(resumed, state, fn id, state ->
        update_in(state.work[id], &%{&1 | status: :running, run: ordinal + 1})
      end)
    else
      state
    end
  end

  # The live runtime, a new one if none lives, drives run `ordinal`.
  defp taken(state, ordinal) do
    {runtime, runtimes} = live_runtime(state)
    run = %{status: :running, runtime: runtime, lost: false, ended: MapSet.new()}

    %{
      state
      | runs: Map.put(state.runs, ordinal, run),
        runtime: runtime,
        runtimes: runtimes,
        claimed: MapSet.put(state.claimed, ordinal),
        handed: MapSet.delete(state.handed, ordinal)
    }
  end

  defp live_runtime(%{runtime: nil, runtimes: runtimes}), do: {runtimes + 1, runtimes + 1}
  defp live_runtime(%{runtime: runtime, runtimes: runtimes}), do: {runtime, runtimes}

  # Run `ordinal`'s end records: the run fails, and so does the work its runtime ended;
  # a runtime that went first takes with it the work it kept running, its run's and its
  # instance's earlier runs', but not a delegated task.
  defp recorded(state, ordinal) do
    run = state.runs[ordinal]
    status = if run[:stopped], do: :interrupted, else: :failed

    work =
      Map.new(state.work, fn {id, piece} ->
        fails? =
          piece.status == :running and piece.kind != :delegated and
            (id in run.ended or (run.lost and piece.run <= ordinal))

        {id, if(fails?, do: %{piece | status: :failed}, else: piece)}
      end)

    %{
      state
      | runs: Map.put(state.runs, ordinal, %{run | status: status}),
        work: work,
        claimed: MapSet.delete(state.claimed, ordinal),
        handed: MapSet.delete(state.handed, ordinal)
    }
  end

  # And the work in the run's subagents' threads ended as the run did.
  def postcondition(state, {:call, _, :stop_crashed, []}, {observed, children}),
    do:
      postcondition(state, {:call, __MODULE__, :exit_runtime, [:crash]}, observed) and
        (Enum.all?(children, &(&1 == "failed")) or
           (IO.puts("the subagents' threads read #{inspect(children)}") && false))

  # And the work in each subagent's thread reads as the subagent does.
  def postcondition(state, {:call, _, :late_stop, []} = call, {observed, children}),
    do:
      postcondition(state, {:call, __MODULE__, :accept, []}, observed) and
        children?(next_state(state, nil, call), children)

  def postcondition(state, {:call, _, cmd, _} = call, {observed, children})
      when cmd in [:recover, :drop_resume],
      do:
        postcondition(state, call, observed) and children?(next_state(state, nil, call), children)

  def postcondition(state, call, observed) do
    next = next_state(state, nil, call)
    expected = expected(next)
    {unanswered, observed} = Map.pop!(observed, :unanswered)

    (observed == expected and unanswered?(next, unanswered)) or
      (IO.puts(
         "expected #{inspect(expected, pretty: true)}\nobserved #{inspect(observed, pretty: true)}"
       ) &&
         false)
  end

  # The Stops marked unanswered. One whose time may still run can read either way.
  defp unanswered?(state, unanswered) do
    marked = for {ordinal, :marked} <- state.stops, into: MapSet.new(), do: run_id(ordinal)
    stopped = for {ordinal, _} <- state.stops, into: MapSet.new(), do: run_id(ordinal)

    (MapSet.subset?(marked, unanswered) and MapSet.subset?(unanswered, stopped)) or
      (IO.puts(
         "marked unanswered: #{inspect(unanswered)}, not #{inspect(marked)} of #{inspect(stopped)}"
       ) && false)
  end

  defp children?(state, children) do
    expected =
      for {id, %{kind: :native, status: status}} <- state.work,
          into: %{},
          do: {id, Atom.to_string(status)}

    children == expected or
      (IO.puts("the subagents' threads read #{inspect(children)}, not #{inspect(expected)}") &&
         false)
  end

  # What the thread and TurnWatch show for `state`.
  defp expected(state) do
    runs =
      Map.new(state.runs, fn {ordinal, run} ->
        status =
          cond do
            run.status == :handed or (run.status == :held and run[:starting] == true) ->
              "starting"

            run.status == :held ->
              "running"

            true ->
              Atom.to_string(run.status)
          end

        {run_id(ordinal), status}
      end)

    start_failures =
      for {ordinal, %{status: :failed, starting: true}} <- state.runs,
          into: %{},
          do: {run_id(ordinal), 1}

    entities =
      for {id, piece} <- state.work,
          key <- entities(id, piece.kind),
          into: %{},
          do: {key, Atom.to_string(piece.status)}

    driven =
      Map.new(state.runs, fn {ordinal, run} ->
        {run_id(ordinal), run.status == :held or ordinal in state.claimed}
      end)

    claimed = MapSet.new(state.claimed, &run_id/1)
    handed = MapSet.new(state.handed, &run_id/1)

    %{
      runs: runs,
      entities: entities,
      driven: driven,
      claimed: claimed,
      handed: handed,
      monitors: MapSet.size(claimed) + MapSet.size(handed),
      start_failures: start_failures
    }
  end

  # --- commands ------------------------------------------------------------------

  # The commands number runs and work in the order they come, as the model does, so a
  # shrunk case drops steps without renumbering the rest.

  def refuse do
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :refuse_thread, []})
    observe()
  end

  def accept do
    Application.delete_env(:hal_c2, :store_hook)
    drain()
    observe()
  end

  # The streams restart alone, as `HalC2.Supervisor` restarts a child: the watch and the
  # runtime go on.
  def restart_streams do
    :ok = HalC2.Prop.restart_service(HalC2.Streams)
    drain()
    observe()
  end

  # The watch crashes, with what it had not handled in its mailbox, and its supervisor
  # starts it again. A try it left running is over first: it would hold the store's next
  # write, which the steps after take for the new watch's.
  def restart_watch(between) do
    watch = Process.whereis(TurnWatch)
    :ok = :sys.suspend(watch)

    held = watch_state(watch)
    stops = Map.keys(held.stops)

    for {run, %{trying: true}} <- held.pending,
        do: await_trace(watch, &match?({:attempted, ^run, _}, &1))

    :ok =
      HalC2.Prop.restart_service(TurnWatch, fn ->
        case between do
          :nothing -> :ok
          :crash -> stop_runtime(Process.get({__MODULE__, :runtime}), :crash)
          :crash_worker -> :ok = HalC2.Prop.crash_service(Effects)
          {:fail, ended} -> hand_over(ended)
        end
      end)

    # What it heard of the Stops, before the next one's messages.
    delivered = :erlang.trace_delivered(watch)
    receive do: ({:trace_delivered, ^watch, ^delivered} -> :ok)
    note_traces(watch)
    watch = Process.whereis(TurnWatch)
    :erlang.trace(watch, true, [:receive])
    # One due before the trace began may be marked already.
    marked = for {_, run} = stop <- stops, not is_map_key(watch_state(watch).stops, stop), do: run
    Process.put({__MODULE__, :marked}, marked ++ noted(:marked))
    drain()
    observe()
  end

  # The run says enough for memory to hold no run before it.
  def say do
    run = run_id(latest())

    seed(
      for _ <- 1..3 do
        ordinal = 2_000 + System.unique_integer([:positive, :monotonic])
        id = "said-#{ordinal}"

        Orchestration.create("turn-item", id, %{
          "id" => id,
          "runId" => run,
          "type" => "assistant_message",
          "status" => "completed",
          "ordinal" => ordinal
        })
      end
    )

    observe()
  end

  # The run resumes subagent `id`, an earlier run's or its own, and the store takes nothing
  # the run says from then on (`HalC2.Streams.unrecorded/2`): the resume is dropped.
  def drop_resume(id) do
    HalC2.Streams.unrecorded(@tid, fn -> resume(id, latest()) end)
    HalC2.Streams.forget_unrecorded()
    {observe(), children()}
  end

  # The user stops the run, and its agent, which has `after_ms` to answer, goes on: the
  # Stop's request is recorded and watched (`Orchestration.watch_stop/3`).
  def ignore_stop(after_ms) do
    run = run_id(latest())
    request_stop(run)
    :ok = TurnWatch.watch_stop(@tid, run, after_ms)
    observe()
  end

  defp request_stop(run) do
    id = stop_id(run)

    seed([
      Orchestration.create("turn-item", id, %{
        "id" => id,
        "runId" => run,
        "type" => "run_interrupt_request",
        "status" => "completed",
        "ordinal" => 1_000 + latest()
      })
    ])
  end

  # The time of the run's Stop is up, with the streams up, or down when it comes unless
  # it came before.
  def stop_due(streams) do
    run = run_id(latest())
    watch = Process.whereis(TurnWatch)

    if streams == :down,
      do: :ok = HalC2.Prop.restart_service(HalC2.Streams, fn -> await_noted(watch, :due, run) end)

    await_noted(watch, :marked, run)
    observe()
  end

  # The store takes writes again, and a Stop that took the run for undriven before
  # (`TurnWriter.abandon/5` as `Orchestration.interrupt_undriven/2` calls it) ends it
  # ahead of TurnWatch's next try, which waits on the run's lock the test holds. The
  # try the store refused had ended the work in the subagents' threads.
  def late_stop do
    run = run_id(latest())
    lock = {{TurnWriter, :abandon, run}, self()}
    true = :global.set_lock(lock, [node()])
    Application.delete_env(:hal_c2, :store_hook)
    # The Stop takes the lock the test holds, and releases it.
    :ok = TurnWriter.abandon(@tid, run, "interrupted", nil)
    :global.del_lock(lock, [node()])
    drain()
    {observe(), children()}
  end

  # The live runtime starts the next run and claims it, a new runtime if none lives.
  # `delayed` holds the watch until the claim waits in its queue: the claim returns only
  # once the watch has it (#3526).
  def start_run(delayed) do
    ordinal = new_run()
    watch = Process.whereis(TurnWatch)
    if delayed, do: :sys.suspend(watch)
    claim = runtime() |> ask(fn -> TurnWatch.claim(@tid, run_id(ordinal)) end)

    if delayed do
      await_trace(watch, &match?({:"$gen_call", _, {:posted, _, {:claim, _, @tid, _}}}, &1))

      receive do: ({^claim, _} -> raise("the claim returned before the watch had it")),
              after: (0 -> :ok)

      :sys.resume(watch)
    end

    :ok = answer(claim)
    observe()
  end

  # A turn start failed its last try with nothing recorded, the store perhaps refusing:
  # the effects worker hands the end of the run, still starting, to TurnWatch
  # (`Orchestration.start_or_hand_over/3`), and then answers whoever asked for the
  # start, unless it is to crash first.
  def fail_start(answered?) do
    run = new_start()

    TurnWatch.unrecorded(@tid, run, %{
      at: Entities.now(),
      failure: TurnWriter.start_failure(nil, :closed),
      provider_turn: nil
    })

    if answered?, do: TurnWatch.start_answered(run)
    drain()
    observe()
  end

  # The start of the next run is with the effects worker (`Orchestration.watched_start/2`).
  def hand_start do
    new_start()
    observe()
  end

  # The effects worker crashes and is started again, with a start of its own, which the
  # user asked to stop just before when `stopped?`, or with none.
  def crash_worker(stopped?) do
    if stopped?, do: past_refusal(fn -> request_stop(run_id(latest())) end)
    watch = Process.whereis(TurnWatch)
    worker = Process.whereis(Effects)
    watched? = Enum.any?(watch_state(watch).claims, fn {_, claim} -> elem(claim, 1) == worker end)
    :ok = HalC2.Prop.crash_service(Effects)
    if watched?, do: await_down(watch, worker)
    drain()
    observe()
  end

  # The start reaches the runtime, which claims the run and starts it, and the worker
  # answers.
  def take_start do
    run = run_id(latest())
    :ok = in_runtime(fn -> TurnWatch.claim(@tid, run) end)
    :ok = in_runtime(fn -> commit_started(run) end)
    TurnWatch.start_answered(run)
    observe()
  end

  # The start reaches the runtime as the worker crashes: TurnWatch's try at ending the
  # run holds at its `nth` use of the thread, the last being the end's own commit, while
  # the runtime claims the run. Whichever of the two commits first has the run.
  def race_start(order, nth) do
    run = run_id(latest())
    watch = Process.whereis(TurnWatch)
    worker = Process.whereis(Effects)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold_nth, [self(), watch, nth]})
    :ok = HalC2.Prop.crash_service(Effects)
    await_down(watch, worker)

    held =
      receive do
        {:held_try, try} -> try
      after
        @wait_ms -> raise "no try at ending #{run} came to its use #{nth} of the thread"
      end

    Application.delete_env(:hal_c2, :streams_hook)
    :ok = in_runtime(fn -> TurnWatch.claim(@tid, run) end)
    if order == :start_first, do: :ok = in_runtime(fn -> commit_started(run) end)
    send(held, :go)
    await_trace(watch, &match?({:attempted, ^run, :ok}, &1))
    if order == :end_first, do: :ended = in_runtime(fn -> commit_started(run) end)
    drain()
    observe()
  end

  # TurnWatch's try waits for the test's go at its `nth` use of the thread.
  def hold_nth(test, watch, nth, :ensured, @tid) do
    if Process.get(:"$callers") == [watch] do
      seen = Process.get({__MODULE__, :seen}, 0) + 1
      Process.put({__MODULE__, :seen}, seen)

      if seen == nth do
        send(test, {:held_try, self()})
        receive do: (:go -> :ok)
      end
    end

    :ok
  end

  def hold_nth(_test, _watch, _nth, _stage, _stream_id), do: :ok

  # As a runtime marks the turn it took started (`TurnWriter.started/1`).
  defp commit_started(run) do
    TurnWriter.commit_active(%{thread_id: @tid}, run, fn stream ->
      started = %{"status" => "running", "startedAt" => Entities.now()}
      [Orchestration.upsert(stream, "run", run, &Map.merge(&1, started))]
    end)
  end

  def add_work(kind) do
    id = new_work(kind)
    seed(work(id, latest(), kind))
    child_thread(id, kind)
    observe()
  end

  # The live runtime crashes and the run is stopped (`TurnWriter.abandon/5` as
  # `Orchestration.interrupt_undriven/2` calls it, the runtime gone) while TurnWatch's
  # try at ending it holds after the subagents' threads, if it settles any. The Stop
  # waits for that end, or ends the run itself.
  def stop_crashed do
    watch = Process.whereis(TurnWatch)
    pid = Process.get({__MODULE__, :runtime})
    run = run_id(latest())
    test = self()
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold_try, [test, watch]})
    Application.put_env(:hal_c2, :abandon_hook, {__MODULE__, :waiting, [test]})
    stop_runtime(pid, :crash)
    await_down(watch, pid)

    held =
      receive do
        {:held_try, try} -> try
        {:trace, ^watch, :receive, {:attempted, ^run, _}} -> nil
      after
        @wait_ms -> raise "no try at ending #{run}"
      end

    spawn_link(fn ->
      send(test, {:stopped, TurnWriter.abandon(@tid, run, "interrupted", nil)})
    end)

    receive do
      {:waiting, ^run} -> :ok
      {:stopped, :ok} -> send(test, {:stopped, :ok})
    after
      @wait_ms -> raise "the Stop neither waited nor ended #{run}"
    end

    if held, do: send(held, :go)

    receive do
      {:stopped, :ok} -> :ok
    after
      @wait_ms -> raise "the Stop of #{run} never ended"
    end

    for key <- ~w(streams_hook abandon_hook)a, do: Application.delete_env(:hal_c2, key)
    if held, do: await_trace(watch, &match?({:attempted, ^run, _}, &1))
    drain()

    children =
      for {id, :native} <- Process.get({__MODULE__, :work}, %{}),
          HalC2.Streams.state(@tid)
          |> StreamState.get("subagent")
          |> get_in(["sub-#{id}", "runId"]) ==
            run,
          do:
            HalC2.Streams.state(child_id(id))
            |> StreamState.get("turn-item")
            |> get_in([child_item(id), "status"])

    {observe(), children}
  end

  # TurnWatch's try waits for the test's go at its first use of the thread after a
  # subagent's thread.
  def hold_try(test, watch, :ensured, stream_id) do
    # The try itself, not the tasks its end starts.
    if Process.get(:"$callers") == [watch] do
      cond do
        stream_id != @tid ->
          Process.put({__MODULE__, :child_seen}, true)

        Process.get({__MODULE__, :child_seen}, false) and
            Process.put({__MODULE__, :held}, true) == nil ->
          send(test, {:held_try, self()})
          receive do: (:go -> :ok)

        true ->
          :ok
      end
    end

    :ok
  end

  def hold_try(_test, _watch, _stage, _stream_id), do: :ok

  # TurnWatch's try waits for the test's go at its first use of a subagent's thread.
  def hold_child(test, watch, :ensured, stream_id) do
    if Process.get(:"$callers") == [watch] and stream_id != @tid and
         Process.put({__MODULE__, :held}, true) == nil do
      send(test, {:held_child, self()})
      receive do: (:go -> :ok)
    end

    :ok
  end

  def hold_child(_test, _watch, _stage, _stream_id), do: :ok

  def waiting(test, run_id), do: send(test, {:waiting, run_id})

  # The runtime records its run completed and releases it, its work left running.
  def complete do
    run = run_id(latest())

    HalC2.Streams.transact(@tid, :thread, fn stream ->
      {[Orchestration.upsert(stream, "run", run, &Map.put(&1, "status", "completed"))], :ok}
    end)

    TurnWatch.release(run)
    drain()
    observe()
  end

  # The runtime hands over the end of its run, which the store did not record, with
  # the work it ended (`TurnWriter.finish/3`).
  def fail_unrecorded(ended) do
    hand_over(ended)
    drain()
    observe()
  end

  defp hand_over(ended) do
    work = Process.get({__MODULE__, :work})

    TurnWatch.unrecorded(@tid, run_id(latest()), %{
      at: Entities.now(),
      failure: "The turn could not be saved",
      provider_turn: nil,
      ended: ended |> Enum.flat_map(&entities(&1, work[&1])) |> MapSet.new()
    })
  end

  def exit_runtime(reason) do
    pid = Process.get({__MODULE__, :runtime})
    watch = Process.whereis(TurnWatch)

    watched? =
      Enum.any?(watch_state(watch).claims, fn {_, claim} -> elem(claim, 1) == pid end)

    stop_runtime(pid, reason)
    if watched?, do: await_down(watch, pid)
    drain()
    observe()
  end

  # The store takes the thread's writes again while the runtime of the held run goes:
  # during the try that records the run, or after that try recorded it and before
  # TurnWatch heard its answer. `next?` starts the thread's next run on a new runtime,
  # with one piece of each kind of work, between that answer and TurnWatch hearing it,
  # and resumes the `resumed` provider subagents earlier runs started
  # (`NativeSubagent.resume/3`), each running a command again in its own thread. With
  # `:mid` the next run starts and resumes them during the try instead, as the try
  # first comes to a subagent's thread, after it read the thread's subagents (review
  # of #1398).
  def recover(at, next?, resumed) do
    watch = Process.whereis(TurnWatch)
    pid = Process.get({__MODULE__, :runtime})
    run = run_id(latest())
    gate = make_ref()
    hold = {__MODULE__, :hold_once, [self(), gate]}
    Application.put_env(:hal_c2, :store_hook, hold)

    if next? == :mid,
      do: Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold_child, [self(), watch]})

    send(watch, {:retry, run})

    {store, resumer} =
      receive do
        {:held, ^gate, store} ->
          {store, nil}

        {:held_child, try} ->
          # The test's own writes go by the store's hold.
          Application.delete_env(:hal_c2, :streams_hook)
          Application.delete_env(:hal_c2, :store_hook)
          ordinal = new_run()
          for id <- resumed, do: resume(id, ordinal)
          Application.put_env(:hal_c2, :store_hook, hold)
          send(try, :go)

          receive do
            {:held, ^gate, store} -> {store, ordinal}
          after
            @wait_ms -> raise "no try at recording #{run}"
          end
      after
        @wait_ms -> raise "no try at recording #{run}"
      end

    Application.delete_env(:hal_c2, :streams_hook)

    if at == :during_try do
      stop_runtime(pid, :crash)
      await_down(watch, pid)
    end

    :sys.suspend(watch)
    Application.delete_env(:hal_c2, :store_hook)
    send(store, {:go, gate})
    await_trace(watch, &match?({:attempted, ^run, :ok}, &1))
    if at == :after_answer, do: stop_runtime(pid, :crash)

    claim =
      if next? != false do
        ordinal = resumer || new_run()
        ids = Enum.map(@kinds, &{new_work(&1), &1})
        seed(Enum.flat_map(ids, fn {id, kind} -> work(id, ordinal, kind) end))
        for {id, kind} <- ids, do: child_thread(id, kind)
        unless resumer, do: for(id <- resumed, do: resume(id, ordinal))
        runtime() |> ask(fn -> TurnWatch.claim(@tid, run_id(ordinal)) end)
      end

    :sys.resume(watch)
    drain()
    if claim, do: :ok = answer(claim)
    {observe(), children()}
  end

  # --- the store -----------------------------------------------------------------

  # The store refuses the thread's writes, as a full disk does.
  def refuse_thread(:append_change, @tid) do
    if self() == Process.whereis(HalC2.Store), do: raise("the disk is full"), else: :ok
  end

  def refuse_thread(_stage, _stream_id), do: :ok

  # The store's first write to the thread waits for the test's go.
  def hold_once(test, gate, :append_change, @tid) do
    if self() == Process.whereis(HalC2.Store) and Process.put({:held, gate}, true) == nil do
      send(test, {:held, gate, self()})

      receive do
        {:go, ^gate} -> :ok
      end
    end

    :ok
  end

  def hold_once(_test, _gate, _stage, _stream_id), do: :ok

  # --- helpers -------------------------------------------------------------------

  defp run_id(ordinal), do: "run-#{ordinal}"

  defp run(ordinal, status),
    do: %{
      "id" => run_id(ordinal),
      "threadId" => @tid,
      "status" => status,
      "ordinal" => ordinal,
      "providerInstanceId" => @instance,
      "rootNodeId" => "node-root-#{ordinal}"
    }

  defp stop_id(run), do: "turn-item:run:#{run}:signal:interrupt-request"

  # The entities of a piece of work, as `{kind, id}`.
  defp entities(id, :native),
    do: [
      {"subagent", "sub-#{id}"},
      {"node", "sub-#{id}"},
      {"turn-item", "turn-item:subagent:sub-#{id}"}
    ]

  defp entities(id, :command), do: [{"turn-item", "item-#{id}"}, {"node", "node-item-#{id}"}]

  defp entities(id, :delegated),
    do: [{"subagent", "del-#{id}"}, {"node", "del-#{id}"}, {"turn-item", "turn-item:del-#{id}"}]

  defp work(id, ordinal, kind) do
    run = run_id(ordinal)
    open = %{"runId" => run, "status" => "running"}

    case kind do
      :native ->
        [
          {"subagent", "sub-#{id}",
           Map.merge(open, %{"origin" => "provider_native", "childThreadId" => child_id(id)})},
          {"node", "sub-#{id}", open},
          {"turn-item", "turn-item:subagent:sub-#{id}",
           Map.merge(open, %{"type" => "subagent", "nodeId" => "sub-#{id}"})}
        ]

      :command ->
        [
          {"turn-item", "item-#{id}",
           Map.merge(open, %{"type" => "command_execution", "nodeId" => "node-item-#{id}"})},
          {"node", "node-item-#{id}", open}
        ]

      :delegated ->
        [
          {"subagent", "del-#{id}", Map.put(open, "origin", "app_owned")},
          {"node", "del-#{id}", open},
          {"turn-item", "turn-item:del-#{id}",
           Map.merge(open, %{"type" => "subagent", "nodeId" => "del-#{id}"})}
        ]
    end
    # Turn-items carry their place in the thread, as every recorded one does.
    |> Enum.map(fn
      {"turn-item", item, entity} ->
        Orchestration.create(
          "turn-item",
          item,
          Map.merge(entity, %{"id" => item, "ordinal" => id})
        )

      {kind, id, entity} ->
        Orchestration.create(kind, id, Map.put(entity, "id", id))
    end)
  end

  # A provider subagent's own thread, a command of its running.
  defp child_thread(id, :native) do
    item = %{
      "id" => child_item(id),
      "status" => "running",
      "type" => "command_execution",
      "ordinal" => 1
    }

    :ok =
      HalC2.Streams.transact(child_id(id), :thread, fn _stream ->
        {[
           Orchestration.create("thread", child_id(id), %{"id" => child_id(id), "title" => "Sub"}),
           Orchestration.create("turn-item", child_item(id), item)
         ], :ok}
      end)
  end

  defp child_thread(_id, _kind), do: :ok

  defp resume(id, ordinal) do
    entity = StreamState.get(HalC2.Streams.state(@tid), "subagent")["sub-#{id}"]
    entity = Map.put(entity, "threadId", @tid)
    HalC2.Orchestration.NativeSubagent.resume(%{run: run_id(ordinal)}, entity, "go on")
    item = &Map.merge(&1, %{"status" => "running", "completedAt" => nil})

    # A second recovery can resume a subagent whose item is already running: upsert
    # then has nothing to write.
    :ok =
      HalC2.Streams.transact(child_id(id), :thread, fn stream ->
        {List.wrap(Orchestration.upsert(stream, "turn-item", child_item(id), item)), :ok}
      end)
  end

  defp child_id(id), do: "child-#{id}"
  defp child_item(id), do: "child-item-#{id}"

  # The next run, created running or starting.
  defp new_run(status \\ "running") do
    ordinal = latest() + 1
    Process.put({__MODULE__, :runs}, ordinal)
    seed([Orchestration.create("run", run_id(ordinal), run(ordinal, status))])
    ordinal
  end

  # The next run, starting, which TurnWatch hears the effects worker is about to get. Its
  # message was accepted before the store refused anything.
  defp new_start do
    run = run_id(past_refusal(fn -> new_run("starting") end))
    :ok = TurnWatch.starting(@tid, run)
    run
  end

  defp past_refusal(fun) do
    hook = Application.get_env(:hal_c2, :store_hook)
    Application.delete_env(:hal_c2, :store_hook)
    result = fun.()
    if hook, do: Application.put_env(:hal_c2, :store_hook, hook)
    result
  end

  defp latest, do: Process.get({__MODULE__, :runs}, 0)

  # The next piece of work's id.
  defp new_work(kind) do
    work = Process.get({__MODULE__, :work}, %{})
    id = map_size(work) + 1
    Process.put({__MODULE__, :work}, Map.put(work, id, kind))
    id
  end

  defp seed(changes),
    do: :ok = HalC2.Streams.transact(@tid, :thread, fn _stream -> {changes, :ok} end)

  defp observe do
    stream = HalC2.Streams.state(@tid)
    watch = Process.whereis(TurnWatch)
    claims = watch_state(watch).claims
    {handed, claims} = Enum.split_with(claims, fn {_, claim} -> tuple_size(claim) == 4 end)
    # The runtimes and the worker it watches; it also monitors its tries at marking a Stop.
    {:monitors, monitors} = Process.info(watch, :monitors)
    watched = [Process.whereis(Effects) | Process.get({__MODULE__, :spawned}, [])]

    runs = for {id, run} <- StreamState.get(stream, "run"), into: %{}, do: {id, run["status"]}

    # With what left memory.
    all = for kind <- ~w(subagent node turn-item), into: %{}, do: {kind, everything(kind)}
    items = Enum.map(all["turn-item"], &elem(&1, 1))

    entities =
      for {kind, entities} <- all,
          {id, entity} <- entities,
          entity["type"] not in ~w(error run_interrupt_request run_interrupt_result assistant_message),
          into: %{},
          do: {{kind, id}, entity["status"]}

    start_failures =
      items
      |> Enum.filter(&(&1["type"] == "error" and &1["title"] == "Turn failed to start"))
      |> Enum.frequencies_by(& &1["runId"])

    %{
      runs: runs,
      entities: entities,
      driven: Map.new(runs, fn {id, _} -> {id, TurnWatch.driven?(id)} end),
      claimed: MapSet.new(claims, &elem(&1, 0)),
      handed: MapSet.new(handed, &elem(&1, 0)),
      monitors: Enum.count(monitors, fn {_, pid} -> pid in watched end),
      unanswered:
        for(
          %{"unresponsiveAt" => at, "runId" => run} when at != nil <- items,
          into: MapSet.new(),
          do: run
        ),
      start_failures: start_failures
    }
  end

  defp everything(kind) do
    HalC2.Streams.read(@tid, fn stream ->
      for entity <- StreamState.all(stream, kind), do: {entity["id"], entity}
    end)
  end

  # How the work in each provider subagent's thread reads, by its piece's id.
  defp children do
    for {id, :native} <- Process.get({__MODULE__, :work}, %{}),
        into: %{},
        do:
          {id,
           HalC2.Streams.state(child_id(id))
           |> StreamState.get("turn-item")
           |> get_in([child_item(id), "status"])}
  end

  # Waits until no try at recording a held end is running; with the store taking writes,
  # until every held end is recorded, its retries asked for at once.
  # A store that takes everything records an end within a few tries; one that still
  # fails says why rather than trying forever.
  defp drain(tries \\ 0) do
    watch = Process.whereis(TurnWatch)
    state = watch_state(watch)
    accepting? = Application.get_env(:hal_c2, :store_hook) == nil

    case Enum.find(state.pending, fn {_, ending} -> ending.trying end) do
      {run, _} ->
        {:attempted, ^run, result} = await_trace(watch, &match?({:attempted, ^run, _}, &1))
        if tries > 20, do: raise("the end of #{run} never records: #{inspect(result)}")
        if accepting?, do: drain(tries + 1), else: :ok

      nil ->
        case accepting? and Map.keys(state.pending) do
          [run | _] ->
            send(watch, {:retry, run})
            drain(tries + 1)

          _ ->
            :ok
        end
    end
  end

  # TurnWatch's state once it has handled everything it received before: the trace of
  # the read marks where it stood.
  defp watch_state(watch) do
    state = :sys.get_state(watch)
    me = self()
    await_trace(watch, &match?({:system, {^me, _}, :get_state}, &1))
    state
  end

  defp await_down(watch, pid),
    do: await_trace(watch, &match?({:DOWN, _, :process, ^pid, _}, &1))

  defp await_trace(watch, wanted?) do
    receive do
      {:trace, ^watch, :receive, message} ->
        note(message)
        if wanted?.(message), do: message, else: await_trace(watch, wanted?)
    after
      @wait_ms -> raise "TurnWatch never received what the step waits on"
    end
  end

  # What TurnWatch hears of a Stop's time comes by a timer, so while a step may wait on
  # something else: kept for the step that waits on it.
  defp note({:stop_due, _, run, _}), do: Process.put({__MODULE__, :due}, [run | noted(:due)])

  defp note({{:stop_tried, _, run, _}, _, :process, _, :normal}),
    do: Process.put({__MODULE__, :marked}, [run | noted(:marked)])

  defp note(_message), do: :ok

  defp noted(what), do: Process.get({__MODULE__, what}, [])

  # Until TurnWatch heard that the time of `run`'s Stop is up (`:due`), or that a try at
  # marking it is over (`:marked`).
  defp await_noted(watch, what, run) do
    unless run in noted(what), do: await_trace(watch, fn _ -> run in noted(what) end)
    :ok
  end

  defp note_traces(watch) do
    receive do
      {:trace, ^watch, :receive, message} ->
        note(message)
        note_traces(watch)
    after
      0 -> :ok
    end
  end

  defp flush_traces do
    receive do
      {:trace, _, _, _} -> flush_traces()
    after
      0 -> :ok
    end
  end

  # --- runtimes ------------------------------------------------------------------

  # The live runtime, started if none lives.
  defp runtime do
    case Process.get({__MODULE__, :runtime}) do
      nil ->
        pid = spawn(&runtime_loop/0)
        Process.put({__MODULE__, :runtime}, pid)
        Process.put({__MODULE__, :spawned}, [pid | Process.get({__MODULE__, :spawned}, [])])
        pid

      pid ->
        pid
    end
  end

  defp ask(pid, fun) do
    ref = make_ref()
    send(pid, {:run, self(), ref, fun})
    ref
  end

  defp in_runtime(fun), do: runtime() |> ask(fun) |> answer()

  defp answer(ref) do
    receive do
      {^ref, result} -> result
    after
      @wait_ms -> raise "the runtime did not answer"
    end
  end

  defp runtime_loop do
    receive do
      {:run, from, ref, fun} ->
        send(from, {ref, fun.()})
        runtime_loop()

      :stop ->
        :ok
    end
  end

  defp stop_runtime(pid, reason) do
    ref = Process.monitor(pid)
    if reason == :crash, do: Process.exit(pid, :crash), else: send(pid, :stop)
    receive do: ({:DOWN, ^ref, :process, ^pid, _} -> :ok)
    Process.delete({__MODULE__, :runtime})
  end
end
