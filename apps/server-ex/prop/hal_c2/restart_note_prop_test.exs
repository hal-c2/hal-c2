defmodule HalC2.RestartNotePropTest do
  @moduledoc """
  A state machine over one thread whose turns finish with background work left running
  (a command, a subagent, commands a subagent that is done left running, a monitor, a
  monitor that runs for the life of the session, or a task the thread delegated),
  that work ending, the idle release stopping the thread's session, whose process had died
  (`Orchestration.release_session/1`), and the MC restarting (`Recovery.run/0`), as
  upstream #15604 asks:

  - a release ends that work, keeping the note a restart would: after it, a restart finds
    nothing left to name; one made while the MC stops leaves the work to the next boot,
    and one while a run is starting is refused;

  - a restart ends whatever of the finished latest turn's work was still running;
  - it asks to wake the thread about that work only when its session was not released
    before the stop (a released session's work was gone already, only its records left);
  - the next turn the thread starts hears what the restart or release ended, once, naming each
    piece of that work (the `<server_restart>` section `Handoff.plan/6` builds from the
    thread's `restartNote`), and the turn after it does not; a turn the restart's own
    continuation starts, whose message says so, consumes the note without repeating it;
    a scheduled task's fresh-session run (`Handoff.fresh_session/6`) hears it as the
    user's turn would, and a fresh session the user sends, which starts with its message
    alone, consumes it unheard;
  - a turn its provider never confirms (one that could not start, or a prompt it never
    started a turn for) hears the note and leaves it to the next, whichever unconfirmed
    turn before it confirms late;
  - commands a subagent left running are named as the subagent, by the id that resumes it,
    and never by their own command line, which the thread did not start;
  - a session-long monitor or a delegated task, which runs on in its own thread, is
    never named, and a restart leaves the task running;
  - a wake (`HalC2.Orchestration.Wake`) whose run had not reached its provider when the
    MC stopped is cancelled, and does not hide the turn before it: that turn's ended
    work is still named and woken for;
  - a message the user sent whose run had not reached its provider when the MC stopped
    waits in the held queue, as not yet sent (no user turn in the transcript), over
    every later restart too (upstream #30560), and does not hide the turn before it
    either.

  The runs are written to the stream as the turn writer leaves them, with no provider
  behind them, and the MC takes no automatic actions, so the wake is read from what
  `Recovery.run/0` kept for `continue/0` rather than sent.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{Handoff, Recovery, TurnWriter}
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"
  @provider_thread "provider-thread:claudeAgent:t1"
  @session "provider-session:claudeAgent:t1"
  @kinds [:command, :subagent, :owned, :monitor, :persistent, :delegated]
  # The command a subagent left running.
  @owned "npm run watch"
  @plan_fields Enum.sort(
                 ~w(changes context fallback fork handed_history hold new_conversation refusal sent_tokens unconfirmed_since)a
               )

  property "a restart's note about ended background work reaches the next turn once",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("restart-note")
            Application.put_env(:hal_c2, :auto_actions, false)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell
            ])

            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :auto_actions)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # runs: the ordinal of the thread's last run; last: that of its last turn; open: the
  # last turn's work still running, as the agent would hear it named (nil for a
  # session-long monitor); released: the session was stopped since; note: the work the
  # next turn hears the restart or release ended; wake: a wake run still starting; sent: a run of
  # the user's message still starting; held: the runs of such messages a restart held.
  def initial_state,
    do: %{
      runs: 0,
      last: 0,
      open: [],
      released: false,
      note: nil,
      wake: nil,
      sent: nil,
      held: []
    }

  def command(state) do
    frequency(
      [
        {3, {:call, __MODULE__, :restart, []}}
      ] ++
        if(starting?(state),
          do: [],
          else: [
            {4, {:call, __MODULE__, :turn, [state.runs + 1, work(), started_by(state)]}},
            {2, {:call, __MODULE__, :send, [state.runs + 1]}}
          ]
        ) ++
        if(starting?(state) or state.open != [],
          do: [],
          else: [{2, {:call, __MODULE__, :lose, [state.runs + 1, started_by(state)]}}]
        ) ++
        if(starting?(state) or state.runs == 0,
          do: [],
          else: [{2, {:call, __MODULE__, :wake, [state.runs + 1]}}]
        ) ++
        if(state.runs == 0, do: [], else: [{2, {:call, __MODULE__, :release, [boolean()]}}]) ++
        if(state.open == [], do: [], else: [{2, {:call, __MODULE__, :end_work, [state.last]}}])
    )
  end

  defp work, do: resize(3, list(oneof(@kinds)))

  # What starts the turn: the user, a scheduled task's fresh session, one the user sends
  # as a fresh session (refused while work runs in the background), or, once a restart
  # left a note, the continuation it asked for (a continuation not sent leaves the note
  # to the next turn).
  defp started_by(state) do
    frequency(
      [{3, :user}, {1, :scheduled}] ++
        if(state.open == [], do: [{1, :fresh}], else: []) ++
        if(state.note, do: [{1, :continuation}], else: [])
    )
  end

  def precondition(state, {:call, _, :turn, [n, _, how]}),
    do: not starting?(state) and n == state.runs + 1 and (how != :fresh or state.open == [])

  # A run that failed names no work an earlier one left, so it follows none.
  def precondition(state, {:call, _, :lose, [n, _]}),
    do: not starting?(state) and state.open == [] and n == state.runs + 1

  def precondition(state, {:call, _, :send, [n]}),
    do: not starting?(state) and n == state.runs + 1

  def precondition(state, {:call, _, :wake, [n]}),
    do: not starting?(state) and state.runs > 0 and n == state.runs + 1

  def precondition(state, {:call, _, :release, _}), do: state.runs > 0
  def precondition(state, {:call, _, :end_work, [n]}), do: state.open != [] and n == state.last
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :turn, [n, kinds, _]}),
    do: %{state | runs: n, last: n, open: Enum.map(kinds, &named/1), released: false, note: nil}

  def next_state(state, _result, {:call, _, :lose, [n, _]}),
    do: %{state | runs: n, last: n, released: false}

  def next_state(state, _result, {:call, _, :wake, [n]}), do: %{state | runs: n, wake: n}
  def next_state(state, _result, {:call, _, :send, [n]}), do: %{state | runs: n, sent: n}

  def next_state(state, _result, {:call, _, :release, [stopping?]}) do
    cond do
      starting?(state) -> state
      stopping? -> %{state | released: true}
      true -> %{state | released: true, open: [], note: noted(state)}
    end
  end

  def next_state(state, _result, {:call, _, :end_work, _}), do: %{state | open: []}

  def next_state(state, _result, {:call, _, :restart, _}) do
    held = if state.sent, do: [state.sent | state.held], else: state.held

    case ended(state) do
      [] -> %{state | open: [], wake: nil, sent: nil, held: held}
      work -> %{state | open: [], note: work, wake: nil, sent: nil, held: held}
    end
  end

  # A run is still starting, so the thread starts no other.
  defp starting?(state), do: state.wake != nil or state.sent != nil

  # The work a restart or release ends that the agent hears named.
  defp ended(state), do: Enum.reject(state.open, &is_nil/1)

  # What the next turn hears once that work is ended.
  defp noted(state), do: if(ended(state) == [], do: state.note, else: ended(state))

  defp noted?(nil, note), do: note == nil

  defp noted?(work, note),
    do:
      is_binary(note) and Enum.all?(work, &String.contains?(note, &1)) and
        not String.contains?(note, @owned)

  def postcondition(state, {:call, _, :turn, [_, _, how]}, context),
    do: hears?(state, how, context)

  def postcondition(state, {:call, _, :lose, [_, how]}, context),
    do: hears?(state, how, context)

  def postcondition(state, {:call, _, :restart, _}, %{
        woken: woken,
        note: note,
        running: running,
        wakes: wakes,
        sent: sent
      }) do
    work = ended(state)
    held = if state.sent, do: [state.sent | state.held], else: state.held

    running == [] and woken == (work != [] and not state.released) and
      Enum.all?(wakes, &(&1 == "cancelled")) and
      sent == Map.new(held, &{&1, {"queued", true, false}}) and
      noted?(noted(state), note) and
      not String.contains?(note || "", "Keep the session")
  end

  def postcondition(state, {:call, _, :release, [stopping?]}, {reply, note, running}) do
    cond do
      starting?(state) -> reply == :busy and noted?(state.note, note)
      stopping? -> reply == :ok and noted?(state.note, note)
      true -> reply == :ok and noted?(noted(state), note) and running == []
    end
  end

  def postcondition(_state, _call, _result), do: true

  # How the agent hears each kind named; a session-long monitor is not waited on, and a
  # delegated task is the caller's, not background work.
  defp named(:command), do: "the command `npm run build`"
  defp named(:subagent), do: ~s(the subagent "Survey the repo")
  defp named(:owned), do: ~s(the subagent "Map the code" (id `agent-map`\))
  defp named(:monitor), do: ~s(the monitor "Watch the dev log")
  defp named(:persistent), do: nil
  defp named(:delegated), do: nil

  # What the prompt says of the ended work: its note when one is due, else nothing. A
  # fresh session the user sends hears nothing from before it, and neither does the next.
  defp hears?(state, how, context) do
    case if(how in [:continuation, :fresh], do: nil, else: state.note) do
      nil ->
        context == nil or not String.contains?(context, "<server_restart>")

      work ->
        is_binary(context) and String.contains?(context, "<server_restart>") and
          Enum.all?(work, &String.contains?(context, &1)) and
          not String.contains?(context, @owned)
    end
  end

  # --- commands -------------------------------------------------------------------

  # Turn `n` starts, which hands over what the thread's context holds for it, its
  # provider confirms it, and it finishes with `kinds` left running in the background.
  # Returns the context.
  def turn(n, kinds, how) do
    run = "run-#{n}"
    context = hand_over(n, how)
    confirm(n)

    items =
      for {kind, i} <- Enum.with_index(kinds),
          id = "item-#{n}-#{i}",
          entity <- [{"turn-item", id, item(kind, id, run, n * 10 + i)} | task(kind, id, run)],
          do: entity

    commit(
      [
        ended_run(n, "completed"),
        {"provider-session", @session,
         %{"id" => @session, "providerThreadId" => @provider_thread, "status" => "ready"}}
      ] ++ items
    )

    context
  end

  # Turn `n` starts as `turn/3`'s does and fails, its provider never having confirmed
  # it; the run before it does so only now. Returns the context.
  def lose(n, how) do
    context = hand_over(n, how)
    confirm(n - 1)
    commit([ended_run(n, "failed")])
    context
  end

  defp ended_run(n, status) do
    run = "run-#{n}"

    {"run", run,
     %{
       "id" => run,
       "ordinal" => n,
       "status" => status,
       "providerThreadId" => @provider_thread,
       "startedAt" => at(n, 0),
       "completedAt" => at(n, 30),
       "updatedAt" => at(n, 30)
     }}
  end

  # Run `n` reached its provider.
  defp confirm(n) do
    ids = %{run: "run-#{n}", thread: @thread, provider_thread: @provider_thread}

    HalC2.Streams.transact(@thread, :thread, fn state ->
      {TurnWriter.confirmed(state, ids), :ok}
    end)
  end

  # What run `n` hands over as it starts. A continuation's message says what the restart
  # ended itself, so its run hears no note, and a fresh session the user sent is told
  # nothing of the thread.
  defp hand_over(n, how) do
    run = "run-#{n}"

    message =
      if how == :continuation,
        do: "message:restart-continuation:run-#{n - 1}",
        else: "message:user-#{n}"

    HalC2.Streams.transact(@thread, :thread, fn state ->
      provider_thread = StreamState.get(state, "provider-thread")[@provider_thread]

      ids = %{
        driver: "claudeAgent",
        run: run,
        message: message,
        thread: @thread,
        provider_thread: @provider_thread
      }

      fresh? = how in [:fresh, :scheduled]
      handoff = if fresh?, do: &Handoff.fresh_session/6, else: &Handoff.plan/6
      message = %{text: "", attachments: [], scheduled?: how == :scheduled}
      plan = handoff.(state, provider_thread, ids, n, at(n, 0), message)

      # The run reads every field of either plan (`hold` once went missing from one), and
      # `fresh_session` of one that starts a fresh session: a scheduled one goes on in the
      # thread's when that has something to settle.
      unless Enum.sort(Map.keys(plan) -- [:fresh_session]) == @plan_fields and
               (how == :scheduled or Map.has_key?(plan, :fresh_session) == fresh?),
             do: raise("#{how} plan fields: #{inspect(Enum.sort(Map.keys(plan)))}")

      # One the user sends is refused rather than ending work it never named.
      if how == :fresh and plan.refusal, do: raise("refused: #{plan.refusal}")

      {plan.changes, plan.context}
    end)
  end

  # The provider woke the thread by itself (`HalC2.Orchestration.Wake`), and the wake's
  # run, `n`, is still starting: it has not reached the provider.
  def wake(n) do
    run = "run-#{n}"
    message = "message:wake-#{n}"

    commit([
      {"message", message,
       %{"id" => message, "role" => "user", "providerWake" => true, "runId" => run}},
      {"run", run,
       %{
         "id" => run,
         "ordinal" => n,
         "status" => "starting",
         "userMessageId" => message,
         "activeAttemptId" => "attempt-#{n}",
         "providerThreadId" => @provider_thread,
         "startedAt" => nil
       }},
      {"run-attempt", "attempt-#{n}",
       %{"id" => "attempt-#{n}", "runId" => run, "status" => "pending"}}
    ])
  end

  # The user sent a message whose run, `n`, is still starting: it has not reached the
  # provider. Its user turn is in the transcript, as the send wrote it.
  def send(n) do
    run = "run-#{n}"
    message = "message:user-sent-#{n}"

    commit([
      {"message", message,
       %{"id" => message, "role" => "user", "text" => "Deploy it", "runId" => run}},
      {"run", run,
       %{
         "id" => run,
         "ordinal" => n,
         "status" => "starting",
         "userMessageId" => message,
         "activeAttemptId" => "attempt-#{n}",
         "providerThreadId" => @provider_thread,
         "startedAt" => nil
       }},
      {"run-attempt", "attempt-#{n}",
       %{"id" => "attempt-#{n}", "runId" => run, "status" => "pending"}},
      {"turn-item", "turn-item:user:#{message}",
       %{
         "id" => "turn-item:user:#{message}",
         "runId" => run,
         "type" => "user_message",
         "status" => "completed",
         "ordinal" => n * 10
       }}
    ])
  end

  # The background work of turn `n` ends, as its provider reports.
  def end_work(n) do
    state = stream()

    commit(
      for item <- StreamState.list(state, "turn-item"),
          item["runId"] == "run-#{n}",
          item["status"] == "running",
          do: {"turn-item", item["id"], %{"status" => "completed"}}
    )
  end

  # The idle release stops the thread's session, whose process is gone, or a shutdown
  # does (`stopping?`). Returns its answer, the note the next turn hears, and the work
  # still marked running.
  def release(stopping?) do
    HalC2.Streams.flush_shell(@thread)
    if stopping?, do: Recovery.leaving(true)
    reply = Orchestration.release_session(@thread)
    if stopping?, do: Recovery.leaving(false)
    state = stream()
    {reply, StreamState.get(state, "thread")[@thread]["restartNote"], running(state)}
  end

  # The MC stops and boots again. Returns whether boot kept the thread to wake about
  # its ended work, the note its next turn hears, and the work still marked running.
  def restart do
    HalC2.Prop.restart_service(HalC2.Streams)
    HalC2.Streams.flush_shell(@thread)
    Recovery.run()

    woken =
      :persistent_term.get({Recovery, :background}, [])
      |> Enum.any?(&(elem(&1, 0) == @thread))

    :ok = Recovery.continue()
    state = stream()

    items = StreamState.get(state, "turn-item")

    %{
      woken: woken,
      sent:
        Map.new(
          for(
            %{"userMessageId" => "message:user-sent-" <> n = message} = run <-
              StreamState.list(state, "run"),
            do:
              {String.to_integer(n),
               {run["status"], run["queueHeld"] == true,
                Map.has_key?(items, "turn-item:user:#{message}")}}
          )
        ),
      note: StreamState.get(state, "thread")[@thread]["restartNote"],
      running: running(state),
      wakes:
        for(
          %{"userMessageId" => "message:wake-" <> _} = run <- StreamState.list(state, "run"),
          do: run["status"]
        )
    }
  end

  # --- helpers --------------------------------------------------------------------

  defp setup do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @thread,
        "projectId" => "project-1",
        "title" => "Settled",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    commit([
      {"provider-thread", @provider_thread,
       %{
         "id" => @provider_thread,
         "appThreadId" => @thread,
         "nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "native-1"}
       }}
    ])
  end

  defp item(kind, id, run, ordinal) do
    base = %{"id" => id, "runId" => run, "status" => "running", "ordinal" => ordinal}

    Map.merge(
      base,
      case kind do
        :command ->
          %{"type" => "command_execution", "input" => "npm run build"}

        :subagent ->
          %{"type" => "subagent", "title" => "Survey the repo"}

        :owned ->
          %{
            "type" => "command_execution",
            "input" => @owned,
            "parentItemId" => "turn-item:subagent:sub-#{id}"
          }

        :monitor ->
          %{
            "type" => "dynamic_tool",
            "toolName" => "Monitor",
            "input" => %{"description" => "Watch the dev log"}
          }

        :delegated ->
          %{"type" => "subagent", "nodeId" => "task:#{id}", "title" => "Delegated"}

        :persistent ->
          %{
            "type" => "dynamic_tool",
            "toolName" => "Monitor",
            "input" => %{"description" => "Keep the session", "persistent" => true}
          }
      end
    )
  end

  # The task a `:delegated` item is the caller's side of, or the subagent that is done and
  # left an `:owned` command running, and another.
  defp task(:owned, id, run) do
    subagent = %{"id" => "sub-#{id}", "runId" => run, "status" => "completed"}
    item = %{"id" => "turn-item:subagent:sub-#{id}", "type" => "subagent"}

    [
      {"subagent", "sub-#{id}",
       Map.merge(subagent, %{"origin" => "provider_native", "nativeTaskId" => "agent-map"})},
      {"turn-item", item["id"],
       Map.merge(item, %{"runId" => run, "status" => "completed", "title" => "Map the code"})},
      {"turn-item", "#{id}-more", item(:owned, id, run, 0) |> Map.put("id", "#{id}-more")}
    ]
  end

  defp task(:delegated, id, _run),
    do: [
      {"subagent", "task:#{id}",
       %{"id" => "task:#{id}", "origin" => "app_owned", "status" => "running"}}
    ]

  defp task(_kind, _id, _run), do: []

  defp at(ordinal, second),
    do: "2026-01-01T00:#{pad(ordinal)}:#{pad(second)}.000Z"

  defp pad(n), do: String.pad_leading("#{rem(n, 60)}", 2, "0")

  defp commit([]), do: :ok

  defp commit(entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        @thread,
        :thread,
        for({kind, id, s} <- entities, do: {kind, id, %{"s" => s}})
      )

    :ok
  end

  # The work still marked running that a restart or release ends.
  defp running(state) do
    for item <- StreamState.list(state, "turn-item"),
        item["status"] == "running",
        not match?(%{"persistent" => true}, item["input"]),
        not String.starts_with?(item["nodeId"] || "", "task:"),
        do: item["id"]
  end

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@thread))
end
