defmodule HalC2.ScheduledTasksPropTest do
  @moduledoc """
  `HalC2.ScheduledTasks` against a model of its tasks and the clock. A task is
  a flow now, so the case runs the timer beside the flows, and the model's
  task is what the view over those flows (`list/1`) shows. Time is the
  model's: the service's clock reads a value the commands move, and a tick is sent by
  hand, so a run is due when the model says and never when a timer happens to fire.
  Runs go to a fake that reports each firing to the test, so "fires exactly once"
  is counted, not slept on. The fake is handed the fired record (the task's
  timer record) and reads its prompt from the view, as the flow would read
  its sending node's.

  The promises modelled: the next run of an interval is its period after now and of a
  fixed time is the next wall-clock slot on a permitted weekday; a due task fires once
  per tick however late the tick; a fixed-time run missed by ten minutes or more moves
  to its next slot instead of firing, uncounted, and shows the task failed; a run asked for by hand neither shifts nor doubles
  the schedule; paused and deleted tasks never fire; an MC without automatic actions
  (`HAL_C2_MC_NO_AUTO_ACTIONS`) only aims a due task afresh, and still runs one asked
  for by hand; a task that fails or whose run
  crashes is recorded and the scheduler lives on; a run that never returns is
  timed out (the cap is shortened here) and recorded as failed, answering a
  caller waiting on it and leaving the task free to run again; everything
  survives a restart, and a restart that slept through due times fires them once.
  An edit of a task's sending node in the flow editor that clears its prompt
  or its project, or of its schedule that gives it an interval under a
  minute, is refused, leaving the task as it was. A flow-editor edit of the
  prompt interleaved with partial saves (which carry no prompt) is kept:
  a partial save sends the node only the fields it carries, so it never
  writes the prompt its read of the task held back over the editor's. And
  re-running the
  move of saved tasks into flows changes nothing — in particular a paused
  task stays paused — and an interrupted move whose flow cannot be turned
  on during one boot survives boot pruning and turns back on at the next
  boot with its next run and history intact. A
  whole-view snapshot of the watchers' list (`refresh_all/0`'s) taken
  before a task's change and submitted after it is stale: it drops
  nothing and tells nobody, and so is one in flight while a flow that
  is no task in the view is removed from it. A fresh snapshot that
  changes nothing tells nobody either.

  Where a task's runs go is its destination: a thread and a thread mode. Picking a
  thread binds it (a task that started a new thread each run then continues that
  thread; one that continued or started fresh sessions keeps doing so); choosing a
  mode with no thread keeps the bound thread, unless the mode is a new thread each
  run, which unbinds it; unbinding keeps the mode. A save that names no thread and no
  mode (a full save, and a partial one carrying `threadId: nil`) starts a new thread
  each run, as saves always did. The destination survives a restart.

  A one-time task fires once, at its time, and then has no next run: an edit that
  leaves it on and aimed where it was (a new prompt, after the run) never fires it
  again, and a run missed while the MC was down fires as it starts. A save that turns
  one on, or aims one anew, at a time already past is refused, and so is turning a
  paused one back on once its time has passed.

  Flows can go down and come back around a due run (`flows_bounce/2`): down before the
  tick, or after the tick has started the run and before the run reaches them. Either
  way the run is held, not failed — the record shows as it was, uncounted — and it
  fires once when flows are back, as the same tick would have fired it. The run's own
  flow `Live` can also stop alone (`:live`), with the run's call sent and not yet
  taken: that run is held too, and fires once, at once, into a new `Live`.

  A thread's queue can be held (`hold/1`), as a Stop that holds it does: what the
  task sends a bound thread then waits there. While the copy a task queued last
  still waits, held or not, its due runs send nothing: each is skipped, uncounted and
  aimed at its next time, and so no tick ever queues a second copy (#2722). "Run now"
  still sends. Once the copy is gone, because the queue was let go (`release/1`) or
  the user cancelled what waited in it (`cancel_queued/1`), the next due run sends
  again.

  A thread can go away with tasks bound to it (`thread_gone/2`): deleted, it takes them
  with it, and no other. Archived, or deleted here after it moved to another MC, it
  leaves them.

  A run can end as it begins (`cut_short/3`): killed, it fails its task, which is
  free to run again. Ended by the MC's stop, flows first, it fails its task, and
  the next start aims a task the MC was down past from the start, never running
  it again at once. A record the service cannot read, shown running, is kept
  as it was but no longer running, and the others run as before.

  The file of saved tasks can stop being readable (`unreadable_file/4`): cut off, not a
  list, or not a file at all, while the service runs or as it starts. It is never
  written over: every task says why, a user's change is refused and changes nothing,
  and due runs fire as before. Once it can be read again the file holds every task,
  with what each held before and what it ran meanwhile. A service that starts with such
  a file cannot know when a task was next due, so it aims each from the start; a run
  the file shows came due before that one fires once the file can be read, and only then.

  The file can stop taking writes (`unwritable_file/5`), while the service runs or as it
  starts. The service lives on and the file keeps what it held. The change that finds it
  out is made, saying why; those after it are refused and change nothing, every task
  says why, and due runs fire as before. Once it can be written again it holds
  everything, which a restart then reads back.

  A flow's own record that cannot be read (`garbled_record/2`) is replaced by the one
  its flow arms, which keeps the run count and last run where those can still be read.

  A task's log keeps its last runs, its cap lowered here so it fills: a run held back
  while flows were down, or skipped while its last copy waits, never pushes the oldest
  run that did happen out of a full log.

  A run's end reported after it succeeded (`late_outcome/2`, as `run_ended/2` sends it
  once a run is stopped, cancelled or rolled back) fails the task, unless it is about a
  message sent before the task's last run started: a newer run is never overwritten.

  The clock stays inside June 2026 so the wall clock has no daylight-saving change, in
  whatever zone the machine is in.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  # The shapes a stored record's "flow" may be wrong in.
  @garbage_flows [%{"flowId" => 1}, "x", 7, true, [1], %{}]

  # What the file of saved tasks may be instead of a list of them.
  @unreadable_files [~s([{"id":"flow:t1), "{}", "null", <<0, 255>>, :directory]

  # Run counts that are not one.
  @garbage_counts ["many", -1, 1.5, [1], nil]

  alias HalC2.ScheduledTasks

  @moduletag timeout: :infinity

  @day 86_400_000
  @grace 600_000
  @min_interval 60_000
  # What a task's run log keeps (`HalC2.ScheduledTasks`): its last runs, lowered
  # from 50 (`:scheduled_tasks_logged_runs`) so a few commands fill it and a run
  # held back or skipped at the cap must keep the oldest one that ran, and its
  # last 20 turned away.
  @logged_runs 1
  @logged_skips 20
  @start ~U[2026-06-01 00:00:00.000Z]
  @clock {__MODULE__, :clock}
  @gate {__MODULE__, :gate}
  @held {__MODULE__, :held}

  property "tasks fire when due, once, and the schedule survives everything",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The same model, its commands narrowed to tasks sending into threads whose
  # queue is held, so the runs that must not queue a second copy come up often.
  property "a due task never queues a second copy while its last one waits",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :queue, true)) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp setup do
    home = HalC2.Prop.scratch_home("scheduled-tasks")
    Application.delete_env(:hal_c2, :auto_actions)
    :persistent_term.put(@clock, DateTime.to_unix(@start, :millisecond))

    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn ->
      DateTime.from_unix!(:persistent_term.get(@clock), :millisecond)
    end)

    # The hour a run gets, shortened so a run that hangs is timed out within a
    # command. Five seconds is the scheduling delay the runs test budgets for
    # a loaded runner (@wait there): an instant-return run delayed past a
    # shorter cap would be recorded as timed out where the model expects it
    # to have succeeded, which reads as a property failure nowhere
    # reproducible.
    Application.put_env(:hal_c2, :scheduled_tasks_run_timeout_ms, 5_000)
    Application.put_env(:hal_c2, :scheduled_tasks_logged_runs, @logged_runs)

    test = self()

    # The fake stands in for the flow's run once the run has found flows up, as
    # `HalC2.Flows.scheduled/2` checks first. A bounce in progress holds each run at
    # its gate until flows are down; a Live's stop sends it into the real flows, whose
    # Live stops before taking it (`flows_bounce/2`).
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn record, key ->
      case :persistent_term.get(@gate, nil) do
        :live ->
          HalC2.Flows.scheduled(record, key)

        # Or ends it there, as it began (`cut_short/3`).
        gate when is_pid(gate) ->
          send(gate, {:at_gate, self()})

          receive do
            :go -> :ok
            {:stop, reason} -> exit(reason)
          end

          fire(record, key, test)

        nil ->
          fire(record, key, test)
      end
    end)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      ScheduledTasks,
      HalC2.Flows.Supervisor
    ])

    {:ok, _} = ScheduledTasks.subscribe(self())
  end

  defp fire(record, key, test) do
    with :ok <- HalC2.Flows.started() do
      {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
      task = Enum.find(tasks, &(&1["id"] == record["flow"]["flowId"]))
      send(test, {:fired, task["id"], key})

      case task["prompt"] do
        "ok" ->
          queue_copy(task, key)
          {:ok, %{}}

        "fail" ->
          {:error, "no"}

        "crash" ->
          exit(:crashed)

        # Never returns: only the run cap ends it.
        "hang" ->
          receive do
            :never -> {:ok, %{}}
          end
      end
    end
  end

  # What a prompt sent into a thread whose queue is held leaves there: a queued
  # run, held, whose message names the task that sent it, as
  # `HalC2.Flows.Nodes.AgentSend` sends it. A thread whose queue is not held
  # takes the prompt at once (the model's threads are idle).
  defp queue_copy(%{"threadId" => thread} = task, key) when is_binary(thread) do
    if MapSet.member?(:persistent_term.get(@held, MapSet.new()), thread) do
      {:ok, _} =
        HalC2.Streams.commit(thread, :thread, [
          {"run", "run:#{key}",
           %{
             "s" => %{
               "id" => "run:#{key}",
               "threadId" => thread,
               "status" => "queued",
               "queueHeld" => true,
               "userMessageId" => "message:#{key}"
             }
           }},
          {"message", "message:#{key}",
           %{
             "s" => %{
               "id" => "message:#{key}",
               "threadId" => thread,
               "role" => "user",
               "text" => task["prompt"],
               "scheduledTaskId" => task["id"]
             }
           }}
        ])
    end

    :ok
  end

  defp queue_copy(_task, _key), do: :ok

  defp teardown do
    HalC2.Prop.stop_services()
    :persistent_term.erase(@clock)
    :persistent_term.erase(@gate)
    :persistent_term.erase(@held)
    Application.delete_env(:hal_c2, :flow_live_before_take)
    Application.delete_env(:hal_c2, :scheduled_tasks_clock)
    Application.delete_env(:hal_c2, :scheduled_tasks_fire)
    Application.delete_env(:hal_c2, :scheduled_tasks_run_timeout_ms)
    Application.delete_env(:hal_c2, :scheduled_tasks_logged_runs)
    Application.delete_env(:hal_c2, :auto_actions)
    Application.delete_env(:hal_c2, :store_hook)
  end

  # --- model ------------------------------------------------------------------

  # tasks: id => %{schedule, enabled, next (ms or nil), prompt, status, count, runs, skips}.
  # runs: {trigger, status} for each run the task's log keeps, newest first; skips: how
  # many timed runs its log shows skipped as busy.
  # offset: the machine's wall clock minus UTC, which does not change in June.
  # auto: whether the MC takes automatic actions.
  # held: the threads whose queue is held. waiting: {thread, task id} for each task
  # with a copy of its prompt still queued in that thread.
  def initial_state do
    start = DateTime.to_unix(@start, :millisecond)

    {{y, mo, d}, {h, mi, s}} =
      :calendar.universal_time_to_local_time({{@start.year, @start.month, @start.day}, {0, 0, 0}})

    local = :calendar.datetime_to_gregorian_seconds({{y, mo, d}, {h, mi, s}})
    utc = :calendar.datetime_to_gregorian_seconds({{2026, 6, 1}, {0, 0, 0}})

    %{
      now: start,
      offset: (local - utc) * 1000,
      tasks: %{},
      auto: true,
      held: MapSet.new(),
      waiting: MapSet.new()
    }
  end

  def command(%{queue: true} = state) do
    ids = oneof(["t1", "t2"])
    threads = oneof(["th1", "th2"])
    known = Map.keys(state.tasks)

    schedule =
      frequency([{4, {:interval, oneof([60_000, 90_000])}}, {1, schedule(state)}])

    frequency(
      [
        {3,
         {:call, __MODULE__, :upsert,
          [ids, schedule, true, frequency([{6, "ok"}, {1, "fail"}]), false]}},
        {8, {:call, __MODULE__, :advance, [delta(state)]}},
        {3, {:call, __MODULE__, :hold, [threads]}},
        {1, {:call, __MODULE__, :release, [threads]}},
        {1, {:call, __MODULE__, :cancel_queued, [threads]}},
        {1, {:call, __MODULE__, :thread_gone, [threads, gone()]}},
        {1, {:call, __MODULE__, :restart_after, [oneof([0, 1_800_000])]}}
      ] ++
        if(known == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :set_destination, [oneof(known), destination()]}},
            {2, {:call, __MODULE__, :run_now, [oneof(known)]}}
          ]
        )
    )
  end

  def command(state) do
    ids = oneof(["t1", "t2", "t3"])
    known = Map.keys(state.tasks)

    frequency(
      [
        {6,
         {:call, __MODULE__, :upsert,
          [ids, schedule(state), boolean_enabled(), prompt(), existing()]}},
        {3, {:call, __MODULE__, :partial_upsert, [ids]}},
        {3, {:call, __MODULE__, :set_enabled, [ids, boolean_enabled()]}},
        {2, {:call, __MODULE__, :delete, [ids]}},
        {3, {:call, __MODULE__, :run_now, [ids]}},
        {8, {:call, __MODULE__, :advance, [delta(state)]}},
        {2, {:call, __MODULE__, :restart_after, [oneof([0, 5_000, 1_800_000, 7_200_000])]}},
        {3, {:call, __MODULE__, :flows_bounce, [oneof([:before, :during, :live]), delta(state)]}},
        {1, {:call, __MODULE__, :corrupt_restart, [oneof(@garbage_flows)]}},
        {2,
         {:call, __MODULE__, :unreadable_file,
          [oneof([:running, :starting]), oneof(@unreadable_files), ids, delta(state)]}},
        {3,
         {:call, __MODULE__, :unwritable_file,
          [
            oneof([:running, :starting]),
            oneof([:folder, :in_the_way]),
            found_by(state, ids),
            ids,
            delta(state)
          ]}},
        {2, {:call, __MODULE__, :set_auto, [boolean()]}},
        {1, {:call, __MODULE__, :list, []}},
        {1, {:call, __MODULE__, :migrate, []}},
        {2, {:call, __MODULE__, :unchanged_refresh, []}},
        {2, {:call, __MODULE__, :absent_removal, []}},
        {3, {:call, __MODULE__, :hold, [oneof(["th1", "th2"])]}},
        {1, {:call, __MODULE__, :release, [oneof(["th1", "th2"])]}},
        {1, {:call, __MODULE__, :cancel_queued, [oneof(["th1", "th2"])]}},
        {3, {:call, __MODULE__, :thread_gone, [oneof(["th1", "th2"]), gone()]}}
      ] ++
        if(known == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :run_now, [oneof(known)]}},
            {4, cut_short(state)},
            {2,
             {:call, __MODULE__, :garbled_record,
              [oneof(known), oneof([:kept | @garbage_counts])]}},
            {2, {:call, __MODULE__, :bad_edit, [oneof(known)]}},
            {3, {:call, __MODULE__, :edit_prompt, [oneof(known), oneof(["ok", "fail"])]}},
            {2, {:call, __MODULE__, :stale_refresh, [oneof(known)]}},
            {2, {:call, __MODULE__, :interrupted_move_boot, [oneof(known)]}},
            {5, {:call, __MODULE__, :set_destination, [oneof(known), destination()]}},
            {2, {:call, __MODULE__, :late_outcome, [oneof(known), boolean()]}}
          ]
        )
    )
  end

  defp gone, do: frequency([{3, :deleted}, {1, :archived}, {1, :moved}])

  # The change a user makes as the file has just stopped taking writes.
  defp found_by(state, ids) do
    oneof([
      {:upsert, [ids, schedule(state), boolean_enabled(), prompt(), existing()]},
      {:set_enabled, [ids, boolean_enabled()]},
      {:delete, [ids]}
    ])
  end

  # Runs cut short as they begin, the clock moved to when the first task is due.
  defp cut_short(state) do
    due =
      for {_, %{enabled: true, next: next}} <- state.tasks, next != nil, do: next - state.now

    delta = if due == [], do: delta(state), else: max(Enum.min(due), 0)

    oneof([
      {:call, __MODULE__, :cut_short, [:killed, delta, 0]},
      {:call, __MODULE__, :cut_short, [:stopped, delta, oneof([5_000, 1_800_000, 7_200_000])]}
    ])
  end

  defp boolean_enabled, do: frequency([{4, true}, {1, false}])

  # Mostly a thread picked, so runs often land in one whose queue may be held.
  defp destination do
    frequency([
      {3, {:pick, oneof(["th1", "th2"])}},
      {1, {:mode, oneof(["new_thread", "continue", "fresh_session"])}},
      {1, :unbind}
    ])
  end

  defp existing, do: frequency([{4, false}, {1, true}])

  defp prompt, do: frequency([{8, "ok"}, {2, "fail"}, {1, "crash"}, {1, "hang"}])

  # Valid schedules, and now and then one the service must refuse. A time of day may
  # be written "9:05" or "09:05"; no weekdays and all seven both mean every day. A
  # one-time run is an instant around now: past, now itself, or ahead.
  defp schedule(state) do
    time = oneof(["0:00", "00:00", "7:30", "09:05", "9:05", "12:00", "23:59"])

    weekdays =
      oneof([[], [0, 1, 2, 3, 4, 5, 6], [1, 2, 3, 4, 5], [5, 1, 3], [0], [6, 6, 0], [2]])

    frequency([
      {3, {:interval, oneof([60_000, 90_000, 3_600_000])}},
      {4, {:fixed, time, weekdays}},
      {3,
       {:once,
        oneof(for d <- [-3_600_000, 0, 60_000, 600_000, 3_600_000, @day], do: state.now + d)}},
      {1, oneof([{:interval, 59_999}, {:fixed, "24:00", []}, {:fixed, "9:5", []}])}
    ])
  end

  # Time passing: seconds, minutes, hours, and the instants a rule turns on: exactly
  # when the first task is due, and either side of the ten-minute grace.
  defp delta(state) do
    due =
      for {_, %{enabled: true, next: next}} <- state.tasks, next != nil, do: next - state.now

    free =
      oneof([1_000, 30_000, 61_000, 90_000, 660_000, 3_600_000, 7_200_000, 43_200_000])

    if due == [] do
      free
    else
      first = Enum.min(due)

      frequency([
        {4, free},
        {3, oneof([max(first, 1), first + 1, first + 599_999, first + 600_000, first + 600_001])}
      ])
    end
  end

  # A stale refresh renames a task's flow, so it needs the task to still
  # exist once shrinking has dropped the call that saved it.
  def precondition(state, {:call, _, :stale_refresh, [id]}), do: Map.has_key?(state.tasks, id)

  def precondition(state, {:call, _, :set_destination, [id, _choice]}),
    do: Map.has_key?(state.tasks, id)

  def precondition(state, {:call, _, :interrupted_move_boot, [id]}),
    do: match?(%{enabled: true}, state.tasks[id])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :upsert, args}), do: upsert_model(state, args)

  # The flow editor's prompt is the task's, until a save that carries one.
  def next_state(state, _result, {:call, _, :edit_prompt, [id, prompt]}) do
    case state.tasks[id] do
      nil -> state
      task -> put_in(state.tasks[id], %{task | prompt: prompt})
    end
  end

  def next_state(state, _result, {:call, _, :set_destination, [id, choice]}) do
    case state.tasks[id] do
      nil -> state
      task -> put_in(state.tasks[id], destination(task, choice))
    end
  end

  def next_state(state, _result, {:call, _, :partial_upsert, [id]}) do
    case state.tasks[id] do
      nil -> state
      task -> put_in(state.tasks[id], %{task | thread: nil, mode: "new_thread"})
    end
  end

  def next_state(state, _result, {:call, _, :set_enabled, [id, enabled]}) do
    case state.tasks[id] do
      nil ->
        state

      # Turning a paused one-time task back on after its time is refused.
      task
      when enabled and not task.enabled and elem(task.schedule, 0) == :once and
             elem(task.schedule, 1) <= state.now ->
        state

      task ->
        next =
          cond do
            not enabled -> nil
            task.enabled and task.next -> task.next
            true -> next_run(state, task.schedule, state.now)
          end

        put_in(state.tasks[id], %{task | enabled: enabled, next: next})
    end
  end

  def next_state(state, _result, {:call, _, :delete, [id]}),
    do: %{state | tasks: Map.delete(state.tasks, id)}

  def next_state(state, _result, {:call, _, :run_now, [id]}) do
    case state.tasks[id] do
      nil ->
        state

      task ->
        # A run by hand leaves the pending run where it was; a paused task has none.
        # It sends whatever already waits.
        state = sent(state, id, task)
        task = ran(task, "manual")
        put_in(state.tasks[id], %{task | next: if(task.enabled, do: task.next)})
    end
  end

  def next_state(state, _result, {:call, _, :advance, [delta]}) do
    {state, _fired} = tick(%{state | now: state.now + delta})
    state
  end

  # A run flows were down for fires once they are back, as the tick would have.
  def next_state(state, _result, {:call, _, :flows_bounce, [_when, delta]}) do
    {state, _fired} = tick(%{state | now: state.now + delta})
    state
  end

  def next_state(state, _result, {:call, _, :restart_after, [delta]}) do
    {state, _fired} = tick(%{state | now: state.now + delta})
    state
  end

  # Every run the tick starts ends as it begins, failed and counted. One the MC's
  # stop ended is aimed from the stop, and the next start aims it afresh if the
  # MC was down past it; the scheduler then ticks.
  def next_state(state, _result, {:call, _, :cut_short, [how, delta, later]}),
    do: state |> cut(how, delta, later) |> tick() |> elem(0)

  # A record nobody can read changes nothing for the others.
  def next_state(state, _result, {:call, _, :corrupt_restart, [_]}),
    do: state |> tick() |> elem(0)

  # A file nobody can read costs no task anything: what is due fires once, in the tick
  # made meanwhile or the one that reads the file again (`held_fires/3`).
  def next_state(state, _result, {:call, _, :unreadable_file, [_when, _garbage, _id, delta]}),
    do: %{state | now: state.now + delta} |> tick() |> elem(0)

  # Only the change that finds the file unwritable is made: a service that starts with
  # it has found out already.
  def next_state(state, _result, {:call, _, :unwritable_file, [moment, _how, first, _id, delta]}) do
    state = found(state, moment, first)
    %{state | now: state.now + delta} |> tick() |> elem(0)
  end

  # The task is armed afresh, from now, over a record nobody can read; its run count is
  # lost only when that is what cannot be read, and its log goes with the record.
  def next_state(state, _result, {:call, _, :garbled_record, [id, count]}) do
    case state.tasks[id] do
      %{enabled: true} = task ->
        task = %{
          task
          | next: next_run(state, task.schedule, state.now),
            count: if(count == :kept, do: task.count, else: 0),
            runs: [],
            skips: 0
        }

        put_in(state.tasks[id], task) |> tick() |> elem(0)

      _ ->
        state |> tick() |> elem(0)
    end
  end

  def next_state(state, _result, {:call, _, :set_auto, [auto]}), do: %{state | auto: auto}

  # How a task's last run ended reaches it after the run reported success: a run
  # stopped, cancelled or rolled back later fails it. One about an older run
  # (`fresh` false) changes nothing, and nor does one after a failure.
  def next_state(state, _result, {:call, _, :late_outcome, [id, true]}) do
    case state.tasks[id] do
      %{status: "succeeded"} -> put_in(state.tasks[id].status, "failed")
      _ -> state
    end
  end

  def next_state(state, _result, {:call, _, :hold, [thread]}),
    do: %{state | held: MapSet.put(state.held, thread)}

  # The held queue goes on, and the copies in it run.
  def next_state(state, _result, {:call, _, :release, [thread]}),
    do: %{gone(state, thread) | held: MapSet.delete(state.held, thread)}

  def next_state(state, _result, {:call, _, :cancel_queued, [thread]}), do: gone(state, thread)

  def next_state(state, _result, {:call, _, :thread_gone, [thread, :deleted]}),
    do: %{state | tasks: Map.reject(state.tasks, fn {_, task} -> task.thread == thread end)}

  def next_state(state, _result, _call), do: state

  defp found(state, :starting, _first), do: state

  defp found(state, :running, {op, args}),
    do: next_state(state, nil, {:call, __MODULE__, op, args})

  defp cut(state, how, delta, later) do
    {state, cut} = tick(%{state | now: state.now + delta}, "failed")

    if how == :stopped do
      now = state.now + later

      Enum.reduce(cut, %{state | now: now}, fn id, state ->
        case state.tasks[id] do
          %{enabled: true, next: next} = task when next != nil and next <= now ->
            put_in(state.tasks[id], %{task | next: next_run(state, task.schedule, now)})

          _ ->
            state
        end
      end)
    else
      state
    end
  end

  # Every enabled task that is due at `now` runs once, and is aimed afresh, however
  # long overdue; a fixed time that is ten minutes or more overdue is only re-aimed
  # and marked failed, and every due task on an MC without automatic actions only
  # re-aimed. A run that ends as
  # it begins (`outcome`) sends nothing.
  defp tick(state, outcome \\ nil) do
    Enum.reduce(Enum.sort(state.tasks), {state, []}, fn {id, task}, {state, fired} ->
      cond do
        not task.enabled or task.next == nil or task.next > state.now ->
          {state, fired}

        not state.auto ->
          {put_in(state.tasks[id].next, next_run(state, task.schedule, state.now)), fired}

        # A missed fixed-time slot is no run, but the task shows it failed (#34815).
        missed?(state, task) ->
          task = %{task | next: next_run(state, task.schedule, state.now), status: "failed"}
          {put_in(state.tasks[id], task), fired}

        # Its last prompt still waits in its thread: skipped, uncounted.
        MapSet.member?(state.waiting, {task.thread, id}) ->
          task = %{
            task
            | next: next_run(state, task.schedule, state.now),
              skips: min(task.skips + 1, @logged_skips)
          }

          {put_in(state.tasks[id], task), fired}

        true ->
          state = if outcome, do: state, else: sent(state, id, task)
          task = ran(task, "scheduled", outcome)
          task = %{task | next: next_run(state, task.schedule, state.now)}
          {put_in(state.tasks[id], task), [id | fired]}
      end
    end)
  end

  # Whether a due task's fixed-time slot is ten minutes or more behind the clock, so
  # the tick skips it as missed instead of running it.
  defp missed?(state, task),
    do: match?({:fixed, _, _}, task.schedule) and state.now - task.next >= @grace

  # A prompt that is sent into a bound thread whose queue is held waits there.
  defp sent(state, id, %{prompt: "ok", thread: thread}) when is_binary(thread) do
    if MapSet.member?(state.held, thread),
      do: %{state | waiting: MapSet.put(state.waiting, {thread, id})},
      else: state
  end

  defp sent(state, _id, _task), do: state

  defp gone(state, thread),
    do: %{state | waiting: MapSet.reject(state.waiting, &match?({^thread, _}, &1))}

  defp ran(task, trigger, outcome \\ nil) do
    status = outcome || if(task.prompt == "ok", do: "succeeded", else: "failed")
    runs = Enum.take([{trigger, status} | task.runs], @logged_runs)
    %{task | status: status, count: task.count + 1, runs: runs}
  end

  defp upsert_model(state, [id, schedule, enabled, prompt, require_existing]) do
    existing = state.tasks[id]

    cond do
      require_existing and existing == nil ->
        state

      not valid?(schedule) or past_save?(state, existing, schedule, enabled) ->
        state

      true ->
        keep = existing != nil and existing.enabled and same?(existing.schedule, schedule)

        next =
          cond do
            not enabled -> nil
            keep and existing.next -> existing.next
            true -> next_run(state, schedule, state.now)
          end

        task = %{
          schedule: schedule,
          enabled: enabled,
          next: next,
          prompt: prompt,
          status: if(existing, do: existing.status, else: "never"),
          count: if(existing, do: existing.count, else: 0),
          runs: if(existing, do: existing.runs, else: []),
          skips: if(existing, do: existing.skips, else: 0),
          thread: nil,
          mode: "new_thread"
        }

        put_in(state.tasks[id], task)
    end
  end

  defp destination(task, {:pick, thread}),
    do: %{
      task
      | thread: thread,
        mode: if(task.mode == "new_thread", do: "continue", else: task.mode)
    }

  defp destination(task, {:mode, "new_thread"}), do: %{task | thread: nil, mode: "new_thread"}
  defp destination(task, {:mode, mode}), do: %{task | mode: mode}
  defp destination(task, :unbind), do: %{task | thread: nil}

  defp valid?({:interval, ms}), do: ms >= @min_interval
  defp valid?({:fixed, time, _}), do: time_of_day(time) != nil
  defp valid?({:once, _at}), do: true

  # A one-time run whose time has passed never runs.
  defp past?(state, {:once, _} = schedule), do: next_run(state, schedule, state.now) == nil
  defp past?(_state, _schedule), do: false

  # A save that turns a task on, or aims it anew, at a one-time run already past. One
  # that leaves both as they were (a new prompt for a task that ran) is not refused.
  defp past_save?(state, existing, schedule, enabled) do
    unchanged =
      existing != nil and existing.enabled == enabled and same?(existing.schedule, schedule)

    enabled and not unchanged and past?(state, schedule)
  end

  defp same?({:interval, a}, {:interval, b}), do: a == b
  defp same?({:once, a}, {:once, b}), do: a == b

  defp same?({:fixed, t1, d1}, {:fixed, t2, d2}),
    do: time_of_day(t1) == time_of_day(t2) and day_set(d1) == day_set(d2)

  defp same?(_, _), do: false

  defp time_of_day(time) do
    with [h, m] <- String.split(time, ":"),
         true <- byte_size(m) == 2,
         {h, ""} <- Integer.parse(h),
         {m, ""} <- Integer.parse(m),
         true <- h in 0..23 and m in 0..59 do
      {h, m}
    else
      _ -> nil
    end
  end

  # No weekdays means every day.
  defp day_set(days) do
    case MapSet.new(days) do
      set when set == %MapSet{} -> MapSet.new(0..6)
      set -> set
    end
  end

  # The next run after `from` (ms): an interval's period on, or the first wall-clock
  # slot after it on a permitted weekday. Local days are counted from the epoch, a
  # Thursday, with Sunday as 0.
  defp next_run(_state, {:interval, ms}, from), do: from + ms
  defp next_run(_state, {:once, at}, from), do: if(at > from, do: at)

  defp next_run(state, {:fixed, time, days}, from) do
    {h, m} = time_of_day(time)
    days = day_set(days)
    first_day = div(from + state.offset, @day)

    Enum.find_value(0..8, fn n ->
      day = first_day + n
      at = day * @day + (h * 60 + m) * 60_000 - state.offset

      if rem(day + 4, 7) in days and at > from, do: at
    end)
  end

  # What a client sees of a task, from the model and from the service, with
  # the prompt and on/off state its flow holds read straight from the flow:
  # the view and the flow behind it must agree.
  defp view(state) do
    for {id, task} <- Enum.sort(state.tasks),
        do:
          {id, task.enabled, task.next && iso(task.next), task.status, task.count, task.prompt,
           task.prompt, task.enabled, task.thread, task.mode,
           task.runs |> Enum.frequencies() |> Map.put(:busy, task.skips)}
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  def postcondition(state, call, {result, tasks, fired}) do
    after_state = next_state(state, nil, call)

    tasks == view(after_state) and fired == expected_fires(state, call) and
      ok?(state, call, result)
  end

  def postcondition(_state, _call, _other), do: false

  defp expected_fires(state, {:call, _, op, [delta]}) when op in [:advance, :restart_after] do
    {_, fired} = tick(%{state | now: state.now + delta})
    Enum.sort(fired)
  end

  defp expected_fires(state, {:call, _, :flows_bounce, [_when, delta]}),
    do: expected_fires(state, {:call, __MODULE__, :advance, [delta]})

  defp expected_fires(state, {:call, _, :cut_short, [how, delta, later]}),
    do: state |> cut(how, delta, later) |> tick() |> elem(1) |> Enum.sort()

  defp expected_fires(state, {:call, _, :corrupt_restart, [_]}),
    do: state |> tick() |> elem(1) |> Enum.sort()

  defp expected_fires(state, {:call, _, :unreadable_file, [_when, _garbage, _id, delta]}),
    do: expected_fires(state, {:call, __MODULE__, :advance, [delta]})

  defp expected_fires(state, {:call, _, :unwritable_file, [moment, _how, first, _id, delta]}),
    do: state |> found(moment, first) |> expected_fires({:call, __MODULE__, :advance, [delta]})

  defp expected_fires(state, {:call, _, :garbled_record, [id, _count]}) do
    others =
      if match?(%{enabled: true}, state.tasks[id]),
        do: Map.delete(state.tasks, id),
        else: state.tasks

    %{state | tasks: others} |> tick() |> elem(1) |> Enum.sort()
  end

  defp expected_fires(state, {:call, _, :run_now, [id]}),
    do: if(state.tasks[id], do: [id], else: [])

  defp expected_fires(_state, _call), do: []

  # Which of the runs due after `delta` fire while the file cannot be read: all of them
  # in a service that knew its tasks; in one that started without them, those still due
  # when aimed from its start.
  defp held_fires(state, :running, delta),
    do: expected_fires(state, {:call, __MODULE__, :advance, [delta]})

  defp held_fires(state, :starting, delta) do
    tasks =
      Map.new(state.tasks, fn {id, task} ->
        {id, %{task | next: next_run(state, task.schedule, state.now)}}
      end)

    held_fires(%{state | tasks: tasks}, :running, delta)
  end

  defp ok?(state, {:call, _, :upsert, [id, schedule, enabled, _, require_existing]}, result) do
    refused =
      (require_existing and state.tasks[id] == nil) or not valid?(schedule) or
        past_save?(state, state.tasks[id], schedule, enabled)

    if refused,
      do: match?({:error, %{"_tag" => "ScheduledTaskError"}}, result),
      else: match?({:ok, %{"task" => %{"id" => ^id}}}, result)
  end

  defp ok?(state, {:call, _, :set_enabled, [id, true]}, result)
       when is_map_key(state.tasks, id) do
    task = state.tasks[id]

    if not task.enabled and past?(state, task.schedule),
      do: match?({:error, %{"_tag" => "ScheduledTaskError"}}, result),
      else: match?({:ok, _}, result)
  end

  defp ok?(state, {:call, _, op, [id | _]}, result)
       when op in [:set_enabled, :delete, :run_now] do
    if state.tasks[id] == nil,
      do: match?({:error, %{"_tag" => "ScheduledTaskError"}}, result),
      else: match?({:ok, _}, result)
  end

  # A partial save of a saved task keeps everything it does not carry;
  # of no task it is refused up front (it carries neither prompt nor
  # project) and makes nothing.
  defp ok?(state, {:call, _, :partial_upsert, [id]}, result) do
    if state.tasks[id] == nil,
      do: match?({:error, %{"_tag" => "ScheduledTaskError"}}, result),
      else: match?({:ok, %{"task" => %{"id" => ^id}}}, result)
  end

  defp ok?(state, {:call, _, :set_destination, [id, _choice]}, result),
    do: match?({:ok, %{"task" => %{"id" => ^id}}}, result) and Map.has_key?(state.tasks, id)

  defp ok?(state, {:call, _, :edit_prompt, [id, _prompt]}, result) do
    if state.tasks[id] == nil,
      do: result == :gone,
      else: match?({:ok, _}, result)
  end

  defp ok?(state, {:call, _, :bad_edit, [id]}, result) do
    if state.tasks[id] == nil,
      do: result == :gone,
      else: match?({:refused, {:error, _}, {:error, _}, {:error, _}}, result)
  end

  defp ok?(
         _state,
         {:call, _, :interrupted_move_boot, [_id]},
         {:interrupted_move_boot, false, true, true, true, false}
       ),
       do: true

  defp ok?(_state, {:call, _, :interrupted_move_boot, [_id]}, _), do: false

  # The snapshot a removal the view never held staled told nobody, and a
  # watcher is still answered with every task.
  defp ok?(state, {:call, _, :absent_removal, []}, result) do
    case result do
      {:absent_removal, :stale, false, watcher_ids} ->
        Enum.sort(watcher_ids) == Enum.sort(Map.keys(state.tasks))

      _ ->
        false
    end
  end

  # The stale snapshot was refused and told nobody, and what a watcher is
  # answered with still holds every task, the renamed one under its new
  # title rather than the snapshot's.
  defp ok?(state, {:call, _, :stale_refresh, [id]}, result) do
    case result do
      {:stale_refresh, :stale, snapshot_title, watcher, false} ->
        Enum.sort(for {task_id, _} <- watcher, do: task_id) ==
          Enum.sort(Map.keys(state.tasks)) and
          Map.new(watcher)[id] not in [nil, snapshot_title]

      _ ->
        false
    end
  end

  defp ok?(state, {:call, _, :unchanged_refresh, []}, result) do
    case result do
      {:unchanged_refresh, :ok, false, watcher_ids} ->
        Enum.sort(watcher_ids) == Enum.sort(Map.keys(state.tasks))

      _ ->
        false
    end
  end

  # While flows were down no run counted, failed or fired: every task showed its
  # runs and last outcome as before. A tick that saw flows up (`:during`) has also
  # skipped a fixed-time slot the clock moved well past as missed (no run, but
  # failed); one that saw them down (`:before`) left every flow's record waiting
  # (`armed?/1` in `HalC2.ScheduledTasks`), so its missed slot shows once they are back.
  # A Live's stop leaves flows up, so its held runs fire again at once: the tasks and
  # the fires after the command show that no run counted twice or failed.
  defp ok?(_state, {:call, _, :flows_bounce, _}, {:flows_bounce, :live}), do: true

  defp ok?(state, {:call, _, :flows_bounce, [moment, delta]}, {:flows_bounce, held, fired_down}) do
    later = %{state | now: state.now + delta}

    expected =
      for {id, task} <- Enum.sort(state.tasks) do
        due? = task.enabled and task.next != nil and task.next <= later.now
        missed? = moment == :during and due? and later.auto and missed?(later, task)
        status = if missed?, do: "failed", else: task.status
        {id, status, task.count}
      end

    held == expected and fired_down == []
  end

  # The unreadable record is kept, and no longer shows a run going.
  defp ok?(_state, {:call, _, :corrupt_restart, [_]}, result),
    do: result == {:garbage, ["failed"]}

  # Everything was refused with the file named, nothing changed, every task said why, and
  # the file was as it was found; read again, it holds every task that is on. Each run
  # fired in the tick it was due in.
  defp ok?(state, {:call, _, :unreadable_file, [moment, _garbage, _id, delta]}, result) do
    on = for {id, %{enabled: true}} <- state.tasks, do: id

    match?({:unreadable_file, true, true, true, true, _, _}, result) and
      on -- elem(result, 5) == [] and elem(result, 6) == held_fires(state, moment, delta)
  end

  # The first change was answered as it would have been, or refused if the service had
  # found out; the rest as for a file that cannot be read.
  defp ok?(state, {:call, _, :unwritable_file, [moment, _how, {op, args}, _id, _delta]}, result) do
    {:unwritable_file, first, checks, ids} = result

    first? =
      if moment == :starting,
        do: match?({:error, %{"_tag" => "ScheduledTaskError"}}, first),
        else: ok?(state, {:call, __MODULE__, op, args}, first)

    on = for {id, %{enabled: true}} <- found(state, moment, {op, args}).tasks, do: id
    first? and Enum.all?(checks, &elem(&1, 1)) and on -- ids == []
  end

  defp ok?(_state, _call, result), do: result == :ok

  # --- system under test --------------------------------------------------------

  defp wrap(result) do
    {result, ScheduledTasks.list() |> then(fn {:ok, %{"tasks" => tasks}} -> view_of(tasks) end)}
  end

  defp view_of(tasks) do
    for task <- Enum.sort_by(tasks, & &1["id"]) do
      {prompt, enabled} = flow_behind(task["id"])

      {task["id"], task["enabled"], task["nextRunAt"], task["lastRunStatus"], task["runCount"],
       task["prompt"], prompt, enabled, task["threadId"], task["threadMode"], logged(task["id"])}
    end
  end

  # What a listed task's run log holds: how many runs of each trigger and outcome,
  # and how many timed runs it skipped as busy. Nothing it logged is still running.
  defp logged(id) do
    {:ok, %{"deliveries" => entries}} = ScheduledTasks.webhook_deliveries(%{"id" => id})

    entries
    |> Enum.map(fn
      %{"outcome" => "busy"} -> :busy
      %{"outcome" => "accepted", "trigger" => trigger, "status" => status} -> {trigger, status}
      other -> other
    end)
    |> Enum.frequencies()
    |> Map.put_new(:busy, 0)
  end

  # The prompt and on/off state of the flow behind a listed task.
  defp flow_behind(id) do
    case HalC2.Flows.get(id) do
      nil ->
        {nil, nil}

      flow ->
        send =
          flow["id"]
          |> HalC2.Flows.stream_id()
          |> HalC2.Streams.state()
          |> HalC2.Flows.graph()
          |> Map.get(:nodes)
          |> Map.values()
          |> Enum.find(
            &(&1["type"] == "agent.send" and (&1["config"] || %{})["scheduledTask"] == true)
          )

        {send && (send["config"] || %{})["prompt"], flow["enabled"]}
    end
  end

  defp finish({result, tasks}), do: {result, tasks, fired()}

  # Messages the fake sent for runs started so far, as the ids fired.
  defp fired(acc \\ []) do
    receive do
      {:fired, id, _key} -> fired([id | acc])
    after
      0 -> Enum.sort(acc)
    end
  end

  def upsert(id, schedule, enabled, prompt, require_existing) do
    flush()
    change({:upsert, [id, schedule, enabled, prompt, require_existing]}) |> wrap() |> finish()
  end

  # What a user asks to change, by itself.
  defp change({:set_enabled, [id, enabled]}),
    do: ScheduledTasks.set_enabled(%{"id" => id, "enabled" => enabled})

  defp change({:delete, [id]}), do: ScheduledTasks.delete(%{"id" => id})

  defp change({:upsert, [id, schedule, enabled, prompt, require_existing]}) do
    ScheduledTasks.upsert(%{
      "id" => id,
      "title" => "Task #{id}",
      "prompt" => prompt,
      "enabled" => enabled,
      "schedule" => schedule_input(schedule),
      "projectId" => "p1",
      "threadId" => nil,
      "requireExisting" => require_existing
    })
  end

  # A save carrying none of the fields the model holds: a saved task
  # keeps them all, and no task is made from it.
  def partial_upsert(id) do
    flush()

    %{"id" => id, "runtimeMode" => "full-access", "threadId" => nil}
    |> ScheduledTasks.upsert()
    |> wrap()
    |> finish()
  end

  # A save of the destination alone, as the editor's picker sends it: a thread, a
  # mode with no thread, or an unbinding.
  def set_destination(id, choice) do
    flush()

    fields =
      case choice do
        {:pick, thread} -> %{"threadId" => thread}
        {:mode, mode} -> %{"threadId" => nil, "threadMode" => mode}
        :unbind -> %{"threadId" => nil, "unbindThread" => true}
      end

    %{"id" => id, "requireExisting" => true}
    |> Map.merge(fields)
    |> ScheduledTasks.upsert()
    |> wrap()
    |> finish()
  end

  def set_enabled(id, enabled) do
    flush()
    change({:set_enabled, [id, enabled]}) |> wrap() |> finish()
  end

  def delete(id) do
    flush()
    change({:delete, [id]}) |> wrap() |> finish()
  end

  # Replies once the run is recorded, so the fake has reported by the time it returns.
  def run_now(id) do
    flush()
    %{"id" => id} |> ScheduledTasks.run_now() |> wrap() |> finish()
  end

  def list do
    flush()
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    {:ok, view_of(tasks), []}
  end

  # The move of saved tasks into flows, run again: nothing here is a saved
  # task, and nothing it converted is awaiting its flow, so nothing changes.
  def migrate do
    flush()
    :ok = HalC2.Flows.migrate_scheduled_tasks()

    {:ok, tasks} =
      ScheduledTasks.list() |> then(fn {:ok, %{"tasks" => t}} -> {:ok, view_of(t)} end)

    {:ok, tasks, []}
  end

  @doc false
  def fail_index(index, :append_change, index), do: raise("disk full")
  def fail_index(_index, _stage, _stream_id), do: :ok

  # Places an enabled task in the interrupted-move state (flow off, timer record
  # enabled + `flowEnablePending`), runs a boot whose store rejects turning the
  # flow back on, verifies boot pruning preserved the record, then runs a healthy
  # boot and checks the flow and timer recover with nextRunAt and history intact.
  def interrupted_move_boot(id) do
    flush()
    [timer] = Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == id))
    timer_id = timer["id"]
    saved_next = timer["nextRunAt"]

    {:ok, _} = HalC2.Flows.set_enabled(id, false)

    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, ScheduledTasks)

    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    records = path |> File.read!() |> JSON.decode!()

    updated =
      Enum.map(records, fn
        %{"id" => ^timer_id} = record ->
          Map.merge(record, %{
            "enabled" => true,
            "flowEnablePending" => true,
            "nextRunAt" => saved_next
          })

        record ->
          record
      end)

    File.write!(path, JSON.encode!(updated))
    {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())

    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :fail_index, [HalC2.Flows.index()]})

    try do
      :ok = HalC2.Flows.boot()
    after
      Application.delete_env(:hal_c2, :store_hook)
    end

    flow_after_fail = HalC2.Flows.get(id)["enabled"]
    [after_fail] = Enum.filter(ScheduledTasks.flow_tasks(), &(&1["id"] == timer_id))
    record_enabled_after_fail = after_fail["enabled"]
    pending_after_fail = after_fail["flowEnablePending"] == true

    :ok = HalC2.Flows.boot()
    flow_after_recover = HalC2.Flows.get(id)["enabled"]
    [after_recover] = Enum.filter(ScheduledTasks.flow_tasks(), &(&1["id"] == timer_id))
    pending_after_recover = Map.has_key?(after_recover, "flowEnablePending")

    {:interrupted_move_boot, flow_after_fail, record_enabled_after_fail, pending_after_fail,
     flow_after_recover, pending_after_recover}
    |> wrap()
    |> finish()
  end

  defp nodes_of(id) do
    case HalC2.Flows.get(id) do
      nil ->
        []

      _flow ->
        id
        |> HalC2.Flows.stream_id()
        |> HalC2.Streams.state()
        |> HalC2.Flows.graph()
        |> Map.get(:nodes)
        |> Map.values()
    end
  end

  defp send_node_of(id) do
    Enum.find(
      nodes_of(id),
      &(&1["type"] == "agent.send" and (&1["config"] || %{})["scheduledTask"] == true)
    )
  end

  # The flow editor giving a task's sending node another prompt.
  def edit_prompt(id, prompt) do
    flush()

    result =
      case send_node_of(id) do
        %{} = send ->
          HalC2.Flows.update_node(%{
            "flowId" => id,
            "nodeId" => send["id"],
            "config" => %{"prompt" => prompt}
          })

        _ ->
          :gone
      end

    result |> wrap() |> finish()
  end

  # The flow editor emptying a task's prompt, then its project, then
  # giving its schedule an interval under a minute: all refused.
  def bad_edit(id) do
    flush()

    nodes = nodes_of(id)

    send =
      Enum.find(
        nodes,
        &(&1["type"] == "agent.send" and (&1["config"] || %{})["scheduledTask"] == true)
      )

    schedule = Enum.find(nodes, &(&1["type"] == "trigger.schedule"))

    result =
      case {send, schedule} do
        {%{}, %{}} ->
          edit = fn node, config ->
            HalC2.Flows.update_node(%{
              "flowId" => id,
              "nodeId" => node["id"],
              "config" => config
            })
          end

          {:refused, edit.(send, %{"prompt" => ""}), edit.(send, %{"projectId" => nil}),
           edit.(schedule, %{"everyMs" => 30_000, "timeOfDay" => nil, "runAt" => nil})}

        _ ->
          :gone
      end

    result |> wrap() |> finish()
  end

  # A whole-view snapshot in flight while a flow that is no task in the
  # view is removed from it, as a task deleted at startup is before its
  # entry first reaches the view: the snapshot is stale, not applied.
  def absent_removal do
    flush()
    :ok = ScheduledTasks.refresh_all()
    flush()
    generation = GenServer.call(ScheduledTasks, :view_generation)
    snapshot = :sys.get_state(ScheduledTasks).view
    :ok = ScheduledTasks.refresh_flow("no-such-flow")
    reply = GenServer.call(ScheduledTasks, {:refresh_view, generation, snapshot})
    told = told?()
    {:ok, merged} = ScheduledTasks.subscribe(self())

    {:absent_removal, reply, told, Enum.map(merged, & &1["id"])} |> wrap() |> finish()
  end

  # A whole-view snapshot taken before a task's change (its flow's
  # rename, which the model's fields do not carry) and submitted after
  # it, as the startup refresh's worker can submit one after a save.
  # The settling `refresh_all/0` first brings the watchers' view up to
  # the flows a restart left it without, in this process rather than
  # the spawned worker's time.
  def stale_refresh(id) do
    flush()
    :ok = ScheduledTasks.refresh_all()
    flush()
    generation = GenServer.call(ScheduledTasks, :view_generation)
    snapshot = :sys.get_state(ScheduledTasks).view
    snapshot_title = snapshot |> Enum.find(&(&1["id"] == id)) |> then(&(&1 && &1["title"]))
    # The new name never repeats one this case renamed to before. The
    # generation cannot name it: a restart counts it from nought again, so
    # a later rename could land on the title the snapshot already holds —
    # a rename to the same name changes nothing, stales nothing, and the
    # snapshot below would rightly be answered `:ok`, not `:stale`.
    {:ok, _} = HalC2.Flows.rename(id, "Renamed #{System.unique_integer([:positive])}")
    flush()
    reply = GenServer.call(ScheduledTasks, {:refresh_view, generation, snapshot})
    told = told?()
    {:ok, merged} = ScheduledTasks.subscribe(self())
    watcher = for task <- merged, do: {task["id"], task["title"]}

    {:stale_refresh, reply, snapshot_title, watcher, told} |> wrap() |> finish()
  end

  # A fresh whole-view snapshot that changes nothing, submitted by hand
  # and through `refresh_all/0` itself.
  def unchanged_refresh do
    flush()
    :ok = ScheduledTasks.refresh_all()
    flush()
    generation = GenServer.call(ScheduledTasks, :view_generation)
    snapshot = :sys.get_state(ScheduledTasks).view
    reply = GenServer.call(ScheduledTasks, {:refresh_view, generation, snapshot})
    told = told?()
    :ok = ScheduledTasks.refresh_all()
    {:ok, merged} = ScheduledTasks.subscribe(self())

    {:unchanged_refresh, reply, told or told?(), Enum.map(merged, & &1["id"])}
    |> wrap()
    |> finish()
  end

  # A telling is sent before the call that caused it is answered, from
  # the same process, so it is already in this mailbox when the call
  # returns: an empty mailbox here is a receipt, not a wait.
  defp told? do
    receive do
      {:hal_c2_scheduled_tasks, _, _} -> true
    after
      0 -> false
    end
  end

  # A Stop that holds the thread's queue.
  def hold(thread) do
    flush()
    :persistent_term.put(@held, MapSet.put(:persistent_term.get(@held, MapSet.new()), thread))
    :ok |> wrap() |> finish()
  end

  # The held queue goes on: what waited in it runs, and is no longer queued.
  def release(thread) do
    flush()
    :persistent_term.put(@held, MapSet.delete(:persistent_term.get(@held, MapSet.new()), thread))
    thread |> settle_queued("completed") |> wrap() |> finish()
  end

  # The user cancels what waits in the thread's queue, which stays held.
  def cancel_queued(thread) do
    flush()
    thread |> settle_queued("cancelled") |> wrap() |> finish()
  end

  # The thread is deleted (one that had moved away too) or archived, and its clean-up
  # asks for its tasks. It is back afterwards, for later commands to bind tasks to.
  def thread_gone(thread, how) do
    flush()
    at = HalC2.Orchestration.Entities.now()

    fields =
      case how do
        :deleted -> %{"deletedAt" => at}
        :archived -> %{"archivedAt" => at}
        :moved -> %{"deletedAt" => at, "movedTo" => %{"mc" => "elsewhere"}}
      end

    set = fn fields ->
      fields = Map.merge(%{"id" => thread, "projectId" => "p1"}, fields)
      {:ok, _} = HalC2.Streams.commit(thread, :thread, [{"thread", thread, %{"s" => fields}}])
    end

    set.(fields)
    result = ScheduledTasks.delete_bound(thread)
    set.(Map.new(fields, fn {key, _} -> {key, nil} end))
    result |> wrap() |> finish()
  end

  defp settle_queued(thread, status) do
    changes =
      for %{"status" => "queued"} = run <-
            HalC2.StreamState.list(HalC2.Streams.state(thread), "run"),
          do: {"run", run["id"], %{"s" => %{run | "status" => status}}}

    if changes != [], do: {:ok, _} = HalC2.Streams.commit(thread, :thread, changes)
    :ok
  end

  # What HAL_C2_MC_NO_AUTO_ACTIONS sets when the MC starts.
  # A run's end reported as a thread would (`ScheduledTasks.run_ended/2`), about
  # a message sent now (`fresh`) or before any run of the task's started.
  def late_outcome(id, fresh) do
    flush()
    sent = if fresh, do: HalC2.Orchestration.Entities.now(), else: "2000-01-01T00:00:00.000Z"
    GenServer.cast(ScheduledTasks, {:outcome, id, sent, "The run was stopped."})
    _ = :sys.get_state(ScheduledTasks)
    :ok |> wrap() |> finish()
  end

  def set_auto(auto) do
    flush()
    Application.put_env(:hal_c2, :auto_actions, auto)

    {:ok, tasks} =
      ScheduledTasks.list() |> then(fn {:ok, %{"tasks" => t}} -> {:ok, view_of(t)} end)

    {:ok, tasks, []}
  end

  # The clock moves and the service ticks; every run it starts has been reported and
  # recorded when this returns.
  def advance(delta) do
    flush()
    :persistent_term.put(@clock, :persistent_term.get(@clock) + delta)
    tick_and_settle()
  end

  # Flows go down and come back while the clock moves past `delta`: `:before` the
  # tick, so the timer sees them down, or `:during` it, after the tick has started
  # its runs and before each reaches flows. Flows' boot arms the timer again as they
  # start; the tick here only makes the firing it caused land within the command.
  # `:live` stops only each run's flow `Live`, with the run's call in its mailbox.
  def flows_bounce(:live, delta) do
    flush()
    test = self()
    :persistent_term.put(@gate, :live)

    Application.put_env(:hal_c2, :flow_live_before_take, fn pid ->
      send(test, {:taking, pid, self()})
      receive(do: (:go -> :ok))
    end)

    :persistent_term.put(@clock, :persistent_term.get(@clock) + delta)
    send(ScheduledTasks, :tick)

    # A run whose last prompt still waits ends without reaching its Live.
    takers =
      for run <- Map.keys(:sys.get_state(ScheduledTasks).runs),
          taker = at_take(run),
          taker != :done,
          do: taker

    :persistent_term.erase(@gate)
    Application.delete_env(:hal_c2, :flow_live_before_take)

    for {live, run} <- takers do
      ref = Process.monitor(run)
      :ok = :sys.suspend(live)
      :erlang.trace(live, true, [:receive])
      send(run, :go)

      receive do
        {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, true}}} -> :ok
      after
        30_000 -> raise "a run's call never reached its flow's Live"
      end

      :erlang.trace(live, false, [:receive])
      :ok = DynamicSupervisor.terminate_child(HalC2.Flows.Lives, live)

      receive do
        {:DOWN, ^ref, :process, ^run, _} -> :ok
      after
        30_000 -> raise "a run whose Live stopped did not end"
      end
    end

    flush_traces()
    # The service has the runs' answers before this call's.
    :sys.get_state(ScheduledTasks)
    settle()
    {:ok, tasks, fired} = tick_and_settle()
    {{:flows_bounce, :live}, tasks, fired}
  end

  def flows_bounce(moment, delta) do
    flush()
    sup = Process.get({HalC2.Prop, :services})
    later = :persistent_term.get(@clock) + delta

    # The clock moves only once flows are down (`:before`) or the gate is up
    # (`:during`), so a tick of the service's own that lands in between can
    # neither see flows up past a missed slot nor start a run past the gate.
    case moment do
      :before ->
        :ok = Supervisor.terminate_child(sup, HalC2.Flows.Supervisor)
        :persistent_term.put(@clock, later)
        send(ScheduledTasks, :tick)
        :sys.get_state(ScheduledTasks)

      :during ->
        :persistent_term.put(@gate, self())
        :persistent_term.put(@clock, later)
        send(ScheduledTasks, :tick)
        # The tick has started every due run once the service answers. One whose
        # last prompt still waits ends without reaching the gate.
        pids =
          for run <- Map.keys(:sys.get_state(ScheduledTasks).runs),
              at_gate(run) == :gate,
              do: run

        :persistent_term.erase(@gate)
        :ok = Supervisor.terminate_child(sup, HalC2.Flows.Supervisor)
        for pid <- pids, do: send(pid, :go)
    end

    settle()
    fired_down = fired()

    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()

    held =
      for task <- Enum.sort_by(tasks, & &1["id"]),
          do: {task["id"], task["lastRunStatus"], task["runCount"]}

    {:ok, _} = Supervisor.restart_child(sup, HalC2.Flows.Supervisor)
    :ok = await_boot()
    {:ok, tasks, fired} = tick_and_settle()
    {{:flows_bounce, held, fired_down}, tasks, fired}
  end

  defp at_take(run) do
    ref = Process.monitor(run)

    receive do
      {:taking, live, ^run} ->
        Process.demonitor(ref, [:flush])
        {live, run}

      {:DOWN, ^ref, :process, ^run, _} ->
        :done
    after
      30_000 -> raise "a run neither reached its Live nor ended"
    end
  end

  defp flush_traces do
    receive do
      {:trace, _, _, _} -> flush_traces()
    after
      0 -> :ok
    end
  end

  defp at_gate(run) do
    ref = Process.monitor(run)

    receive do
      {:at_gate, ^run} ->
        Process.demonitor(ref, [:flush])
        :gate

      {:DOWN, ^ref, :process, ^run, _} ->
        :done
    after
      30_000 -> raise "a run neither reached the gate nor ended"
    end
  end

  # `HalC2.Flows.Boot` runs the boot in its `handle_continue/2` and answers a system
  # message only after it, so its state comes back once the boot has armed the timer.
  defp await_boot do
    {_, pid, _, _} =
      HalC2.Flows.Supervisor
      |> Supervisor.which_children()
      |> List.keyfind({HalC2.Flows.Boot, :start}, 0)

    _ = :sys.get_state(pid, 30_000)
    :ok
  end

  # The clock moves `delta` and the service ticks, and every run it starts ends at the
  # gate, before it fires: `:killed` as it began, or `:stopped` by the MC's stop, its
  # flows first (`{:shutdown, _}`), after which the service stops too and starts again
  # `later`.
  def cut_short(how, delta, later) do
    flush()
    :persistent_term.put(@gate, self())
    :persistent_term.put(@clock, :persistent_term.get(@clock) + delta)
    send(ScheduledTasks, :tick)

    runs =
      for run <- Map.keys(:sys.get_state(ScheduledTasks).runs),
          at_gate(run) == :gate,
          do: run

    :persistent_term.erase(@gate)

    for run <- runs do
      ref = Process.monitor(run)

      if how == :killed,
        do: Process.exit(run, :kill),
        else: send(run, {:stop, {:shutdown, :flows_stopped}})

      receive do
        {:DOWN, ^ref, :process, ^run, _} -> :ok
      after
        30_000 -> raise "a run ended at the gate did not stop"
      end
    end

    # The service has handled the runs' ends before this call.
    :sys.get_state(ScheduledTasks)
    settle()

    if how == :stopped do
      sup = Process.get({HalC2.Prop, :services})
      :ok = Supervisor.terminate_child(sup, ScheduledTasks)
      :persistent_term.put(@clock, :persistent_term.get(@clock) + later)
      {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
      {:ok, _} = ScheduledTasks.subscribe(self())
    end

    tick_and_settle()
  end

  @garbage %{
    "id" => "garbage",
    "enabled" => "yes",
    "nextRunAt" => 42,
    "runCount" => "many",
    "lastRunStatus" => "running",
    "schedule" => %{"type" => "interval", "everyMs" => 60_000},
    "flow" => %{"flowId" => 1}
  }

  # The service stops, a record it cannot read, shown running, joins its file, and it
  # starts again.
  def corrupt_restart(flow) do
    flush()
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, ScheduledTasks)
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")

    records =
      case File.read(path) do
        {:ok, text} -> text |> JSON.decode!() |> Enum.reject(&(&1["id"] == "garbage"))
        {:error, _} -> []
      end

    File.write!(path, JSON.encode!(records ++ [%{@garbage | "flow" => flow}]))
    {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
    {:ok, tasks, fired} = tick_and_settle()

    kept =
      for %{"id" => "garbage"} = record <- path |> File.read!() |> JSON.decode!(),
          do: record["lastRunStatus"]

    {{:garbage, kept}, tasks, fired}
  end

  # The saved tasks become `garbage`, while the service runs or as it starts. The user
  # tries to change task `id`, the clock moves and the service ticks; then the file is
  # what it was again, and the service ticks once more.
  def unreadable_file(moment, garbage, id, delta) do
    flush()
    sup = Process.get({HalC2.Prop, :services})
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    if moment == :starting, do: :ok = Supervisor.terminate_child(sup, ScheduledTasks)

    saved = File.read(path)
    File.rm(path)
    if garbage == :directory, do: File.mkdir!(path), else: File.write!(path, garbage)

    if moment == :starting do
      {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
      {:ok, _} = ScheduledTasks.subscribe(self())
      await_rejoined()
    end

    # A service already running finds out with the first change.
    listed = fn ->
      for task <- elem(ScheduledTasks.list(), 1)["tasks"], do: Map.delete(task, "triggerError")
    end

    before = listed.()
    schedule = %{"type" => "interval", "everyMs" => 60_000}

    refused =
      for change <- [
            fn ->
              ScheduledTasks.upsert(%{
                "id" => id,
                "title" => "x",
                "prompt" => "ok",
                "projectId" => "p1",
                "schedule" => schedule
              })
            end,
            fn -> ScheduledTasks.set_enabled(%{"id" => id, "enabled" => false}) end,
            fn -> ScheduledTasks.delete(%{"id" => id}) end
          ],
          do: change.()

    known? = Enum.any?(before, &(&1["id"] == id))

    refused? =
      Enum.all?(refused, fn {:error, %{"message" => message}} ->
        message =~ path or (not known? and message =~ "not found")
      end)

    unchanged? = listed.() == before
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    said? = Enum.all?(tasks, &(is_binary(&1["triggerError"]) and &1["triggerError"] =~ path))

    :persistent_term.put(@clock, :persistent_term.get(@clock) + delta)
    {:ok, _, held} = tick_and_settle()

    kept? =
      if garbage == :directory,
        do: File.ls(path) == {:ok, []},
        else: File.read(path) == {:ok, garbage}

    File.rm_rf!(path)
    with {:ok, text} <- saved, do: File.write!(path, text)
    # Taken in again, and only then compared: its flows arm in a process of their own.
    send(ScheduledTasks, :tick)
    await_rejoined()
    {:ok, tasks_after, late} = tick_and_settle()

    ids =
      case File.read(path) do
        {:ok, text} -> for %{"flow" => %{"flowId" => id}} <- JSON.decode!(text), do: id
        _ -> []
      end

    # Both ticks' runs together, so one that fired in each shows twice.
    {{:unreadable_file, refused?, unchanged?, said?, kept?, ids, held}, tasks_after,
     Enum.sort(held ++ late)}
  end

  # The file stops taking writes, as the service runs or before it starts: its folder is
  # read-only (`:folder`), or a directory is where the new file is written. `first` is
  # the change that finds it out; then changes to task `id` are tried, the clock moves
  # past `delta`, the file takes writes again, and the service restarts.
  def unwritable_file(moment, how, first, id, delta) do
    flush()
    sup = Process.get({HalC2.Prop, :services})
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    # There from the start, so what a failed write leaves can be compared.
    :ok = ScheduledTasks.reconcile_pages("none")
    if moment == :starting, do: :ok = Supervisor.terminate_child(sup, ScheduledTasks)
    saved = File.read!(path)
    block(how, path)

    try do
      if moment == :starting do
        {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
        {:ok, _} = ScheduledTasks.subscribe(self())
        await_rejoined()
      end

      scheduler = Process.whereis(ScheduledTasks)
      answer = change(first)
      # A first change that was refused, or changed nothing, wrote nothing.
      :ok = ScheduledTasks.reconcile_pages("none")
      before = ScheduledTasks.list()
      {:ok, %{"tasks" => tasks}} = before
      why = "could not write #{path}"

      refused =
        for later <- [
              {:upsert, [id, {:interval, 60_000}, true, "ok", false]},
              {:set_enabled, [id, false]},
              {:delete, [id]}
            ],
            do: change(later)

      known? = Enum.any?(tasks, &(&1["id"] == id))

      refused? =
        Enum.all?(refused, fn
          {:error, %{"message" => message}} ->
            message =~ why or (not known? and message =~ "not found")

          _ ->
            false
        end)

      unchanged? = ScheduledTasks.list() == before
      said? = Enum.all?(tasks, &(is_binary(&1["triggerError"]) and &1["triggerError"] =~ why))

      :persistent_term.put(@clock, :persistent_term.get(@clock) + delta)
      {:ok, _, held} = tick_and_settle()
      kept? = File.read!(path) == saved
      lived? = Process.whereis(ScheduledTasks) == scheduler

      unblock(how, path)
      send(ScheduledTasks, :tick)
      :sys.get_state(ScheduledTasks)
      {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
      cleared? = not Enum.any?(tasks, & &1["triggerError"])
      ids = for %{"flow" => %{"flowId" => id}} <- JSON.decode!(File.read!(path)), do: id
      # What was saved is all a restart has.
      {:ok, tasks_after, []} = restart_after(0)

      checks = [
        refused: refused?,
        unchanged: unchanged?,
        said: said?,
        kept: kept?,
        lived: lived?,
        cleared: cleared?
      ]

      {{:unwritable_file, answer, checks, ids}, tasks_after, held}
    after
      unblock(how, path)
    end
  end

  defp block(:folder, path), do: path |> Path.dirname() |> File.chmod!(0o555)
  defp block(:in_the_way, path), do: File.mkdir!(path <> ".tmp")

  defp unblock(:folder, path), do: path |> Path.dirname() |> File.chmod!(0o755)
  defp unblock(:in_the_way, path), do: File.rmdir(path <> ".tmp")

  # Waits until the processes the service started to arm its flows again have ended.
  defp await_rejoined do
    :sys.get_state(ScheduledTasks)
    scheduler = Process.whereis(ScheduledTasks)

    for pid <- Process.list(), Process.info(pid, :parent) == {:parent, scheduler} do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        30_000 -> raise "the flows were not armed again"
      end
    end
  end

  # The service stops, task `id`'s record gets a next run that is not one, and `count`
  # for its run count, and the service starts again; its flow arms the task.
  def garbled_record(id, count) do
    flush()
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, ScheduledTasks)
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")

    garbled =
      if count == :kept, do: %{"nextRunAt" => 42}, else: %{"nextRunAt" => 42, "runCount" => count}

    on? = match?(%{"enabled" => true}, HalC2.Flows.get(id))

    with true <- on?, {:ok, text} <- File.read(path) do
      records =
        for record <- JSON.decode!(text),
            do:
              if(match?(%{"flow" => %{"flowId" => ^id}}, record),
                do: Map.merge(record, garbled),
                else: record
              )

      File.write!(path, JSON.encode!(records))
    end

    {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
    if on?, do: HalC2.Flows.Live.rearm(id)
    tick_and_settle()
  end

  # The service stops, the clock moves while it is down, and it starts again.
  def restart_after(delta) do
    flush()
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, ScheduledTasks)
    :persistent_term.put(@clock, :persistent_term.get(@clock) + delta)
    {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
    tick_and_settle()
  end

  defp tick_and_settle do
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
    settle()

    {:ok, tasks} =
      ScheduledTasks.list() |> then(fn {:ok, %{"tasks" => t}} -> {:ok, view_of(t)} end)

    {:ok, tasks, fired()}
  end

  # Waits, on the service's own notifications, until no run is in flight.
  defp settle do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()

    if Enum.any?(tasks, &(&1["lastRunStatus"] == "running")) do
      receive do
        {:hal_c2_scheduled_tasks, _node, _tasks} -> settle()
      after
        5_000 -> :timeout
      end
    else
      :ok
    end
  end

  defp flush do
    receive do
      {:hal_c2_scheduled_tasks, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp schedule_input({:interval, ms}), do: %{"type" => "interval", "everyMs" => ms}
  defp schedule_input({:once, at}), do: %{"type" => "once", "runAt" => iso(at)}

  defp schedule_input({:fixed, time, weekdays}),
    do: %{"type" => "fixed_time", "timeOfDay" => time, "weekdays" => weekdays}
end
