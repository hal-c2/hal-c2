defmodule HalC2.ContinuationDeliveryPropTest do
  @moduledoc """
  A state machine over one thread whose turn a restart cut off, with the continuation
  `Recovery.continue/0` asked of it recorded but not yet run, while the thread is
  archived and unarchived, set to another provider and back, sent a newer message, and
  its project's `continueThreadsAfterServerUpdate` turned off and on:

  - when the continuation's effect runs (`Recovery.deliverable?/2`), it is sent only if
    the thread is still not archived, on the provider the turn ran on, with nothing
    newer sent, and its project still continues threads;
  - and only if the thread is not settled or snoozed, and the cut-off turn was not
    waiting on the user (a request still open, or one the restart closed) and had not
    been answered already (its provider turn had ended), as upstream #18461 asks;
  - and only if it would not be the fourth continuation in a row with nothing from the
    user between them (upstream #18461), where a continued run that worked longer than
    five minutes before it was cut off breaks the row (upstream #20306), unless the MC
    lost its process (`cutOffBy` "restart"), which counts however long it worked, and a
    run a clean shutdown cut off neither counts nor breaks the row (upstream #25603);
  - except that one whose message is in already (a retry after it was sent) always
    goes on, so the retry finds it sent rather than reporting it dropped.

  The turn cut off is extended by `cut/4`: the user's turn, or a continuation of the
  last one, each cut off after a minute or after ten, by a restart, a clean shutdown, or
  an MC from before runs said which.

  A continuation that was sent also fails to start (`HalC2.Orchestration.ContinuationRetry`,
  upstream #27222), before its provider took the prompt, after it may have, or refused for
  good, and the retries it leads to fail, start and are cut off in turn:

  - it waits to be sent again only if its prompt never reached the provider, the thread
    was still to be continued as it failed, and it is not the third in a row to fail so;
  - a sweep sends it once the wait is over, and only then, if the thread is still to be
    continued, and gives it up otherwise;
  - the wait outlasts a restart of the MC, which sends nothing itself;
  - after a stop, or a newer message, nothing is sent, not even a retry the sweep had
    already decided to send;
  - no wait outlives its run: once another run of the thread starts, the retry or any
    other, the thread keeps nothing of it;
  - a failed start neither counts towards the limit of continuations nor breaks the row.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{ContinuationRetry, Recovery, TurnWriter}
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"

  # The runtimes' supervisor and each runtime under it, which takes a turn and does nothing:
  # a retry that was sent stays starting until `fail/3` or `cut/4` ends it.
  defmodule Silent do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: HalC2.Codex.Supervisor)
    def init(_), do: {:ok, nil}
    def handle_call({:start_child, _}, _, state), do: {:reply, {:ok, self()}, state}
    def handle_call({:start_turn, _}, _, state), do: {:reply, :ok, state}
  end

  property "a continuation is sent only if it is still wanted when it runs, and not in a loop",
    numtests: HalC2.Prop.numtests(300),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("continuation-delivery")

            HalC2.Prop.start_services([
              Silent,
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Settings
            ])

            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds) ++ swept(history))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # The thread starts on the cut-off turn's provider, unarchived, with its project
  # continuing threads and nothing sent since. runs: the ordinal of the thread's last
  # run; current: that of the run cut off; chain: the quick continuations in a row that
  # led to it; asked: what the cut-off run asked the user (nil, `:open` or `:closed`, as
  # the restart closed it); ended: its provider turn had ended. phase: `:cut`, `:failed`
  # once a continuation of it failed to start, which is then the current run, or
  # `:starting` while the retry of that one starts; failures: how many failed so in a row;
  # waiting: whether the last is to be sent again.
  def initial_state,
    do: %{
      archived: false,
      settled: false,
      snoozed: false,
      asked: nil,
      ended: false,
      provider: "claudeAgent",
      setting: true,
      runs: 1,
      current: 1,
      chain: 0,
      newer: false,
      sent: false,
      phase: :cut,
      failures: 0,
      waiting: false
    }

  # Cuts come often, and mostly as quick continuations, so rows of them reach the limit.
  def command(state), do: frequency(changes(state) ++ steps(state))

  defp changes(state),
    do: [
      {1, {:call, __MODULE__, :archive, [not state.archived]}},
      {1, {:call, __MODULE__, :provider, [oneof(["claudeAgent", "codex"])]}},
      {1, {:call, __MODULE__, :setting, [boolean()]}},
      {1, {:call, __MODULE__, :settle, [boolean()]}},
      {1, {:call, __MODULE__, :snooze, [boolean()]}}
    ]

  defp steps(%{phase: :cut} = state) do
    [
      {1, {:call, __MODULE__, :ask, [state.current, oneof([:open, :closed, :answered, :older])]}},
      {1, {:call, __MODULE__, :end_turn, [state.current]}},
      {3, {:call, __MODULE__, :deliver, [state.current]}}
    ] ++
      if(state.sent or state.newer,
        do: [],
        else:
          [
            {1, {:call, __MODULE__, :sent, [state.runs + 1, state.current]}},
            {4, {:call, __MODULE__, :fail, [state.runs + 1, state.current, failure()]}},
            {6,
             {:call, __MODULE__, :cut,
              [
                state.runs + 1,
                frequency([{1, :user}, {4, {:continues, state.current}}]),
                quick(),
                cut_off_by()
              ]}}
          ] ++ newer_message(state)
      )
  end

  defp steps(%{phase: :starting} = state),
    do: [
      {8, {:call, __MODULE__, :fail, [state.runs, state.current, failure()]}},
      {4,
       {:call, __MODULE__, :cut, [state.runs, {:continues, state.current}, quick(), cut_off_by()]}}
    ]

  defp steps(%{phase: :failed, waiting: true} = state),
    do:
      [
        {8, {:call, __MODULE__, :sweep, [:due]}},
        {2, {:call, __MODULE__, :sweep, [:early]}},
        {3, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :stop, []}}
      ] ++ newer_message(state)

  defp steps(%{phase: :failed} = state),
    do:
      [{2, {:call, __MODULE__, :sweep, [:due]}}] ++
        if(state.newer,
          do: [],
          else: [{4, {:call, __MODULE__, :cut, [state.runs + 1, :user, quick(), cut_off_by()]}}]
        )

  # An archived thread takes no message.
  defp newer_message(%{archived: true}), do: []
  defp newer_message(state), do: [{1, {:call, __MODULE__, :newer, [state.runs + 1]}}]

  defp quick, do: frequency([{3, true}, {1, false}])
  defp cut_off_by, do: oneof([nil, "restart", "shutdown"])
  defp failure, do: frequency([{6, :untaken}, {1, :taken}, {1, :refused}])

  # What `steps/1` offers in `state`, so shrinking keeps to it.
  def precondition(%{phase: :cut} = state, {:call, _, name, [n | _]})
      when name in [:deliver, :ask, :end_turn],
      do: n == state.current

  def precondition(_state, {:call, _, name, _}) when name in [:deliver, :ask, :end_turn],
    do: false

  def precondition(state, {:call, _, :newer, [n]}),
    do:
      not (state.sent or state.newer or state.archived) and state.phase != :starting and
        n == state.runs + 1

  def precondition(state, {:call, _, :sent, [n, current]}),
    do:
      state.phase == :cut and not (state.sent or state.newer) and n == state.runs + 1 and
        current == state.current

  def precondition(state, {:call, _, :fail, [n, current, _]}),
    do: current == state.current and n == next_run(state)

  def precondition(%{phase: :failed} = state, {:call, _, :cut, [n, how, _, _]}),
    do: not (state.waiting or state.newer) and how == :user and n == state.runs + 1

  def precondition(state, {:call, _, :cut, [n, how, _, _]}),
    do:
      n == next_run(state) and
        (how == {:continues, state.current} or (how == :user and state.phase == :cut))

  def precondition(state, {:call, _, :sweep, [:due]}), do: state.phase == :failed

  def precondition(state, {:call, _, name, _}) when name in [:sweep, :restart, :stop],
    do: state.waiting

  def precondition(_state, _call), do: true

  # The run that continues the current one, or nil when none can: the retry that starts, or
  # one more.
  defp next_run(%{phase: :starting} = state), do: state.runs
  defp next_run(%{phase: :cut, sent: false, newer: false} = state), do: state.runs + 1
  defp next_run(_state), do: nil

  def next_state(state, _result, {:call, _, :archive, [archived]}),
    do: %{state | archived: archived}

  def next_state(state, _result, {:call, _, :provider, [provider]}),
    do: %{state | provider: provider}

  def next_state(state, _result, {:call, _, :setting, [on]}), do: %{state | setting: on}
  def next_state(state, _result, {:call, _, :settle, [on]}), do: %{state | settled: on}
  def next_state(state, _result, {:call, _, :snooze, [on]}), do: %{state | snoozed: on}
  def next_state(state, _result, {:call, _, :end_turn, _}), do: %{state | ended: true}

  # A request answered, or one an earlier restart closed, does not count; the first that
  # does stays.
  def next_state(state, _result, {:call, _, :ask, [_, how]}),
    do: %{state | asked: state.asked || if(how in [:open, :closed], do: how)}

  def next_state(state, _result, {:call, _, :newer, [n]}),
    do: %{state | runs: n, newer: true, waiting: false}

  def next_state(state, _result, {:call, _, :sent, [n, _]}), do: %{state | runs: n, sent: true}

  def next_state(state, _result, {:call, _, :cut, [n, how, quick, by]}) do
    chain =
      case {how, by} do
        {:user, _} -> 0
        {_, "restart"} -> state.chain + 1
        {_, "shutdown"} -> state.chain
        {_, nil} -> if quick, do: state.chain + 1, else: 0
      end

    %{
      state
      | runs: n,
        current: n,
        chain: chain,
        asked: nil,
        ended: false,
        phase: :cut,
        failures: 0,
        waiting: false
    }
  end

  # The continuation is a run of its own, so what the cut-off one asked is behind it.
  def next_state(state, _result, {:call, _, :fail, [n, _, how]}) do
    state = %{state | runs: n, current: n, asked: nil, ended: false, phase: :failed}
    waiting = how == :untaken and state.failures < 2 and wanted?(state)
    %{state | failures: state.failures + 1, waiting: waiting}
  end

  def next_state(state, _result, {:call, _, :sweep, [:early]}), do: state

  def next_state(state, _result, {:call, _, :sweep, [:due]}) do
    if state.waiting and wanted?(state),
      do: %{state | phase: :starting, runs: state.runs + 1, waiting: false},
      else: %{state | waiting: false}
  end

  def next_state(state, _result, {:call, _, :stop, []}), do: %{state | waiting: false}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :deliver, _}, deliverable),
    do: deliverable == (state.sent or wanted?(state))

  # Each says whether the thread waits after it, how many runs it has, and whether it
  # still holds the wait of a run that is not its latest.
  def postcondition(state, {:call, _, name, _} = call, result)
      when name in [:fail, :sweep, :restart, :stop, :newer] do
    next = next_state(state, result, call)
    result == {next.waiting, next.runs, false}
  end

  def postcondition(_state, _call, _result), do: true

  # How often a sweep sent a retry, for the statistics.
  defp swept(history) do
    for {%{waiting: true, runs: runs, newer: false}, {waiting, after_it, _}} <- history,
        is_boolean(waiting) and after_it == runs + 1,
        do: :retry_sent
  end

  defp wanted?(state),
    do:
      not state.archived and state.provider == "claudeAgent" and state.setting and
        not state.settled and not state.snoozed and state.asked == nil and not state.ended and
        not state.newer and state.chain < 3

  # --- commands -------------------------------------------------------------------

  def archive(true), do: patch_thread(%{"archivedAt" => "2026-01-01T01:00:00.000Z"})
  def archive(false), do: patch_thread(%{"archivedAt" => nil})

  def provider(instance),
    do: patch_thread(%{"modelSelection" => %{"instanceId" => instance, "model" => "m"}})

  def setting(on) do
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"continueThreadsAfterServerUpdate" => on}, version)
    :ok
  end

  def settle(true), do: patch_thread(%{"settledOverride" => "settled"})
  def settle(false), do: patch_thread(%{"settledOverride" => "active"})

  def snooze(true),
    do:
      patch_thread(%{
        "snoozedUntil" => DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()
      })

  def snooze(false), do: patch_thread(%{"snoozedUntil" => nil})

  # The cut-off run `n` asked the user something, under its root node: a request still
  # open, one the restart closed as it ended the run, one the user answered, or one an
  # earlier restart closed.
  def ask(n, how) do
    id = "runtime-request:#{n}:#{System.unique_integer([:positive])}"

    ended =
      HalC2.Streams.state(@thread)
      |> StreamState.fetch("run", run_id(n))
      |> Map.fetch!("completedAt")

    {status, resolved} =
      case how do
        :open -> {"pending", nil}
        :closed -> {"expired", ended}
        :answered -> {"resolved", ended}
        :older -> {"expired", at(n, 0)}
      end

    commit([
      {"runtime-request", id,
       %{
         "id" => id,
         "nodeId" => "node-#{n}",
         "kind" => "approval",
         "status" => status,
         "resolvedAt" => resolved
       }}
    ])
  end

  # The cut-off run `n`'s provider turn had ended before the restart.
  def end_turn(n),
    do: commit([{"provider-turn", "provider-turn-#{n}", %{"status" => "completed"}}])

  # The user sends a message, which runs after the cut-off turn and is answered.
  def newer(n) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @thread,
        "messageId" => "msg-#{n}",
        "text" => "Something else.",
        "createdBy" => "user",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    commit([run(n, "completed", "msg-#{n}", 1)])
    outcome()
  end

  # The continuation's own message went in, and its run started; the effect then runs
  # again, as after a crash before it was marked done.
  def sent(n, current) do
    message = continuation(current)

    commit([
      run(n, "running", message, nil),
      {"message", message,
       %{
         "id" => message,
         "role" => "user",
         "text" => "Continue where you left off.",
         "runId" => "run-#{n}",
         "createdAt" => at(n, 0)
       }}
    ])
  end

  # Run `n` is the user's turn, or the continuation of the turn cut off before it, and is
  # cut off in turn, a minute or ten minutes after it starts, by `by` (nil: an MC from
  # before runs said what cut them off).
  def cut(n, how, quick, by) do
    message = if how == :user, do: "msg-#{n}", else: continuation(elem(how, 1))
    {"run", id, run} = run(n, "interrupted", message, if(quick, do: 1, else: 10))
    run = if by, do: Map.put(run, "cutOffBy", by), else: run
    commit([{"run", id, run} | turn(n)])
  end

  # The continuation of run `current`, run `n`, fails to start: its prompt never reached
  # the provider, the provider's turn was recorded and may have it, or it was refused for
  # good. A retry the sweep sent is there already.
  def fail(n, current, how) do
    unless run_id(n) do
      message = continuation(current)
      {"run", id, run} = run(n, "starting", message, nil)

      commit([
        {"run", id, Map.merge(run, %{"startedAt" => nil, "threadId" => @thread})},
        {"run-attempt", "attempt-#{n}",
         %{
           "id" => "attempt-#{n}",
           "runId" => id,
           "status" => "starting",
           "providerInstanceId" => "claudeAgent"
         }},
        {"node", "node-#{n}", %{"id" => "node-#{n}", "runId" => id, "status" => "pending"}},
        {"message", message,
         %{
           "id" => message,
           "role" => "user",
           "text" => "Continue where you left off.",
           "runId" => id,
           "createdAt" => at(n, 0)
         }}
      ])
    end

    id = run_id(n)
    run = StreamState.fetch(HalC2.Streams.state(@thread), "run", id)

    if how == :taken do
      # As `TurnWriter.started/1` records it.
      turn = "provider-turn-#{n}"
      attempt = run["activeAttemptId"]

      commit([
        {"provider-turn", turn,
         %{"id" => turn, "runAttemptId" => attempt, "status" => "running"}},
        {"run-attempt", attempt, %{"status" => "running", "providerTurnId" => turn}},
        {"run", id, %{"status" => "running", "startedAt" => at(n, 0)}}
      ])
    end

    opts = if how == :refused, do: [unsent: :refused], else: []
    TurnWriter.abandon(@thread, id, "failed", "The provider went away.", opts)
    outcome()
  end

  # A sweep once the wait is over (long after, when there is none), or just before.
  def sweep(time) do
    HalC2.Streams.flush_shell(@thread)
    due = if wait(), do: HalC2.Projection.JS.epoch_ms(wait()["dueAt"]), else: 0
    due = max(due, System.system_time(:millisecond))
    ContinuationRetry.sweep(if(time == :early, do: due - 1, else: due + 3_600_000))
    outcome()
  end

  # The MC restarts, and boot looks for what it cut off.
  def restart do
    HalC2.Prop.restart_service(HalC2.Shell)
    HalC2.Prop.restart_service(HalC2.Streams)
    Recovery.run()
    Recovery.continue()
    outcome()
  end

  # The user stops the thread after a sweep decided to send the retry and before it did.
  def stop do
    retry = Recovery.retry(@thread, wait()["runId"])
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @thread})
    if retry, do: {:error, _} = Orchestration.dispatch(retry)
    HalC2.Streams.flush_shell(@thread)
    ContinuationRetry.sweep(System.system_time(:millisecond) + 3_600_000)
    outcome()
  end

  def deliver(n), do: Recovery.deliverable?(@thread, run_id(n))

  # --- helpers --------------------------------------------------------------------

  defp setup do
    # The model has no update that asked for continuations: pin the boot's answer
    # (`HalC2.Upgrade.continue_threads?/0`, a persistent term other properties in
    # this VM can leave set) to none, or `deliverable?/2` ignores the setting.
    :persistent_term.erase({HalC2.Upgrade, :continue_threads})
    setting(true)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @thread,
        "projectId" => "project-1",
        "title" => "Cut off",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "m"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    commit([run(1, "interrupted", "msg-1", 1) | turn(1)])
  end

  # The root node, attempt and provider turn of run `n`, which the restart interrupted.
  defp turn(n) do
    run = run_id(n) || "run-#{n}"

    [
      {"node", "node-#{n}", %{"id" => "node-#{n}", "runId" => run, "status" => "interrupted"}},
      {"run-attempt", "attempt-#{n}",
       %{"id" => "attempt-#{n}", "runId" => run, "providerTurnId" => "provider-turn-#{n}"}},
      {"provider-turn", "provider-turn-#{n}",
       %{"id" => "provider-turn-#{n}", "runId" => run, "status" => "interrupted"}}
    ]
  end

  defp continuation(n), do: "message:restart-continuation:#{run_id(n)}"

  # The id of the thread's run `n`, which the MC chose if it sent it.
  defp run_id(n) do
    @thread
    |> HalC2.Streams.state()
    |> StreamState.list("run")
    |> Enum.find_value(&(&1["ordinal"] == n && &1["id"]))
  end

  defp wait,
    do: StreamState.get(HalC2.Streams.state(@thread), "thread")[@thread]["continuationRetry"]

  defp outcome do
    state = HalC2.Streams.state(@thread)
    runs = StreamState.list(state, "run")
    latest = HalC2.Projection.Shell.latest_run(runs)
    outlived = wait() != nil and wait()["runId"] != latest["id"]
    {ContinuationRetry.waiting?(state), length(runs), outlived}
  end

  # Run `n`, which `message` started, ended `minutes` after it started (nil: still runs).
  defp run(n, status, message, minutes) do
    id = run_id(n) || "run-#{n}"

    {"run", id,
     %{
       "id" => id,
       "ordinal" => n,
       "status" => status,
       "userMessageId" => message,
       "rootNodeId" => "node-#{n}",
       "activeAttemptId" => "attempt-#{n}",
       "providerInstanceId" => "claudeAgent",
       "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "m"},
       "requestedAt" => at(n, 0),
       "startedAt" => at(n, 0),
       "completedAt" => minutes && at(n, minutes),
       "updatedAt" => at(n, minutes || 0)
     }}
  end

  defp patch_thread(fields), do: commit([{"thread", @thread, fields}])

  # Each run starts twenty minutes after the one before it.
  defp at(n, minutes),
    do:
      ~U[2026-01-01 00:00:00.000Z]
      |> DateTime.add((n * 20 + minutes) * 60, :second)
      |> DateTime.to_iso8601()

  defp commit(entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        @thread,
        :thread,
        for({kind, id, s} <- entities, do: {kind, id, %{"s" => s}})
      )

    :ok
  end
end
