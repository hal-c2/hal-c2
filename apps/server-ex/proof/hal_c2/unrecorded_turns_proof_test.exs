defmodule HalC2.UnrecordedTurnsProofTest do
  # A turn whose events the store cannot record (#1285): the provider runtime that
  # drives it on without writing and stops its provider turn, TurnWatch holding the
  # run's end in memory until the store takes it, a user's stop, the thread's next
  # message, and boot recovery, through every interleaving of the store failing and
  # recovering, the provider ending its turn or ignoring a stop, the runtime crashing,
  # TurnWatch crashing and the MC restarting. Codex stands for every runtime: its stop is
  # the one that can time out and leave its provider turn running for the next message to
  # stop first.
  # One Claude or Muse answers but does not follow, or an ACP agent or Pi never acts
  # on, is ended by the runtime once its time is out, stopping the provider, as the
  # provider ending it would ([own-end]). A
  # stop Muse refuses, or ACP answers at once, ends the turn inside the runtime's call
  # instead, and the failure goes with that turn too. A Codex goal's provider turn can
  # complete while its run goes on (`goal_hold`); it keeps how it ended however the run
  # ends after.
  #
  # A stop is the user's, on record before the runtime hears of it, or the runtime's own
  # once the provider retried past the turn's window. Codex may ignore either: the
  # deadline then ends the runtime's own, and leaves the user's to Codex or Force stop.
  #
  # What the store wrote is the truth here: no side file. An MC that restarts while
  # TurnWatch holds an end loses it, and boot recovery ends the run as interrupted at
  # boot, so the properties that a failure reads as failed, and its provider turn as
  # it ended, hold but for a run an MC restart forgot.
  @items "writes a turn's items and streamed text; dry, it writes nothing, and the [unrecorded] step stands for the first that fails"
  @steer "adds a message to the turn the runtime drives; no run or provider turn ends"

  @partway "keeps the end a run's first abandon chose, which the store refused after a subagent's thread took it, for the ends after it; abandon/5 is one step here, so no end is ever partway"

  @start_watch "watches the effects worker for a start no runtime has taken, before this model's " <>
                 "take; its loss is turns.maude's [lose-start], and its end waits for the store " <>
                 "as every end does here (turn_watch_prop_test.exs)"

  @stop_watch "marks a stop's request unanswered once its time is up, for the Force stop offer; changes no run"

  use HalC2.Proof,
    model: "unrecorded_turns.maude",
    module: "UNRECORDED-TURNS",
    check: "UNRECORDED-TURNS-PROPS",
    # The searches from init(4, true, empty) take up to 350 s alone on a fast machine, and
    # a runner is several times slower.
    timeout: 1_800_000,
    code: [
      {:exports, HalC2.Orchestration.Unrecorded},
      {:exports, HalC2.Orchestration.TurnWatch},
      {:messages, HalC2.Orchestration.TurnWatch},
      {:messages, HalC2.Codex.ThreadRuntime},
      {:commands, HalC2.Orchestration, ~w(run.interrupt run.force-stop)}
    ],
    covers: %{
      "HalC2.Orchestration dispatch run.interrupt" =>
        ~w(interrupt-driven interrupt-undriven interrupt-dry),
      "HalC2.Orchestration dispatch run.force-stop" => "force-stop",
      # Every message of a runtime goes through it: one whose write fails while a turn
      # runs fails the run and stops the turn, and from then on the runtime is dry
      # until the turn's end is handed over.
      "HalC2.Orchestration.Unrecorded.handle_info/4" => ~w(unrecorded hand-over deadline),
      # And every call: one that ends a dry turn (a stop the provider refuses) hands its
      # end over, and the failure goes with the turn.
      "HalC2.Orchestration.Unrecorded.handle_call/4" => ~w(interrupt-dry interrupt-driven),
      # The end a runtime hands over goes as its handling of the message or call returns,
      # in the same step, with all the work that handling ended.
      "HalC2.Orchestration.Unrecorded.hand_over/3" => ~w(hand-over interrupt-dry),
      "HalC2.Orchestration.TurnWatch.claim/2" => "take",
      "HalC2.Orchestration.TurnWatch.release/1" => "finish",
      "HalC2.Orchestration.TurnWatch.driven?/1" => ~w(interrupt-driven interrupt-undriven),
      "HalC2.Orchestration.TurnWatch.unrecorded/3" => ~w(unrecorded hand-over deadline),
      "HalC2.Orchestration.TurnWatch handle_call {:claim, _, _, _}" => "take",
      # A try that records the run releases it before its answer is heard; a held end
      # keeps its runtime watched until then.
      "HalC2.Orchestration.TurnWatch handle_cast {:release, _}" => ~w(finish commit),
      "HalC2.Orchestration.TurnWatch handle_cast {:unrecorded, _, _, _}" =>
        ~w(unrecorded hand-over deadline try),
      "HalC2.Orchestration.TurnWatch handle_call {:driven?, _}" =>
        ~w(interrupt-driven interrupt-undriven),
      # A runtime that crashes with a turn left over hands TurnWatch its end as
      # interrupted ([crash]'s `killed`).
      "HalC2.Orchestration.TurnWatch handle_info {:DOWN, _, :process, _, _}" =>
        ~w(gone try crash),
      # A try goes on past a crash of the TurnWatch that started it, and answers no one.
      "HalC2.Orchestration.TurnWatch handle_info {:retry, _}" => ~w(try stray),
      # Every message, a posted request's wrapper included, leaves what TurnWatch holds
      # where the next one finds it after a crash.
      "HalC2.Orchestration.TurnWatch handle_call _" => "watch-crash",
      "HalC2.Orchestration.TurnWatch handle_cast _" => "watch-crash",
      "HalC2.Orchestration.TurnWatch handle_info _" => "watch-crash",
      "HalC2.Orchestration.TurnWatch handle_call {:posted, _, _}" => ~w(take deadline),
      "HalC2.Orchestration.TurnWatch handle_cast {:posted, _, _}" =>
        ~w(finish unrecorded hand-over deadline leftover-end leftover-retry),
      # A runtime stopped with its plugin while the MC runs (HalC2.Plugins' stop/2) is
      # marked first, and TurnWatch ends its turn as at [crash]: its :shutdown counts
      # as a crash.
      "HalC2.Orchestration.TurnWatch.stopping/2" => "crash",
      "HalC2.Orchestration.TurnWatch handle_call {:stopping, _, _}" => "crash",
      # TurnWatch watches a left-over turn from the stop's deadline until its end
      # records, and tries again an end the store refused.
      "HalC2.Orchestration.TurnWatch.watch_leftover/2" => "deadline",
      "HalC2.Orchestration.TurnWatch.leftover_ended/3" => "leftover-end",
      "HalC2.Orchestration.TurnWatch.leftover_recorded/2" => ~w(leftover-end leftover-retry),
      "HalC2.Orchestration.TurnWatch handle_call {:watch_leftover, _, _, _}" => "deadline",
      "HalC2.Orchestration.TurnWatch handle_cast {:leftover_ended, _, _, _}" =>
        ~w(leftover-end leftover-retry),
      "HalC2.Orchestration.TurnWatch handle_cast {:leftover_recorded, _, _}" =>
        ~w(leftover-end leftover-retry),
      "HalC2.Orchestration.TurnWatch handle_info {:retry_leftover, _}" => "leftover-retry",
      "HalC2.Orchestration.TurnWatch handle_info {:leftover_attempted, _, _}" => "leftover-retry",
      # A try that recorded the run, its runtime gone meanwhile, starts the next.
      "HalC2.Orchestration.TurnWatch handle_info {:attempted, _, _}" =>
        ~w(commit answered attempt-failed try),
      # A turn left over is stopped first, and the new one waits for its end.
      # {:start_turn, _} goes on as {:take_turn, _}, or sends the turn back while an update
      # replaces Codex: nothing changed, and its start comes again after the update.
      "HalC2.Codex.ThreadRuntime handle_call {:start_turn, _}" => ~w(take hold refuse-start),
      "HalC2.Codex.ThreadRuntime handle_call {:take_turn, _}" => ~w(take hold refuse-start),
      "HalC2.Codex.ThreadRuntime handle_call :interrupt" =>
        ~w(interrupt-driven unrecorded retry-out),
      "HalC2.Codex.ThreadRuntime handle_call {:interrupt, _}" => "interrupt-driven",
      # A provider retry out of budget: the runtime's own stop, with none on record.
      "HalC2.Codex.ThreadRuntime handle_info {:retry_deadline, _}" => "retry-out",
      "HalC2.Codex.ThreadRuntime handle_call {:interrupt, _, _}" => "interrupt-driven",
      # It ends a turn the runtime stopped itself, handing over one whose end the store
      # refuses; one the user asked to stop goes on, for Codex or for Force stop.
      "HalC2.Codex.ThreadRuntime handle_info {:interrupt_deadline, _}" => ~w(deadline unrecorded),
      "HalC2.Codex.ThreadRuntime handle_info {:leftover_deadline, _}" => "held-deadline",
      "HalC2.Codex.ThreadRuntime handle_info {:leftover_ended, _, _}" => "leftover-retry",
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:notification, _, _}}" =>
        ~w(finish hand-over leftover-end held-start ignored-end unrecorded goal-hold),
      # A Codex goal's grace ends its run as Codex's turn end does; a stale one changes
      # nothing.
      "HalC2.Codex.ThreadRuntime handle_info {:goal_grace, _}" =>
        ~w(finish hand-over unrecorded ignored-end goal-end),
      # So does the end of the wait before retrying a turn Codex ended as overloaded,
      # when the retry does not start; a stale one changes nothing.
      "HalC2.Codex.ThreadRuntime handle_info {:overload_retry, _}" =>
        ~w(finish hand-over unrecorded ignored-end),
      # Or the end of a delegated child's wait to hear when its limit resets: Codex's
      # answer, or none in time.
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:reply, {:limits_read, _}, _}}" =>
        ~w(finish hand-over unrecorded ignored-end),
      "HalC2.Codex.ThreadRuntime handle_info {:reset_unanswered, _}" =>
        ~w(finish hand-over unrecorded ignored-end),
      # Every message, the wrapper's clause included: one it does not know is ignored.
      "HalC2.Codex.ThreadRuntime handle_info _" =>
        ~w(unrecorded hand-over ignored-end held-start held-deadline leftover-retry),
      "HalC2.Codex.ThreadRuntime handle_call _" => ~w(take hold refuse-start interrupt-driven)
    },
    abstracts: %{
      "HalC2.Orchestration.TurnWatch.starting/2" => @start_watch,
      "HalC2.Orchestration.TurnWatch.start_answered/1" => @start_watch,
      "HalC2.Orchestration.TurnWatch handle_call {:starting, _, _, _}" => @start_watch,
      "HalC2.Orchestration.TurnWatch handle_cast {:start_answered, _}" => @start_watch,
      "HalC2.Orchestration.TurnWatch.watch_stop/3" => @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_call {:watch_stop, _, _, _}" => @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_info {:stop_due, _, _, _}" => @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_info {{:stop_tried, _, _, _}, _, :process, _, :normal}" =>
        @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_info {{:stop_tried, _, _, _}, _, :process, _, _}" =>
        @stop_watch,
      "HalC2.Orchestration.TurnWatch.drivers/0" =>
        "lists the claims for Force stop to find a plugin runtime; changes no run",
      "HalC2.Orchestration.TurnWatch handle_call :drivers" =>
        "lists the claims for Force stop to find a plugin runtime; changes no run",
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:reply, {:interrupt_answered, _}, _}}" =>
        "arms the {:interrupt_deadline, _} fallback once Codex acknowledges a stop; ends no run",
      "HalC2.Orchestration.TurnWatch.ending/2" => @partway,
      "HalC2.Orchestration.TurnWatch.ended/1" => @partway,
      "HalC2.Orchestration.TurnWatch.attempted/2" =>
        "for tests: waits on TurnWatch's next try; changes nothing",
      "HalC2.Orchestration.TurnWatch handle_call {:attempted, _}" =>
        "for tests: answers when a try fails or records; changes nothing",
      "HalC2.Orchestration.TurnWatch handle_info {:\"ETS-TRANSFER\", _, _, _}" =>
        "a table the heir gave back, read once TurnWatch starts; changes nothing",
      "HalC2.Orchestration.TurnWatch.start_link/1" =>
        "starts the process TurnWatch's rules run in",
      "HalC2.Codex.ThreadRuntime handle_info {:EXIT, _, _}" =>
        "the app-server exiting under a turn is turns.maude's; one left over goes with it, its provider turn recorded as interrupted, and a turn held for it fails, as [crash] kills it; one whose writes the store refuses takes the runtime with it, an idle one's [crash]",
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:invalid, _}}" =>
        "closes the app-server, as it exiting does (turns.maude)",
      "HalC2.Codex.ThreadRuntime handle_call {:steer, _, _}" => @steer,
      "HalC2.Codex.ThreadRuntime handle_call {:respond, _, _}" => @items,
      "HalC2.Codex.ThreadRuntime handle_call {:rollback, _}" =>
        "rolls back the checkout between turns; no run changes",
      "HalC2.Codex.ThreadRuntime handle_call {:upload_feedback, _}" =>
        "sends feedback; no run changes",
      "HalC2.Codex.ThreadRuntime handle_call :settle" => "a barrier for tests; changes nothing",
      "HalC2.Codex.ThreadRuntime handle_call :mcp_session" =>
        "reads the connection an MCP app's requests use; records nothing",
      "HalC2.Codex.ThreadRuntime handle_call {:mcp_origin_run_id, _, _}" =>
        "reads the run id that issued an MCP tool call for flow attribution; changes no run",
      "HalC2.Codex.ThreadRuntime handle_call :mcp_resume" =>
        "opens an unloaded native thread again for an MCP app's request; records nothing",
      "HalC2.Codex.ThreadRuntime handle_call :archive" =>
        "has Codex archive a finished child's conversation just before its idle session is unloaded, and only between turns; no run changes",
      "HalC2.Codex.ThreadRuntime handle_call :release" =>
        "stops an idle session; turns.maude holds it, and a dry runtime is never idle",
      "HalC2.Codex.ThreadRuntime handle_info {:command_stop, _, _}" =>
        "notes that the user is stopping a background command, so its end wakes no one; records nothing",
      "HalC2.Codex.ThreadRuntime handle_info :runtime_mode_set" =>
        "ends what the user always allowed this session; records nothing",
      "HalC2.Codex.ThreadRuntime handle_call {:adopt, %{dir: _, snapshot: _}}" =>
        "programs here stop with the MC; a failed adoption settles as restart does",
      # A turn held for a left-over one, or stopped, is between turns for what Codex asks.
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:request, _, _, _}} = _" => @items,
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:request, _, _, _}}" => @items,
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:request, _, \"item/tool/requestUserInput\", _}}" =>
        @items,
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:request, _, \"mcpServer/elicitation/request\", _}}" =>
        @items,
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, _}" =>
        "drops what an app-server it stopped for another instance sent; the model has one",
      "HalC2.Codex.ThreadRuntime handle_info :flush" => @items,
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:checkpoint, _}}" =>
        "saves state to a file for a later boot; no run changes",
      "HalC2.Codex.ThreadRuntime handle_info :durable_save" =>
        "saves state to a file for a later boot; no run changes"
    },
    environment: %{
      "fail" => "the store refuses writes (a full disk)",
      "recover" => "the store takes writes again",
      "own-end" =>
        "the provider ends its turn on its own, completed or failed, a stop it ignored included",
      "stop" => "the provider stops its turn when asked",
      "ignore" => "the provider ignores a stop until the runtime's deadline is out",
      "crash" => "the runtime's process crashes, its app-server with it",
      "watch-crash" => "TurnWatch crashes and its supervisor starts it again",
      "restart" => "the MC stops and starts again",
      # Orchestration's own steps, proved in turns.maude: the order of a thread's runs
      # and what boot recovery does.
      "dispatch" => "the thread's next message starts once the earlier run ended",
      "settle" => "boot recovery (Recovery.run/0) ends the runs left active, at boot"
    },
    scenarios: %{
      "mc/orchestration/runs.feature" => [
        "A run whose events cannot be recorded stops its provider turn",
        "A turn stuck retrying fails once the provider has been silent too long",
        "Force stop ends the turn and kills the thread's own agent",
        "A run failure that could not be recorded is recorded once storage recovers",
        "A run failure that could not be recorded outlives a crash of the watch that holds it",
        "A follow-up first stops a provider turn an earlier failed run left running",
        "A run whose events cannot be recorded keeps how its provider turn ended",
        "A run whose events cannot be recorded leaves the next run to record as usual",
        "A left-over provider turn that ends while the MC cannot record it reads as ended once storage recovers",
        "A follow-up held for a left-over turn that ends while the MC cannot record it fails, the turn ended"
      ]
    }

  # Every path is finite: the store fails, the runtime or TurnWatch crashes and the MC
  # restarts at most `faults` times, and each provider turn ends once. A depth of 50 is past the
  # longest path at four faults, so each bounded search sees every state.
  @depth 50
  @spent "UNRECORDED-TURNS-SPENT"

  # init(faults, a user's stop of r1, parts of the fix switched off, a goal, or a retry
  # past its window).
  @inits [
    "init(3, false, empty)",
    "init(3, true, empty)",
    "init(4, true, empty)",
    "init(3, true, goals)",
    "init(2, true, overdue(r1))"
  ]

  for init <- @inits do
    # One search for all of `wrong`, as each property of its own would walk the same states
    # again. To tell which one a counterexample breaks, reduce each at its last state.
    test "every run and provider turn is recorded once and as it ended, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "wrong", depth: @depth)
    end

    test "nothing is left waiting, from #{init}", %{proof: proof} do
      refute_deadlock(proof, unquote(init), "quiet", spent: @spent)
    end
  end

  # The search above does see a run left waiting: with TurnWatch not trying again, one is.
  test "without TurnWatch trying a refused end again, a run is left waiting", %{proof: proof} do
    assert_raise ExUnit.AssertionError, ~r/gets stuck short of quiet/, fn ->
      refute_deadlock(proof, "init(2, true, off(noRetry))", "quiet", spent: @spent)
    end
  end

  # With every path finite, a path that ends does so in a state the deadlock search
  # vouches for; this says the same of the runs themselves, along every path.
  # An ignored stop of the user's ends with Codex ending the turn or with Force stop, one
  # of which every path takes; turns.maude has the run whose Codex does neither.
  for init <- ["init(3, false, empty)", "init(3, true, empty)", "init(2, true, overdue(r1))"] do
    test "no run stays active for ever, from #{init}", %{proof: proof} do
      formula =
        "[] (failing(r1) -> <> ~ unended(r1)) /\\ <> [] (~ unended(r1) /\\ ~ unended(r2))"

      assert_ltl(proof, unquote(init), formula, [])
    end
  end

  # Each part of the fix, switched off, lets in the bad state it keeps out.
  for {part, bad, what} <- [
        {"noRetry", "orphan", "TurnWatch trying a refused end again"},
        {"nowTime", "late", "the end keeping the time the run failed"},
        {"overwrite", "overwritten", "the end keeping how its provider turn ended"},
        {"noLeftoverStop", "twoTurns", "the next message stopping a left-over provider turn"},
        {"noLeftoverWait", "twoTurns", "the next message waiting for the left-over turn's end"},
        {"noInterrupt", "twoTurns", "the failed turn's provider turn being stopped"},
        {"notDriven", "lost", "a held end counting as driven, so a stop leaves it"},
        {"noActiveCheck", "twice", "abandon/5 leaving a run that already ended"},
        {"keepMark", "misfiled", "the failure going with its turn when a call ends it"},
        {"goalStop goals", "overwritten", "a dry goal hold handing over its completed turn"},
        {"reend goals", "overwritten", "the run's end leaving a provider turn that ended"},
        {"noLeftoverRetry", "stale", "a left-over turn's refused end being tried again"},
        {"noLeftoverWatch", "stale", "TurnWatch holding a left-over turn's end past its runtime"},
        {"noKeep", "orphan", "TurnWatch keeping the ends it holds past its own crash"},
        {"noRewatch", "orphan", "TurnWatch watching the runtimes again after its own crash"},
        {"noStopCheck", "cut", "the deadline leaving a turn the user asked to stop"},
        # TurnWatch watching a left-over turn backs these three up: each is shown with
        # that watch off.
        {"noWatchHeld off(noLeftoverWatch)", "stale",
         "TurnWatch watching a runtime whose end it holds"},
        {"noRecheck off(noLeftoverWatch)", "stale",
         "a try that recorded the run looking again at its runtime"},
        {"releaseEarly off(noLeftoverWatch)", "stale",
         "TurnWatch watching a runtime until it hears the try's answer"}
      ] do
    [part | with] = String.split(part)

    test "without #{what}, #{bad} is reachable", %{proof: proof} do
      init = unquote("init(2, true, #{Enum.join(with ++ ["off(#{part})"], " ")})")
      assert_reachable(proof, init, unquote(bad), depth: @depth)
    end
  end
end
