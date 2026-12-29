defmodule HalC2.DelegationProofTest do
  # One delegated task, its parent and a child thread with a few runs and a command it
  # may leave running in the background, on a provider that wakes itself when the command
  # ends (Claude also saying what it still owes) or one that does not, with the caller
  # waiting or not and cancelling, a report that fails, and the MC stopping at any step
  # and booting again. prop/hal_c2/delegation_prop_test.exs runs the code in sequence;
  # this explores every interleaving up to the bounds.
  @tool "the agent's tool call, a thin front to start/3 and wait/3; the model has the call and the wait"
  @continuations "a test pause between a check's reads of the child's continuations and of its stream, read in that order so they are one view; the model's check and continue are each one step, and prop/hal_c2/delegation_prop_test.exs sends a continuation at each pause"
  @policy "changes the wake or delivery of a task already in the parent; no part of how it ends"

  use HalC2.Proof,
    model: "delegation.maude",
    module: "DELEGATION",
    check: "DELEGATION-PROPS",
    code: [
      {:exports, HalC2.Orchestration.Delegation},
      {:calls, HalC2.Orchestration.Delegation, :hook},
      {:exports, HalC2.Orchestration.Recovery},
      {:exports, HalC2.Orchestration.ContinuationRetry}
    ],
    covers: %{
      "HalC2.Orchestration.Delegation.delegate/3" =>
        ~w(record launch launch-failed wait-done wait-woken time-out),
      "HalC2.Orchestration.Delegation.begin_delegate/4" =>
        ~w(record launch launch-failed wait-done wait-woken time-out),
      "HalC2.Orchestration.Delegation.step/2" =>
        ~w(record launch launch-failed wait-done wait-woken time-out),
      "HalC2.Orchestration.Delegation.wait/3" => ~w(wait-done wait-woken time-out),
      "HalC2.Orchestration.Delegation.begin_wait/4" => ~w(wait-done wait-woken time-out),
      "HalC2.Orchestration.Delegation.cancel_wait/2" => "call-cancelled",
      "HalC2.Orchestration.Delegation.step_wait/2" => ~w(wait-done wait-woken time-out),
      "HalC2.Orchestration.Delegation.finished/3" => "finished",
      "HalC2.Orchestration.Delegation.settle_if_quiet/1" => ~w(finished check sweep),
      "HalC2.Orchestration.Delegation.report/5" => "report-fail",
      # The session that ran the child's background work is gone, and the work with it.
      "HalC2.Orchestration.Delegation.work_ended/1" => ~w(session-end check),
      # A resume at a usage limit's reset that is gone: the task is reported on, as at the
      # end of a run.
      "HalC2.Orchestration.Delegation.resume_dropped/1" => ~w(drop finished),
      # What a caller that was moving refused, sent as the move ends or at the next boot.
      # One archived, or whose provider is off, refuses and comes to take messages again
      # as a moving one does (`HalC2.Orchestration.OwedResults` then sends). It also wakes
      # the caller for results that landed while a wake was with it, which one task has
      # none of.
      "HalC2.Orchestration.Delegation.flush_pending/1" => ~w(tell boot-tell),
      # Whether the child's interrupt stops its own tasks too is a later cancel of theirs.
      "HalC2.Orchestration.Delegation.cancel/3" =>
        ~w(cancel cancel-give-up cancel-end cancel-interrupt cancel-refused),
      # Stop on the caller cancels each task it has not ended; Stop on a child that
      # never ran cancels its task. Both are cancel/3, whatever the child is doing.
      # It marks the task stopped first, which a boot after a crash finishes.
      # With run ids, a cancelled task's own runs', it stops only what those delegated.
      "HalC2.Orchestration.Delegation.stop_delegated/2" => ~w(stop-mark cancel cancel-refused),
      # Stop on a child that never ran cancels its task; the user's Stop of a run of the
      # task, on a child with no run left working, ends it from its last run, though a
      # provider subagent still holds it (a background command still running does not).
      "HalC2.Orchestration.Delegation.child_stopped/2" => ~w(cancel stop-child),
      # The cancel, a Stop's too, and the boot that finishes it clear its mark.
      "HalC2.Orchestration.Delegation.unmark_stop/2" => ~w(cancel-end cancel-refused finish-stop),
      "HalC2.Orchestration.Delegation.reconcile/2" => ~w(reconcile-boot reconcile-after),
      "HalC2.Orchestration.Recovery.run/0" => ~w(reconcile-boot recover-settle),
      "HalC2.Orchestration.Recovery.settle/2" => "recover-settle",
      "HalC2.Orchestration.Recovery.shut_down/0" => "shut-down",
      "HalC2.Orchestration.Recovery.continue/0" =>
        ~w(continue skip-continue finish-stop reconcile-after boot-tell),
      # A continuation that failed before its agent took it, sent again or given up.
      "HalC2.Orchestration.Recovery.retry/2" => ~w(retry retry-off),
      "HalC2.Orchestration.ContinuationRetry.sweep/2" => ~w(retry retry-off),
      "HalC2.Orchestration.ContinuationRetry.wait/6" => ~w(taken unstarted),
      "HalC2.Orchestration.ContinuationRetry.withdrawn/2" => ~w(cancel stop-child retry-off),
      "HalC2.Orchestration.ContinuationRetry.given_up/2" => ~w(stop-child retry-off),
      "HalC2.Orchestration.Delegation hook(:reporting)" => "report-fail",
      "HalC2.Orchestration.Delegation hook(:settling)" => "report-fail",
      "HalC2.Orchestration.Delegation hook(:expiring)" => "time-out",
      "HalC2.Orchestration.Delegation hook(:expired)" => "time-out",
      "HalC2.Orchestration.Delegation hook(:cancelling)" => ~w(cancel-end cancel-interrupt),
      "HalC2.Orchestration.Delegation hook(:stopping)" => "stop-mark",
      "HalC2.Orchestration.Delegation hook(:starting)" => "record"
    },
    abstracts: %{
      "HalC2.Orchestration.Delegation.request/1" => @tool,
      "HalC2.Orchestration.Delegation.follow_up/5" =>
        "a message sent to a child whose task ended records a second task on it; the model's task is one and ends once, and prop/hal_c2/delegation_follow_up_prop_test.exs runs the follow-up in sequence",
      "HalC2.Orchestration.Delegation.task_status/3" =>
        "reads a task; the agent's read of an ended one resolves its delivery, as resolve_delivery/1 does; no part of how the task ends",
      "HalC2.Orchestration.Delegation.check_checkout/3" =>
        "reads whether a folder is a checkout of the project or one a thread of it works in, before a task or a thread is made there; changes nothing",
      "HalC2.Orchestration.Delegation.checkout_changed/1" =>
        "writes where the child works on its open tasks, for the clients; no part of how a task ends, and prop/hal_c2/delegation_prop_test.exs runs it among the rest",
      "HalC2.Orchestration.Delegation.task_id/2" =>
        "reads which of the caller's tasks a name the agent gave means; changes nothing",
      "HalC2.Orchestration.Delegation.running_next/0" =>
        "the hint a result of a task still working carries; changes nothing",
      "HalC2.Orchestration.Delegation.worktree_missing_next/0" =>
        "the hint for a message to a thread whose worktree could not be set up; changes nothing",
      "HalC2.Orchestration.Delegation.model_options/2" =>
        "filters a selection's options by its model; changes nothing",
      "HalC2.Orchestration.Delegation.model_advertised/3" =>
        "reads whether a provider advertises a model, and words the refusal; changes nothing",
      "HalC2.Orchestration.Delegation.working_task?/2" =>
        "reads whether a thread works on a task of the caller; changes nothing",
      "HalC2.Orchestration.Delegation.open_child?/1" =>
        "reads whether a thread is a child whose task has not ended, for its usage limit's reset; changes nothing",
      "HalC2.Orchestration.Delegation.settled?/1" =>
        "reads whether a thread is quiet, for a page asking after its agent; changes nothing",
      "HalC2.Orchestration.Delegation.wait_budget/1" =>
        "how long a wait lasts; the model's wait may give up at any time",
      "HalC2.Orchestration.Delegation.delegate_wait_limit/2" =>
        "how long a wait lasts for its caller's MCP client; the model's wait may give up at any time",
      "HalC2.Orchestration.Delegation.wake_policy/1" => @policy,
      "HalC2.Orchestration.Delegation.preamble/1" =>
        "the text the child's first message opens with; the model has the launch",
      "HalC2.Orchestration.Delegation.resolve_delivery/1" => @policy,
      "HalC2.Orchestration.Delegation.acknowledge_child_read/4" =>
        "reading the child's answer in full resolves its delivery, as resolve_delivery/1 does; no part of how the task ends",
      "HalC2.Orchestration.Delegation.stop_tasks/1" =>
        "the disposal stop_wakes does, for every run of the thread; the model has the cancel of what it returns",
      "HalC2.Orchestration.Delegation.stop_wakes/2" =>
        "the user's Stop of the caller's turn disposes its tasks' deliveries and cancels a queued wake, and on a wake those of the cohort it woke for; disposal is in the model through cancel, and a suppressed wake can only wake less. No other interrupt changes a task or a delivery, which prop/hal_c2/delegation_wakes_prop_test.exs runs in sequence",
      "HalC2.Orchestration.Delegation.accept_delivery/1" =>
        "the provider reads the message that woke the parent; the model ends at the message",
      "HalC2.Orchestration.Delegation.request_opened/2" =>
        "tells the caller its child opened a question or an approval, in a message of its own, and changes no task or delivery; an idle caller starts a run on it, which the model, whose caller is busy and then idle, lacks, as it lacks a user's later message: a task ending in that run is acknowledged and delivered at its end, as in the caller's first turn",
      "HalC2.Orchestration.Delegation.held_queue/1" =>
        "tells the caller its child is left with only a held queue, in a message of its own, and changes no task or delivery; an idle caller starts a run on it, which the model lacks as it lacks the held queue: its child has none (nor one a usage limit's reset resumes, of which this tells nothing), and a task ending in that run is acknowledged and delivered at its end, as in the caller's first turn",
      "HalC2.Orchestration.Delegation.returned/3" =>
        "a result whose message started no turn, the caller's provider being off, is owed again: to the model a caller that refused it, as a moving one does (told); prop/hal_c2/delegation_prop_test.exs runs it in sequence",
      "HalC2.Orchestration.Delegation.unheard/2" =>
        "as returned/3, for a message whose run was interrupted before the caller's agent got it; prop/hal_c2/delegation_wakes_prop_test.exs runs it in sequence",
      "HalC2.Orchestration.Delegation.owes?/1" =>
        "reads whether a thread has a task that has not ended or a result it was not given, for its sidebar row; changes nothing",
      "HalC2.Orchestration.Delegation.owed_tasks/1" =>
        "reads those tasks and results, for a move of the thread to refuse (thread_move.maude); changes nothing",
      "HalC2.Orchestration.Delegation.reports_to/1" =>
        "reads which thread here a subagent reports to, for a move of the subagent to refuse (thread_move.maude); changes nothing",
      "HalC2.Orchestration.Delegation.end_lost/2" =>
        "ends a task whose child left this MC or was deleted, or that is marked to stop, before the thread moves (`end_lost/1`) or once it arrived; the model has one MC and its children stay",
      "HalC2.Orchestration.Delegation.stale_notices/1" =>
        "reads which queued notices of a child's question or approval were answered or closed, or outlived the child's task, before they ran, for the queue to drop as it starts; as request_opened/2's notice, changes no task or delivery; the model lacks the question",
      "HalC2.Orchestration.Delegation.laid_aside?/1" =>
        "reads whether a child's tasks completed, their results are read and the user never took the child up, for its idle Codex conversation to be archived; changes nothing",
      "HalC2.Orchestration.Delegation.open_tasks/1" =>
        "reads which of the caller's tasks have not ended, so the periodic check settles only those (the model's sweep, which acts only on a task not ended); changes nothing",
      "HalC2.Orchestration.Delegation.wake_due?/1" =>
        "reads whether a task's result is still to wake the caller, for a Codex or Claude goal that waits until it does; changes nothing",
      "HalC2.Orchestration.Delegation.goal_waits?/1" =>
        "reads whether a Claude goal waited for a task whose result is not coming, for flush_pending/1 to start the turn that goes on with it, in a message of its own; it holds only while no task or delivery is left, so it changes none; prop/hal_c2/claude_goal_prop_test.exs runs it",
      "HalC2.Orchestration.Delegation.child_gone/1" =>
        "ends the task of a child that was deleted, as end_lost/2 does; the model has one MC and its children stay",
      "HalC2.Orchestration.Delegation.owed_work?/1" =>
        "reads whether a background task holds its delegated task, as the model's owed work does; changes nothing",
      "HalC2.Orchestration.Delegation.unqueue_stopped/1" =>
        "cancels what the child had queued as its task was marked to stop, for a task something else ended first; the model's child has no queue, and the task has ended",
      "HalC2.Orchestration.Delegation.quiet?/1" =>
        "reads whether the child has a run, owed work, a resume at a usage limit's reset or a continuation to try again; changes nothing",
      "HalC2.Orchestration.Delegation.quiet?/2" =>
        "reads whether the child has a run, owed work, a resume at a usage limit's reset or a continuation to try again, past a provider subagent for the user's Stop (stop-child's not commanding); changes nothing",
      "HalC2.Orchestration.Delegation.hand_over_pull_requests/2" =>
        "moves a quiet child's pull request links to its caller (quiet as the user's Stop has it, quiet?/2, for the settle stop-child makes); touches no task, run or delivery, so no part of how the task ends, and may be retried",
      "HalC2.Orchestration.Recovery.leaving/1" =>
        "stands in for :init stopping in a test; stopping?/0 is abstracted",
      "HalC2.Orchestration.Recovery.start_reattach/0" =>
        "connects to programs that outlive the MC, which here stop with it; Durable's own tests hold it",
      "HalC2.Orchestration.Recovery.start_link/0" => "starts the process that runs boot",
      "HalC2.Orchestration.Recovery.stopping?/0" =>
        "tells the MC is shutting down; the model has crash",
      "HalC2.Orchestration.Recovery.cut_off?/1" =>
        "reads whether a restart ended an item, which names a task that ended as interrupted rather than completed; the model's task ends without telling the two apart",
      "HalC2.Orchestration.Recovery.background_note/2" =>
        "builds the note the next turn reads about background work that ended; touches no task, run or delivery",
      "HalC2.Orchestration.Recovery.end_orphaned_work/1" =>
        "ends the background work of a child whose provider process went without ending it, as recover-settle does at boot; a runtime that ends its work as it goes is session-end, one that could not is the same with the sweep that follows, sweep",
      "HalC2.Orchestration.Recovery.cut_off/1" =>
        "words why an item ended, which cut_off?/1 reads",
      "HalC2.Orchestration.Recovery.deliverable?/2" =>
        "checks a continuation is still wanted when its effect runs; the model's continue decides and sends in one step, and one not wanted is skip-continue",
      "HalC2.Orchestration.Recovery.goes_on?/3" =>
        "reads whether a thread is still to be continued, as deliverable?/2; one not to be is skip-continue, or retry-off for one sent again",
      "HalC2.Orchestration.Recovery.unstarted?/2" =>
        "reads whether a run is still to start; changes nothing",
      "HalC2.Orchestration.Recovery.never_began?/1" =>
        "reads whether a run failed before its provider's turn began, as unstarted leaves one; changes nothing",
      "HalC2.Orchestration.ContinuationRetry.start_link/1" =>
        "starts the process that sweeps; the model's retry may come at any time",
      "HalC2.Orchestration.ContinuationRetry.waiting?/1" =>
        "reads whether a continuation waits to be sent again, which the model's owes has; changes nothing",
      "HalC2.Orchestration.ContinuationRetry.due?/2" =>
        "reads whether the wait still stands as the retry commits; the model's retry decides and sends in one step",
      "HalC2.Orchestration.ContinuationRetry.records_first?/1" =>
        "reads which runtimes record a turn's start before they send its prompt; changes nothing",
      "HalC2.Orchestration.ContinuationRetry.announced/2" =>
        "words the failure the thread shows while it waits; no part of how the task ends",
      "HalC2.Orchestration.ContinuationRetry.refused/1" =>
        "marks a start refused for good, whose run then fails as one with no tries left does",
      "HalC2.Orchestration.ContinuationRetry.refused/2" =>
        "refused/1, for what a provider answered",
      "HalC2.Orchestration.Delegation hook(:hand_over_unlink)" =>
        "a test pause inside hand_over_pull_requests/2 (abstracted), between linking onto the caller and unlinking from the child; changes no task, run or delivery",
      "HalC2.Orchestration.Delegation hook(:handed_over)" =>
        "the point after hand_over_pull_requests/2 (abstracted) in a settle, before the task ends; the handover changes no task, so a settle failing here is one failing before it commits, which the model has as report-fail",
      "HalC2.Orchestration.Delegation hook(:continuations)" => @continuations,
      "HalC2.Orchestration.Delegation hook(:continued)" => @continuations,
      "HalC2.Orchestration.Delegation hook(:waiting)" =>
        "the point a wait blocks until a stream it follows changes or its time is up; changes nothing, and the model's wait may give up at any time"
    },
    environment: %{
      "child-end" => "a run of the child thread ends, and its report starts",
      "child-start" => "the user rolls back and asks again, so the child works again",
      "later-run" =>
        "the user, or a task a message to the child records, has it start a run once the task is over",
      "child-fail" =>
        "a turn of the child fails or is cut short with a notice's turn owed; the runtime ends the run and stops Claude",
      "child-limit" =>
        "a run of the child stops on a usage limit that names its reset, which the settings have it resumed at",
      "arm" => "HalC2.Orchestration.LimitRecovery's sweep arms the resume",
      "reset" => "the limit resets, and LimitRecovery's sweep resumes the child with a run",
      "bg-start" => "a run of the child leaves a command running in the background",
      "stale-start" =>
        "a run of the child leaves a provider subagent whose end its provider never reports (upstream #32307)",
      "bg-end" =>
        "the command ends; Codex is woken with a run about it, Grok's runtime checks the child, as the Codex runtime does when a subagent it spawned for a delegated child ends (hal-c2#2988)",
      "wake-run" => "the Codex runtime queues its run about the command",
      "notice-run" => "Claude's own turn about a command that ended asks the model, a run",
      "empty-turn" =>
        "Claude's own turn about a command that ended asks nothing: another notice's turn answers it (hal-c2#3649)",
      "notice-timeout" =>
        "no turn of Claude's came for a notice in the time its runtime holds it, and the runtime checks the child",
      "other-turn" =>
        "a resumed Claude ends an empty turn about the work the restart cut off, before it starts on the prompt that continues the child",
      "prompted" => "Claude starts on the prompt that continues the child",
      "move" => "the user moves the caller to another machine, which takes no message meanwhile",
      "move-off" =>
        "the move is called off; HalC2.ThreadMove's process has yet to tell the caller",
      "claude-idle" =>
        "Claude says it is idle, with a notice no turn answered; its runtime checks the child, or ends the run it held for that turn",
      "request" =>
        "Claude's turn asks the model again, which tells it of a notice that turn or the last one heard",
      "turn-held" =>
        "Claude's turn ends with no request since a notice it heard; its runtime holds the run for the notice's own turn (hal-c2#3649)",
      "crash" =>
        "the MC stops, in its boot too: its calls, reports and waits die; its store stays",
      "restart" => "the MC starts again and boots",
      "parent-idle" => "the parent's own turn ends",
      "steer" =>
        "the user writes into the turn that waits on the task, which may have its provider cancel the tool call (hal-c2#3174)"
    },
    scenarios: %{
      "mc/orchestration/delegation.feature" => [
        "Waiting for a task returns its result when it finishes",
        "A wait that times out leaves the task running",
        "A background task delivers its result to the caller as a message",
        "A completion delivered twice wakes the caller once",
        "A waited-for task that finishes while the caller is busy is only acknowledged",
        "A waited-for task that finishes after the caller went idle is delivered",
        "A task whose end never reached its caller settles when the MC starts",
        "A task whose end report failed settles on the retry",
        "A task still working when the MC stopped ends with the turn that continues it",
        "A task continued after a restart does not end while Claude reports the work the restart cut off",
        "A task whose subagent is not continued after a restart is interrupted",
        "Cancelling a running task interrupts the subagent",
        "Cancelling a finished task is refused",
        "A subagent's own later turn that finishes its background work delivers the task's result",
        "A task is not settled between its subagent's background work ending and the turn that work wakes",
        "A Grok subagent's background work ending settles its task with its last answer",
        "A task whose end report was lost settles without a restart",
        "Cancelling a task that waits on background work stops that work",
        "Stop clears a finished task held open by stale native activity"
      ],
      "mc/orchestration/recovery-and-idle-sessions.feature" => [
        "A delegated child is not continued after its parent was stopped",
        "A continuation that fails before its agent took the prompt is tried again"
      ],
      "threads/limited-threads.feature" => [
        "A delegated task resumed at its reset still reports to its caller"
      ]
    }

  # The faults the environment may or may not take, and what the user does, which the
  # code does not wait for.
  @besides ~w(crash shut-down child-fail parent-idle child-start report-fail launch-failed
              time-out cancel stop-mark stop-child move unstarted retry-off child-limit drop
              steer call-cancelled session-end)

  # The code's own rules, which a rule that stays enabled takes in the end. Not `request`:
  # Claude may never take the turn it owes, and then only its word that it is idle comes.
  @fair ~w(record launch wait-done wait-woken child-end finished cancel-give-up cancel-end bg-end wake-run
           notice-run turn-held claude-idle check sweep reconcile-boot recover-settle continue
           skip-continue finish-stop reconcile-after boot-tell restart prompted move-off tell
           taken retry arm reset)

  # The end is promised to a wait whose answer the caller may never get (hal-c2#3174).
  for {how, lost} <- [
        {"whose turn was steered since", "steers(1)"},
        {"whose tool call was cancelled", "cancels(1)"}
      ] do
    test "a wait that hands its result over whatever came since leaves a caller #{how} untold",
         %{proof: proof} do
      assert_reachable(proof, "lost-start(0, grok, careless #{unquote(lost)})", "unread")
    end
  end

  # What Claude owes is only in its runtime, so nothing the task is settled by shows it.
  test "a run not held for the turn Claude owes a notice settles the task before it",
       %{proof: proof} do
    assert_reachable(proof, "unheld-start(2)", "owing-settled")
  end

  # Nor does the store show whose turn a resumed Claude ended.
  test "a run that takes the end of another turn for its own settles the task before its prompt",
       %{proof: proof} do
    assert_reachable(proof, "any-end-start(2)", "owing-settled")
  end

  # A child that waits to be sent its continuation again has no run working.
  test "a settle that does not see the wait to continue again ends the task before its child has",
       %{proof: proof} do
    assert_reachable(proof, "unseen-start(2, grok)", "owing-settled")
  end

  # Nor does its child's run ending tell a task its child is resumed (hal-c2#3188).
  test "a task that does not wait for a usage limit's reset ends before its child resumes",
       %{proof: proof} do
    assert_reachable(proof, "no-wait-start(2, grok)", "resumes-over")
  end

  # The cancel is under way while its task is still open, so a check may end the task.
  test "a settle that does not heed a cancel's mark undoes the cancel", %{proof: proof} do
    assert_reachable(proof, "unheeding-start(2, grok)", "cancel-undone")
  end

  # What a turn left running is cut short though that turn had ended (hal-c2#3909). That
  # the caller is told of it is the LTL test below.
  test "a boot that goes only by how the child's last run ended leaves its caller untold",
       %{proof: proof} do
    assert_reachable(proof, "by-run-start(2, grok)", "cut-untold")
  end

  # The task is over before its child is stopped, so the child may have another's run by then
  # (hal-c2#4022).
  test "a cancel whose interrupt names no run stops the run of someone else", %{proof: proof} do
    assert_reachable(proof, "unpinned-start(2, grok)", "overreached")
  end

  for bad <- ~w(overreached settled-twice cancelled-woken cancel-undone) do
    test "a cancel overtaken by someone else's run of the child is never #{bad}",
         %{proof: proof} do
      refute_reachable(proof, "overtaken-start(2, grok)", unquote(bad), [])
    end
  end

  for init <- ["limited-start(2, grok)", "limited-stopped-start(2, grok)"] do
    test "a task never ends with its child to resume at a usage limit's reset, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "resumes-over", [])
    end

    test "a child never waits to continue again and for its reset at once, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "two-waits", [])
    end
  end

  test "a result a moving caller refused reaches it once the move is called off",
       %{proof: proof} do
    assert_ltl(proof, "moving-start(2, grok)", "[] (waits -> <> sent)", fair: @fair)
  end

  # Nor is it lost when the MC stops as the move ends (hal-c2#3759).
  test "a result a moving caller refused is never left with nothing to send it",
       %{proof: proof} do
    refute_reachable(proof, "moving-start(2, grok)", "stranded", [])
  end

  test "a boot that sends nothing strands a result whose caller's move ended as the MC stopped",
       %{proof: proof} do
    assert_reachable(proof, "untelling-start(2, grok)", "stranded")
  end

  for init <- [
        "waiting-start(2, wakes-itself)",
        "async-start(2, wakes-itself)",
        "waiting-start(2, claude)",
        "async-start(2, claude)",
        "waiting-start(2, grok)",
        "lost-start(1, grok, steers(1) cancels(1))",
        "async-start(2, grok)",
        "moving-start(2, grok)",
        "stopped-start(2, wakes-itself)",
        "child-stopped-start(2, wakes-itself)",
        "limited-start(2, grok)",
        "limited-stopped-start(2, grok)"
      ] do
    # From `child-stopped-start` a run may leave a provider subagent no report ends,
    # which only the user's Stop (or a boot) clears: the user stops it in the end.
    fair = if init =~ "child-stopped", do: @fair ++ ["stop-child"], else: @fair

    test "a task settles once, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "settled-twice", [])
    end

    test "the parent is woken at most once per task, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "woken-twice", [])
    end

    test "a cancelled task never wakes the parent, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "cancelled-woken", [])
    end

    test "a child is not sent its continuation again for a cancelled task, from #{init}", %{
      proof: proof
    } do
      refute_reachable(proof, unquote(init), "cancelled-continued", [])
    end

    test "a task marked to stop ends cancelled, whatever ends it, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "cancel-undone", [])
    end

    test "a result marked delivered is never lost to a crash, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "lost-wake", [])
    end

    test "a result acknowledged to a wait was there to read, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "unread", [])
    end

    test "the Stop's mark is gone once its task ended, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "stale-stop", [])
    end

    # Not even the user's Stop on the child: only a provider subagent no report ends
    # (upstream #32307), which the model has apart from commands, is left behind by it.
    test "a task never ends while a command of its child runs, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "bg-settled", [])
    end

    # Codex, which wakes itself, ends the command before it queues the run about it, and
    # nothing the MC stores tells that gap from a quiet child: a report or a check landing
    # in it settles the task early. A known limit, not claimed here. Claude's notice holds
    # the task until it is answered (hal-c2#3649).
    if init =~ "grok" or init =~ "claude" do
      test "a task never ends while its child works or owes work, from #{init}", %{
        proof: proof
      } do
        refute_reachable(proof, unquote(init), "owing-settled", [])
      end
    end

    # Fewer faults than a report has attempts: a report that gave up leaves the task
    # running until the next boot.
    test "a task cannot get stuck while fewer reports fail than are tried, from #{init}", %{
      proof: proof
    } do
      refute_deadlock(proof, unquote(init), "resting", besides: @besides)
    end

    test "a task whose child stopped ends, across restarts, while reports are retried, from #{init}",
         %{proof: proof} do
      assert_ltl(proof, unquote(init), "[] (stopped -> <> over)", fair: unquote(fair))
    end

    test "a task whose continuation is to be sent again ends, across restarts, from #{init}",
         %{proof: proof} do
      assert_ltl(proof, unquote(init), "[] (retrying -> <> over)", fair: unquote(fair))
    end

    # However often the MC stops before a boot is done. A child that ended before the stop
    # is another matter: its caller's turn is long over.
    test "the caller of a task a restart cut short is told how it ended, from #{init}", %{
      proof: proof
    } do
      assert_ltl(proof, unquote(init), "[] (cut-short -> ((~ untold) W (booted /\\ ~ untold)))",
        fair: []
      )
    end

    # A provider subagent no report ends holds the task until the user's Stop clears it.
    if init =~ "child-stopped" do
      test "a task held only by a provider subagent ends once the user stops it, from #{init}",
           %{proof: proof} do
        assert_ltl(proof, unquote(init), "[] (held -> <> over)", fair: unquote(fair))
      end
    end
  end
end
