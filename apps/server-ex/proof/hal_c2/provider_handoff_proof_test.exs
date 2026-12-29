defmodule HalC2.ProviderHandoffProofTest do
  # One thread whose runs alternate between two providers, each with its own native
  # conversation, through every interleaving of prompts, confirmations, usage reports,
  # failed runs and crashed runtimes, with one prompt or confirmation lost on the way.
  # prop/hal_c2/provider_handoff_prop_test.exs runs the code itself.
  # No run here is the agent's own `/clear` or is rewound: where a rewind past a `/clear` leaves each
  # provider's place is decided inside the stream, from what it recorded, and
  # prop/hal_c2/handoff_legacy_prop_test.exs checks it.
  # Codex may take a handoff in a call of its own ahead of the message. That is one prompt
  # here: whatever fails between the two, the conversation is left as one whose prompt was
  # lost, and a `/goal` that opened a conversation for a lost one carries none of the
  # thread. prop/hal_c2/codex_history_prop_test.exs checks both. Two Claude accounts on one
  # home share a conversation, not only a runtime; plan/6 decides that inside the stream,
  # and prop/hal_c2/handoff_delta_prop_test.exs checks it.
  #
  # Each part of the design is a switch in the model, and turning one off finds the
  # flaw it closes (the searches take about a second each):
  #
  #   - Without the unconfirmed mark, a prompt that is lost after the MC moved its
  #     provider's place forward leaves that provider's conversation missing a run the
  #     next resume will not send again (#1233).
  #   - With a confirmation that clears whatever mark is set, a late confirmation of an
  #     older run clears the mark of a newer run whose prompt was lost, with the same
  #     result. Confirmations are keyed to their run.
  #   - Without the room check, a handoff resumed into a nearly full conversation
  #     overfills it (#1232).
  #   - With a runtime that keeps its conversation when the MC asks for a new one, the
  #     new conversation's whole thread lands on top of the old one and overfills it.
  #   - Counting only the newest usage report, not what each later turn sent with its
  #     reserve, under-counts a conversation whose report has not come yet, and a resume
  #     overfills it.
  #   - A wake planned like a run moves its provider's place past what it was handed,
  #     but sends nothing, so the next run resumes without what the provider missed.
  #     A wake, like `/compact`, is quiet: it leaves the place and the mark alone.
  #   - Replacing a conversation whose handoff went unconfirmed, or that has no room,
  #     cuts off the background work running in it. With it running, the handoff goes
  #     into the conversation again, or the run is refused (#1232 :182).
  #   - Sending again only what came after the run that set the mark, not after the run
  #     through which the conversation was known to hold the thread, leaves out what
  #     that run carried.
  #   - A run that ended before its turn began sent nothing, so its mark is taken back
  #     with the provider's place, and what it would have sent takes no room: the next
  #     run goes on in the same conversation. Dropping the mark without moving the place
  #     back would lose what the run was to carry.
  #   - A prompt the provider took into its conversation and ended without starting a
  #     turn for holds it only by what was sent: counting a reserve for an answer that
  #     never comes would refuse handoffs a nearly empty conversation has room for,
  #     and counting less than what was sent would overfill it (#1735).
  #   - Two instances of one provider (two Claude accounts, or any two ACP agents)
  #     share the thread's one runtime, so a run on one ends the background work the
  #     other still runs (upstream #23198). Without the hold, the work is cut off; with
  #     it, a sent run is refused and a queued one holds the queue until that work ends.
  #   - Without the boundary a fresh session leaves, a later run on the other provider
  #     brings back what came before it: its transcript, or its own older conversation.
  #   - Work merged back from a fork that is spent on a run whose prompt never left is lost
  #     to every agent (#4201), so it waits for the next run. Where the history of the run
  #     that brought it does not tell it, the other provider's conversation, or a new one,
  #     answers without it.
  @provider "the provider's side; the MC sees it only through prompts, confirmations and reports"
  @handoff "what a prompt carries; the model counts it by size, not by text"
  @history "what of the thread fits a size; pure, its laws in handoff_history.maude and prop/hal_c2/handoff_history_prop_test.exs"
  @observe "what plugins hear of a turn (HalC2.Plugins.observe/1): reads a turn and its items; changes nothing"
  @items "writes a turn's items, streamed text and requests; for a provider that never says it started the turn, the first one confirms it as confirm models"
  @settings "whether a change of settings would end the work of a busy process; no conversation changes, prop/hal_c2/provider_handoff_prop_test.exs checks it"

  use HalC2.Proof,
    model: "provider_handoff.maude",
    module: "PROVIDER-HANDOFF",
    check: "PROVIDER-HANDOFF-PROPS",
    timeout: 600_000,
    code: [
      {:exports, HalC2.Orchestration.Handoff},
      {:exports, HalC2.Orchestration.TurnWriter}
    ],
    covers: %{
      "HalC2.Orchestration.Handoff.plan/6" =>
        ~w(resume restart resend busy refuse fresh? mark overfull unsent old),
      "HalC2.Orchestration.Handoff.fresh_session/6" => ~w(restart left-busy hold cut new?),
      "HalC2.Orchestration.Handoff.merges_waiting/2" => ~w(untake brings),
      "HalC2.Orchestration.Handoff.before_fresh?/3" => "old",
      "HalC2.Orchestration.Handoff.room/3" => ~w(occ reserve unsent never-start),
      "HalC2.Orchestration.Handoff.background?/3" => ~w(busy left),
      "HalC2.Orchestration.Handoff.left_busy/2" => ~w(left-busy hold blocked leave),
      "HalC2.Orchestration.Handoff.transcript/5" => ~w(fit done reach),
      "HalC2.Orchestration.Handoff.fresh_start/2" => "restart",
      "HalC2.Orchestration.TurnWriter.ensure_item/5" => ~w(confirm late-ack clear background),
      "HalC2.Orchestration.TurnWriter.confirmed/2" => ~w(confirm late-ack clear),
      "HalC2.Orchestration.TurnWriter.finish/3" => ~w(complete fail),
      "HalC2.Orchestration.TurnWriter.checkpointed/4" => "complete",
      "HalC2.Orchestration.TurnWriter.abandon/5" => ~w(refuse fail)
    },
    abstracts: %{
      "HalC2.Orchestration.Handoff.restart_busy/3" => @settings,
      "HalC2.Orchestration.Handoff.settings_busy/4" => @settings,
      "HalC2.Orchestration.Handoff.left_busy_refusal/0" => @settings,
      "HalC2.Orchestration.Handoff.conversation?/2" =>
        "whether a refused /compact has anything to wait for; it only picks the refusal's words",
      "HalC2.Orchestration.Handoff.prompt/2" => @handoff,
      "HalC2.Orchestration.Handoff.bare_resume?/1" =>
        "a Resume of the user's own stop, which no run here is; prop/hal_c2/resume_prop_test.exs holds when it is taken and what the provider gets",
      "HalC2.Orchestration.Handoff.fresh_refusal/1" =>
        "refuses a fresh session while a fork or a merge back waits for the thread's next message; no fork here is merged back with one, and prop/hal_c2/handoff_delta_prop_test.exs checks it",
      "HalC2.Orchestration.Handoff.legacy_summary/1" => @handoff,
      "HalC2.Orchestration.Handoff.history/2" => @history,
      "HalC2.Orchestration.Handoff.select/2" => @history,
      "HalC2.Orchestration.Handoff.ahead/2" => @handoff,
      "HalC2.Orchestration.Handoff.not_carried/1" =>
        "a carried session that does not open starts a new conversation; no run here is carried one",
      "HalC2.Orchestration.Handoff.asked_again/3" =>
        "a message the MC asks again itself leaves the handoff; the model's messages are the user's, which nobody asks again; test/hal_c2/codex_app_server_gone_test.exs holds that the agent gets it once",
      "HalC2.Orchestration.Handoff.fork_boundary/3" =>
        "a fork starts its conversation from its source's, which no run here does",
      "HalC2.Orchestration.Handoff.goes_on/2" =>
        "a fork starts its conversation from its source's, which no run here does",
      "HalC2.Orchestration.Handoff.source_held/3" =>
        "a fork starts its conversation from its source's, which no run here does",
      "HalC2.Orchestration.Handoff.next_turn/2" =>
        "a fork starts its conversation from its source's, which no run here does",
      "HalC2.Orchestration.Handoff.marked?/2" =>
        "whether the timeline already marks a handoff plan/6 decided on",
      "HalC2.Orchestration.Handoff.latest_run?/2" =>
        "a fork starts its conversation from its source's, which no run here does",
      "HalC2.Orchestration.TurnWriter.started/1" =>
        "the provider turn a run starts; resume and restart write it with the run",
      "HalC2.Orchestration.TurnWriter.stop_requested?/1" =>
        "whether a stop was recorded for a starting run; such a run ends before its prompt goes out, as a run that ended unstarted does (never-start)",
      "HalC2.Orchestration.TurnWriter.run_ended?/1" =>
        "whether a starting run already ended (its thread was deleted, #612); it sends no prompt, as a run that ended unstarted does (never-start)",
      "HalC2.Orchestration.TurnWriter.run_clock/3" =>
        "the startedAt a run is marked running with; a timestamp, not a state",
      "HalC2.Orchestration.TurnWriter.commit/2" => @items,
      "HalC2.Orchestration.TurnWriter.commit_active/3" => @items,
      "HalC2.Orchestration.TurnWriter.buffer/4" => @items,
      "HalC2.Orchestration.TurnWriter.flush/2" => @items,
      "HalC2.Orchestration.TurnWriter.flush_soon/1" => @items,
      "HalC2.Orchestration.TurnWriter.split_ready/1" => @items,
      "HalC2.Orchestration.TurnWriter.item_id/2" => @items,
      "HalC2.Orchestration.TurnWriter.finish_item/5" => @items,
      "HalC2.Orchestration.TurnWriter.end_item/5" => @items,
      "HalC2.Orchestration.TurnWriter.observe_item/3" => @observe,
      "HalC2.Orchestration.TurnWriter.observed_item/1" => @observe,
      "HalC2.Orchestration.TurnWriter.new_conversation?/1" => @observe,
      "HalC2.Orchestration.TurnWriter.observe_started/1" => @observe,
      "HalC2.Orchestration.TurnWriter.finish_plan/3" => @items,
      "HalC2.Orchestration.TurnWriter.say_thought/2" => @items,
      "HalC2.Orchestration.TurnWriter.write_todo/4" => @items,
      "HalC2.Orchestration.TurnWriter.plans_ended/4" => @items,
      "HalC2.Orchestration.TurnWriter.open_request/6" => @items,
      "HalC2.Orchestration.TurnWriter.open_question/3" => @items,
      "HalC2.Orchestration.TurnWriter.open_async_question/3" => @items,
      "HalC2.Orchestration.TurnWriter.resolve_request/4" => @items,
      "HalC2.Orchestration.TurnWriter.close_requests/3" => @items,
      "HalC2.Orchestration.TurnWriter.session_ended/2" => @items,
      "HalC2.Orchestration.TurnWriter.session_stopped/2" => @items,
      "HalC2.Orchestration.TurnWriter.woken_by_request/3" => @items,
      "HalC2.Orchestration.TurnWriter.close_open_items/2" => @items,
      "HalC2.Orchestration.TurnWriter.retrying/2" =>
        "arms a retry's budget; its expiry stops the turn through the runtime's interrupt",
      "HalC2.Orchestration.TurnWriter.retry_deadline/2" =>
        "a provider retry out of budget: the runtime's interrupt, whose end finish/3 fails",
      "HalC2.Orchestration.TurnWriter.retry_ending/3" =>
        "the status a turn ends with once its retry ran out of budget; finish/3 fails it",
      "HalC2.Orchestration.TurnWriter.stopped_limit/4" =>
        "arms a usage limit's recovery on a failed run's thread; recovery is not a handoff, and the run has ended as fail",
      "HalC2.Orchestration.TurnWriter.learned_reset/4" =>
        "fills in an ended run's usage-limit reset once the provider reports it; the run has already ended as fail",
      "HalC2.Orchestration.TurnWriter.rearm_retry/1" =>
        "arms a taken-over turn's retry budget again, as retrying/2 does; no run changes",
      "HalC2.Orchestration.TurnWriter.went_on/1" => @items,
      "HalC2.Orchestration.TurnWriter.holding_retry/2" => @items,
      "HalC2.Orchestration.TurnWriter.message_request?/1" => @items,
      "HalC2.Orchestration.TurnWriter.answerable_question?/1" => "reads a question's options",
      "HalC2.Orchestration.TurnWriter.provider_turn_ended/3" =>
        "how a provider turn kept running past its run ended; the model's provider turns end with their runs, and unrecorded_turns.maude models the rest",
      "HalC2.Orchestration.TurnWriter.start_failure/2" => "the message a failed start ends with",
      "HalC2.Orchestration.TurnWriter.own_branch?/3" =>
        "reads a thread's branch and whether another of its runs is under way, for the turn-end pull request lookup; no handoff state"
    },
    environment: %{
      "deliver" => @provider <> ": it takes a prompt into the conversation it names",
      "open" =>
        @provider <>
          ": it opens a new conversation, once Orchestration has released the runtime that held the old one",
      "reuse" => @provider <> ": a runtime that keeps its conversation; only with Fresh off",
      "answer" => @provider <> ": it answers the turn and reports how full the conversation is",
      "late-reply" => "a usage report that lands on its turn after the run ended",
      "wake" =>
        "Orchestration's quiet runs: a wake, or `/compact` or `/logout` on a conversation, plans no handoff and leaves the provider thread's place and mark",
      "wake-none" =>
        "a wake with no conversation to wake; the model sends nothing, where Orchestration hands a command the thread",
      "wake-in" =>
        @provider <> ": it takes a wake into its conversation, which adds nothing to it",
      "merge" =>
        "the user merges a fork back (HalC2.Orchestration.Fork.merge_back/3), which waits for no run to be in progress",
      "settle" => @provider <> ": background work it started ends",
      "unhold" => "the user resumes a queue held for background work once that work has ended",
      "drop" => "a prompt lost on the way to the provider",
      "lose-ack" => "a confirmation lost on the way back",
      "crash" => "the provider's runtime dies with its run"
    },
    scenarios: %{
      "mc/orchestration/provider-handoff.feature" => [
        "History that may not have reached the provider is sent again on a new conversation",
        "A handoff that does not fit the resumed conversation starts a fresh one",
        "A handoff that does not fit waits for background work instead of cutting it off",
        "A handoff waits when the first message after a switch asks to compact",
        "A message that cannot fit even a fresh conversation fails the run",
        "Switching back to the first provider resumes its own conversation",
        "The delta strategy hands over only what the target provider has not seen",
        "Sending to another instance waits for background work on the one the thread left"
      ],
      "mc/orchestration/forks-and-merge-back.feature" => [
        "Merged work whose message never reached its agent goes along with the next one",
        "An agent that takes a thread over is handed the work merged into it earlier"
      ],
      "threads/fresh-sessions.feature" => [
        "A message sent fresh starts a new provider conversation in the thread",
        "Nothing from before a fresh session comes back when <later>",
        "A message queued before a fresh session runs in the new conversation"
      ],
      "providers/claude.feature" => [
        "A turn that failed before its prompt was sent keeps the Claude session",
        "A Claude turn that ended while Claude started still owes what it did not send"
      ]
    }

  @faults ~w(drop lose-ack crash unsent never-start)
  @script "todo(1, 1) todo(2, 2) todo(3, 1) todo(4, 2)"
  # Mark, Room, Fresh, Keyed, Quiet, Busy, Since.
  @design "true, true, true, true, true, true, true"

  test "no prompt leaves its conversation without an earlier run or overfills it with a handoff",
       %{proof: proof} do
    refute_reachable(proof, "start(#{@design}, 8, 1, 0, #{@script})", "unsafe", [])
  end

  test "a message too big for any conversation fails its run and the next one is safe",
       %{proof: proof} do
    init = "start(#{@design}, 8, 1, 0, todo(1, 1) todo(2, 9) todo(3, 1))"
    refute_reachable(proof, init, "unsafe", [])
  end

  test "a wake loses no run the provider missed", %{proof: proof} do
    init = "start(#{@design}, 8, 1, 0, todo(1, 1) todo(2, 2) poke(3, a) todo(4, 1))"
    refute_reachable(proof, init, "unsafe", [])
  end

  # With background work every step can interleave with its start and end, so these
  # searches send runs 1 to 3 to providers a, b and a, the shape in which a handoff goes
  # back into a conversation that may hold background work; run 4 goes to either.
  @background "todo(1, 1) on(1, a) todo(2, 1) on(2, b) todo(3, 1) on(3, a)"

  test "background work is never cut off, and what an unconfirmed handoff carried goes again",
       %{proof: proof} do
    init = "start(#{@design}, 8, 1, 1, #{@background})"
    refute_reachable(proof, init, "unsafe", [])
  end

  # Two instances of one provider share a runtime: run 1 on a may leave background work
  # running when run 2 switches to b, sent at once or queued.
  @shared "share hold(true) todo(1, 1) on(1, a) todo(2, 1) on(2, b) todo(3, 1)"

  test "a switch to another instance never ends the background work the one it left runs",
       %{proof: proof} do
    refute_reachable(proof, "start(#{@design}, 8, 1, 1, #{@shared})", "unsafe", [])
  end

  test "a queued switch to another instance never ends the background work either",
       %{proof: proof} do
    init = "start(#{@design}, 8, 1, 1, #{@shared} queued(2) queued(3) poke(4, a))"
    refute_reachable(proof, init, "unsafe", [])
  end

  test "without the hold, a switch to another instance ends its background work",
       %{proof: proof} do
    init = String.replace(@shared, "hold(true)", "hold(false)")
    assert_reachable(proof, "start(#{@design}, 8, 0, 1, #{init} queued(2))", "orphaned", [])
  end

  test "a queue held for another instance's background work goes on once the work ends",
       %{proof: proof} do
    init = "start(#{@design}, 8, 1, 1, #{@shared} queued(2) queued(3))"
    # The work ending (settle) is what lets a held queue go on, so it counts as progress.
    refute_deadlock(proof, init, "settled", besides: @faults ++ ~w(background))
  end

  test "every run ends when a queue was held for another instance's background work",
       %{proof: proof} do
    assert_ltl(
      proof,
      "start(#{@design}, 8, 0, 1, #{@shared} queued(2) queued(3))",
      "<> finished",
      []
    )
  end

  test "nothing from before a fresh session reaches an agent after it", %{proof: proof} do
    three = "todo(1, 1) todo(2, 1) new(2) todo(3, 1)"
    refute_reachable(proof, "start(#{@design}, 8, 1, 0, #{three})", "unsafe", [])
    refute_reachable(proof, "start(#{@design}, 8, 0, 0, #{three} todo(4, 1))", "unsafe", [])
  end

  test "without its boundary, a later run brings back what came before it", %{proof: proof} do
    init = "bound(false) todo(1, 1) todo(2, 1) new(2) todo(3, 1)"
    assert_reachable(proof, "start(#{@design}, 8, 0, 0, #{init})", "leaked", [])
  end

  @three "todo(1, 1) todo(2, 1) todo(3, 1)"

  test "work merged back from a fork is in every conversation that answers after it, once",
       %{proof: proof} do
    init = "start(#{@design}, 8, 2, 0, #{@three} forked(true, true))"
    refute_reachable(proof, init, "mislaid", [])
  end

  test "merged work spent on a run whose prompt never left is lost", %{proof: proof} do
    init = "start(#{@design}, 8, 1, 0, #{@three} forked(false, true))"
    assert_reachable(proof, init, "unmerged", [])
  end

  test "merged work no history tells never reaches the next provider", %{proof: proof} do
    init = "start(#{@design}, 8, 0, 0, #{@three} forked(true, false))"
    assert_reachable(proof, init, "unmerged", [])
  end

  # Run 2 would end the conversation run 1's background work runs in; run 3 would too,
  # when run 2 was fresh on b.
  @fresh "todo(1, 1) on(1, a) todo(2, 1) new(2) todo(3, 1) on(3, a)"

  test "a fresh session never ends background work, nor does a run after it", %{proof: proof} do
    refute_reachable(proof, "start(#{@design}, 8, 1, 1, #{@fresh})", "unsafe", [])
    init = "start(#{@design}, 8, 0, 1, #{@fresh} queued(2) queued(3))"
    refute_reachable(proof, init, "unsafe", [])
  end

  test "a queue held for the work a fresh session would end goes on once it ends",
       %{proof: proof} do
    init = "start(#{@design}, 8, 0, 1, #{@fresh} queued(2) queued(3))"
    refute_deadlock(proof, init, "settled", besides: @faults ++ ~w(background))
  end

  # A shard of its own: this search is the proof's biggest, and sharing the
  # runner with the other checks it once missed its timeout.
  @tag shard: :stuck
  test "runs never get stuck, with one fault", %{proof: proof} do
    init =
      "start(#{@design}, 8, 1, 1, todo(1, 1) on(1, a) todo(2, 2) on(2, b) poke(3, a) todo(4, 1))"

    refute_deadlock(proof, init, "settled", besides: @faults ++ ~w(background settle))
  end

  test "a turn's room is what it reported, or what it sent and any answer still to come",
       %{proof: proof} do
    for {turns, next, held} <- [
          {"pturn(1, a, 1) never(1)", 2, 1},
          {"pturn(1, a, 1)", 2, 2},
          {"pturn(1, a, 1) report(1, 5)", 2, 5},
          {"pturn(1, a, 1) never(1) pturn(2, a, 1)", 3, 3}
        ] do
      red = "red in PROVIDER-HANDOFF : occ(a, 1, #{next}, #{turns}) ."
      assert {:ok, out} = ExMaude.execute(red, pool: proof.pool)
      assert out =~ ~r/\b#{held}\s*$/, "#{turns}: #{out}"
    end
  end

  test "every run ends when nothing is lost", %{proof: proof} do
    assert_ltl(proof, "start(#{@design}, 8, 0, 0, #{@script})", "<> finished", [])
  end
end
