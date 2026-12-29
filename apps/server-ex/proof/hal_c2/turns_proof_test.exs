defmodule HalC2.TurnsProofTest do
  # One thread's turns: a run starting, a message queued behind it and one more on the
  # way, a Codex runtime that drives them, TurnWatch, the idle session check, an
  # interrupt and a delete, through every interleaving of their processes, with a
  # runtime that crashes, a start that raises, times out or is lost with the effects
  # worker, and the MC restarting.
  # A turn may leave work running past its end, which an interrupt between turns
  # pinned to a run that started before the latest turn's leaves. The interrupt is
  # pinned to r1, the first run to start, so "another run" is always a later one;
  # a pin to a later run reaches work only in another provider's runtime, which one
  # runtime leaves out (`orchestration_test.exs` stops it). Or it names a run the
  # thread does not have, which is refused before any runtime hears of it (#461).
  # A run's "waiting" is "running" here, and Codex stands for every runtime.
  @items "writes a turn's items, streamed text and requests; no run's status changes"
  @changes "builds a transaction's changes; each transaction is one step"
  @preparing "a run that waits on its worktree, then starts through begin_turn/2 as a message does"
  @observe "what plugins hear of a turn (HalC2.Plugins.observe/1): reads a turn and its items; changes nothing"
  @steer "adds a message to the turn the runtime drives; here a message queues behind an active run"
  @unrecorded "a turn the store cannot record, and its end held until the store takes it: unrecorded_turns.maude, whose store never fails here"

  @partway "keeps the end a run's first abandon chose, which the store refused after a subagent's thread took it, for the ends after it; abandon/5 is one step here, so no end is ever partway"

  @stop_watch "marks a stop's request unanswered once its time is up, for the Force stop offer; changes no run"

  @watch_crash "TurnWatch keeps what it holds over its own crash, and takes it up again: unrecorded_turns.maude; the watch never crashes here"

  use HalC2.Proof,
    model: "turns.maude",
    module: "TURNS",
    check: "TURNS-PROPS",
    code: [
      {:exports, HalC2.Orchestration.TurnWatch},
      {:messages, HalC2.Orchestration.TurnWatch},
      {:exports, HalC2.Orchestration.IdleSessions},
      {:messages, HalC2.Orchestration.IdleSessions},
      {:exports, HalC2.Orchestration.Recovery},
      {:exports, HalC2.Orchestration.TurnWriter},
      {:messages, HalC2.Codex.ThreadRuntime},
      {:exports, HalC2.Orchestration},
      {:commands, HalC2.Orchestration, ~w(run.interrupt run.force-stop)}
    ],
    covers: %{
      "HalC2.Orchestration.dispatch/1" =>
        ~w(dispatch begin-turn retry start-failed delete stop-runtimes interrupt-any
           interrupt-unknown interrupt-undriven force-stop archive-release archive-idle
           archive-keep),
      "HalC2.Orchestration dispatch run.interrupt" =>
        ~w(interrupt-any interrupt-unknown interrupt-undriven),
      # Taken for any active run, it is modelled where the clients offer it: a user's
      # stop of the turn the runtime drives.
      "HalC2.Orchestration dispatch run.force-stop" => "force-stop",
      # dispatch/1 behind a receipt: a repeated command id is answered from it, unchanged.
      "HalC2.Orchestration.dispatch_once/1" =>
        ~w(dispatch begin-turn retry start-failed delete stop-runtimes interrupt-any
           interrupt-unknown interrupt-undriven force-stop archive-release archive-idle
           archive-keep),
      # dispatch/1's message path, split around a caller's own transaction (delegation).
      "HalC2.Orchestration.decide_dispatch/3" => "dispatch",
      "HalC2.Orchestration.dispatched/3" => ~w(begin-turn retry start-failed interrupt-any),
      # The Effects worker's one try of the work dispatch set going: a turn start is
      # begin-turn (or start-failed, through begin_turn_now's catch), an interrupt or
      # restart is interrupt-any/undriven, a continue is dispatch again; its steer,
      # respond, rollback, checkpoint, title and cleanup branches are the runtime and
      # item steps abstracted below, or change no run.
      "HalC2.Orchestration.execute_effect/3" =>
        ~w(begin-turn retry start-failed interrupt-any interrupt-undriven dispatch),
      "HalC2.Orchestration.start_next/1" =>
        ~w(start-next decideNext begin-turn retry start-failed),
      "HalC2.Orchestration.release_session/3" =>
        ~w(release-session release-idle keep-turn archive-release archive-idle archive-keep),
      # release_session/3 of the sessions the instances named run, thread by thread.
      "HalC2.Orchestration.release_instances/2" => ~w(release-session release-idle keep-turn),
      # The same at a turn's end of a thread release_instances/2 found mid-turn,
      # unless its session stopped since, or of an archived thread.
      "HalC2.Orchestration.release_marked/1" => ~w(release-session release-idle keep-turn),
      # cancel_queued/1, an interrupt of each active run, then release_session/3 once none is
      # left and the queue is empty.
      "HalC2.Orchestration.stop_plugin_thread/3" =>
        ~w(interrupt-any interrupt-undriven release-session release-idle keep-turn),
      "HalC2.Orchestration.runtime/1" => "begin-turn",
      "HalC2.Orchestration.earlier_run?/3" => ~w(stale-pin stop-work),
      "HalC2.Orchestration.TurnWriter.started/1" => "started",
      "HalC2.Orchestration.TurnWriter.commit_active/3" => "started",
      "HalC2.Orchestration.TurnWriter.finish/3" => "finish",
      "HalC2.Orchestration.TurnWriter.abandon/5" => ~w(abandon start-lost),
      # {:start_turn, _} goes on as {:take_turn, _}, or sends the turn back while an update
      # replaces Codex: nothing changed, and its start comes again after the update.
      "HalC2.Codex.ThreadRuntime handle_call {:start_turn, _}" => ~w(take started refused),
      "HalC2.Codex.ThreadRuntime handle_call {:take_turn, _}" => ~w(take started refused),
      "HalC2.Codex.ThreadRuntime handle_call {:interrupt, _}" =>
        ~w(interrupted stale-pin no-turn stop-work),
      # The same interrupt carrying the caller's stop id, so a stop its caller
      # gave up waiting for (and recorded as cancelled) delivers nothing: when it
      # is delivered it behaves as {:interrupt, _} does, and when it is not, the
      # interrupt step is simply never taken.
      "HalC2.Codex.ThreadRuntime handle_call {:interrupt, _, _}" =>
        ~w(interrupted stale-pin no-turn stop-work),
      # The deadline after a stop Codex answered and did not act on. It ends a turn the
      # runtime stopped itself; one a user asked to stop, this leaves for Codex or
      # Force stop to end.
      "HalC2.Codex.ThreadRuntime handle_info {:interrupt_deadline, _}" => "deadline",
      # Codex not going on with a goal within the grace its run waits between the
      # goal's turns: the run ends as a completed turn ends it.
      "HalC2.Codex.ThreadRuntime handle_info {:goal_grace, _}" => "finish",
      # The wait before retrying a turn Codex ended as overloaded: the retry goes on with
      # the run, and a retry Codex does not start ends it as a failed turn's end does.
      "HalC2.Codex.ThreadRuntime handle_info {:overload_retry, _}" => "finish",
      # A delegated child's end that waited to hear when its limit resets.
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:reply, {:limits_read, _}, _}}" =>
        "finish",
      "HalC2.Codex.ThreadRuntime handle_info {:reset_unanswered, _}" => "finish",
      # A provider retry that never recovered within its budget: the runtime's own
      # interrupt, whose end finish/3 turns into the retry's failure.
      "HalC2.Codex.ThreadRuntime handle_info {:retry_deadline, _}" => "retry-out",
      "HalC2.Orchestration.TurnWriter.retry_deadline/2" => "retry-out",
      "HalC2.Orchestration.TurnWriter.retry_ending/3" => ~w(stop-answered deadline),
      "HalC2.Codex.ThreadRuntime handle_call :interrupt" => ~w(interrupted no-turn stop-work),
      "HalC2.Codex.ThreadRuntime handle_call :release" =>
        ~w(release-idle keep-turn archive-idle archive-keep),
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:notification, _, _}}" =>
        ~w(finish stop-answered halt),
      "HalC2.Codex.ThreadRuntime handle_info {:EXIT, _, _}" => ~w(exit unwork),
      # Output that is not the protocol at all: the app-server session is closed
      # and the turn fails, as when the app-server exits under it.
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:invalid, _}}" => ~w(exit unwork),
      "HalC2.Orchestration.TurnWatch.claim/2" => "started",
      "HalC2.Orchestration.TurnWatch.release/1" => "release",
      "HalC2.Orchestration.TurnWatch.driven?/1" => ~w(end-abandoned interrupt-undriven),
      "HalC2.Orchestration.TurnWatch handle_call {:claim, _, _, _}" => "started",
      "HalC2.Orchestration.TurnWatch handle_cast {:release, _}" => "release",
      "HalC2.Orchestration.TurnWatch handle_call {:driven?, _}" => "claimed?",
      "HalC2.Orchestration.TurnWatch handle_info {:DOWN, _, :process, _, _}" =>
        ~w(gone abandon start-lost),
      # A start handed to the effects worker, which a crash of the worker loses, and one
      # the worker is done with: the model's disp, which is there or not.
      "HalC2.Orchestration.TurnWatch.starting/2" => ~w(begin-turn start-lost),
      "HalC2.Orchestration.TurnWatch handle_call {:starting, _, _, _}" =>
        ~w(begin-turn start-lost),
      "HalC2.Orchestration.TurnWatch.start_answered/1" => "answered",
      "HalC2.Orchestration.TurnWatch handle_cast {:start_answered, _}" => "answered",
      # A runtime stopped with its plugin while the MC runs (HalC2.Plugins' stop/2) is
      # marked first, and TurnWatch ends its turn as at [crash]: its :shutdown counts
      # as a crash.
      "HalC2.Orchestration.TurnWatch.stopping/2" => "crash",
      "HalC2.Orchestration.TurnWatch handle_call {:stopping, _, _}" => "crash",
      "HalC2.Orchestration.IdleSessions.check/0" => ~w(end-abandoned release-session),
      "HalC2.Orchestration.IdleSessions handle_call :check" => ~w(end-abandoned release-session),
      "HalC2.Orchestration.IdleSessions handle_info :check" => ~w(end-abandoned release-session),
      "HalC2.Orchestration.Recovery.run/0" => ~w(restart settle hold),
      "HalC2.Orchestration.Recovery.settle/2" => ~w(settle hold),
      # A clean stop settles, before the stop, what the next boot would.
      "HalC2.Orchestration.Recovery.shut_down/0" => ~w(settle hold),
      "HalC2.Orchestration.Recovery.continue/0" => "settle",
      "HalC2.Orchestration.IdleSessions.live?/1" => "claimed?",
      # The checkpoint a restart left to capture finishes its turn.
      "HalC2.Orchestration.TurnWriter.checkpointed/4" => "finish"
    },
    abstracts: %{
      "HalC2.Orchestration.TurnWatch.drivers/0" =>
        "lists the claims for Force stop to find a plugin runtime; changes no run",
      "HalC2.Orchestration.TurnWatch handle_call :drivers" =>
        "lists the claims for Force stop to find a plugin runtime; changes no run",
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:reply, {:interrupt_answered, _}, _}}" =>
        "arms the {:interrupt_deadline, _} fallback once Codex acknowledges a stop; ends no run",
      "HalC2.Orchestration.stop_unanswered/2" =>
        "marks a stop's request unanswered after its grace, for the Force stop offer; changes no run",
      "HalC2.Orchestration.TurnWatch.watch_stop/3" => @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_call {:watch_stop, _, _, _}" => @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_info {:stop_due, _, _, _}" => @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_info {{:stop_tried, _, _, _}, _, :process, _, :normal}" =>
        @stop_watch,
      "HalC2.Orchestration.TurnWatch handle_info {{:stop_tried, _, _, _}, _, :process, _, _}" =>
        @stop_watch,
      "HalC2.Orchestration.rewatch_stops/1" =>
        "arms stop_unanswered/2 again for a reattached run after a restart; changes no run",
      "HalC2.Orchestration.handle/2" =>
        "serves reads and other RPCs; messages arrive by dispatch/1",
      "HalC2.Orchestration.launch_thread/2" =>
        "creates a thread, then sends its message as dispatch/1 does",
      "HalC2.Orchestration.organize_plugin_thread/3" =>
        "settles a plugin's thread, as thread_settled/2 says, and lists or unlists it: no run changes",
      # A send that would start a turn checks it first (HalC2.Mcp.Tools.deliver/3).
      "HalC2.Orchestration.restore_worktree/1" =>
        "makes a thread's missing worktree again before a turn runs in it: files on disk, no run changes",
      "HalC2.Orchestration.recreate_worktree/2" =>
        "restore_worktree/1 for a terminal, which holds the folder's lease: files on disk, no run changes",
      "HalC2.Orchestration.restore_checkout/1" =>
        "restore_worktree/1 for a rewind that restores files, for a folder without its checkout too: files on disk, no run changes",
      "HalC2.Orchestration.thread_settled/2" =>
        "stops a settled thread's idle session, as release_session/3 does, closes its idle terminals and runs its project's settle action: no run changes",
      "HalC2.Orchestration.release_prepared/2" => @preparing,
      "HalC2.Orchestration.progress_prepared/3" => @preparing,
      "HalC2.Orchestration.fail_prepared/5" => @preparing,
      "HalC2.Orchestration.retry_prepared/2" => @preparing,
      "HalC2.Orchestration.delegated?/1" => "reads a thread's lineage",
      "HalC2.Orchestration.requested_settle/5" =>
        "settles a thread an agent asked to settle when its turn ended, in the end's own transaction: sidebar organization, no run changes",
      "HalC2.Orchestration.cancel_queued/1" =>
        "the model has no cancel of one queued run: it only shortens the queue",
      # A restart whose interrupted run never ends fails its message; one transaction,
      # nothing once the run has left the queue, so a run that started is never failed.
      "HalC2.Orchestration.fail_queued/4" =>
        "the model sends no restart, and has no failure of one queued run: it only shortens the queue",
      "HalC2.Orchestration.give_up_resume/3" =>
        "takes back the resume due at a usage limit's reset: thread data, no run changes",
      "HalC2.Orchestration.warn_prepared/4" => @items,
      # Cancels a thread's open message questions (a delegated task's end): request items only.
      "HalC2.Orchestration.dismiss_questions/1" => @items,
      "HalC2.Orchestration.close_stale_questions/2" => @items,
      "HalC2.Orchestration.run_taken/2" => @items,
      "HalC2.Orchestration.selection_steered/4" =>
        "marks a steer with the model its run went on with, which the run keeps as data: no run changes state",
      "HalC2.Orchestration.upsert/4" => @changes,
      "HalC2.Orchestration.create/3" => @changes,
      "HalC2.Orchestration.next_ordinal/1" => @changes,
      "HalC2.Orchestration.driver_for/1" => "names an instance's driver",
      "HalC2.Orchestration.run_under_way?/1" =>
        "reads whether a run's status is one the model's runs are under way in; it changes no run",
      "HalC2.Orchestration.TurnWriter.stop_requested?/1" =>
        "reads whether a stop was recorded for a starting run; such a run ends interrupted before its prompt goes out, as one stopped before `started` does; it changes no run",
      "HalC2.Orchestration.thread_deleted?/1" =>
        "reads whether a thread was deleted, which ended its runs; no runtime starts for one (#612); it changes no run",
      "HalC2.Orchestration.TurnWriter.run_ended?/1" =>
        "reads whether a starting run already ended (its thread was deleted, #612); such a run sends no prompt, as `started` refuses an ended run; it changes no run",
      "HalC2.Orchestration.TurnWriter.own_branch?/3" =>
        "reads a thread's branch and whether another of its runs is under way, for the turn-end pull request lookup; it changes no run",
      "HalC2.Orchestration.session_call/2" =>
        "answers a call into a session that stopped mid-call as a lookup that found none would; it changes no run",
      "HalC2.Orchestration.TurnWriter.run_clock/3" =>
        "the startedAt a run is marked running with; a timestamp, not a state",
      "HalC2.Orchestration.TurnWriter.commit/2" => @items,
      "HalC2.Orchestration.TurnWriter.observed_item/1" => @observe,
      "HalC2.Orchestration.TurnWriter.new_conversation?/1" => @observe,
      "HalC2.Orchestration.TurnWriter.observe_started/1" => @observe,
      "HalC2.Orchestration.TurnWriter.buffer/4" => @items,
      "HalC2.Orchestration.TurnWriter.flush_soon/1" => @items,
      "HalC2.Orchestration.TurnWriter.flush/2" => @items,
      "HalC2.Orchestration.TurnWriter.split_ready/1" => @items,
      "HalC2.Orchestration.TurnWriter.item_id/2" => @items,
      "HalC2.Orchestration.TurnWriter.ensure_item/5" => @items,
      "HalC2.Orchestration.TurnWriter.confirmed/2" => @items,
      "HalC2.Orchestration.TurnWriter.finish_item/5" => @items,
      "HalC2.Orchestration.TurnWriter.end_item/5" => @items,
      "HalC2.Orchestration.TurnWriter.observe_item/3" => @observe,
      "HalC2.Orchestration.TurnWriter.finish_plan/3" => @items,
      "HalC2.Orchestration.TurnWriter.say_thought/2" => @items,
      "HalC2.Orchestration.TurnWriter.plans_ended/4" => @changes,
      "HalC2.Orchestration.TurnWriter.woken_by_request/3" => @changes,
      "HalC2.Orchestration.TurnWriter.write_todo/4" => @items,
      "HalC2.Orchestration.TurnWriter.open_request/6" => @items,
      "HalC2.Orchestration.TurnWriter.open_question/3" => @items,
      "HalC2.Orchestration.TurnWriter.open_async_question/3" => @items,
      "HalC2.Orchestration.TurnWriter.resolve_request/4" => @items,
      "HalC2.Orchestration.TurnWriter.close_requests/3" => @items,
      "HalC2.Orchestration.TurnWriter.session_ended/2" => @items,
      "HalC2.Orchestration.TurnWriter.session_stopped/2" => @items,
      "HalC2.Orchestration.TurnWriter.close_open_items/2" => @items,
      "HalC2.Orchestration.TurnWriter.retrying/2" =>
        "arms the retry budget's timer, whose expiry is {:retry_deadline, _}; no run changes",
      "HalC2.Orchestration.TurnWriter.rearm_retry/1" =>
        "arms a taken-over turn's retry budget again, as retrying/2 does; no run changes",
      "HalC2.Orchestration.TurnWriter.went_on/1" => @items,
      "HalC2.Orchestration.TurnWriter.holding_retry/2" => @items,
      "HalC2.Orchestration.TurnWriter.stopped_limit/4" =>
        "arms a usage limit's recovery on the thread of a run that already finished failed; no run changes",
      "HalC2.Orchestration.TurnWriter.learned_reset/4" =>
        "fills in a finished run's usage-limit reset once the provider reports it; no run changes",
      "HalC2.Orchestration.TurnWriter.message_request?/1" => @items,
      "HalC2.Orchestration.TurnWriter.answerable_question?/1" => "reads a question's options",
      "HalC2.Orchestration.TurnWriter.start_failure/2" => "the message a failed start ends with",
      "HalC2.Orchestration.TurnWriter.provider_turn_ended/3" => @unrecorded,
      "HalC2.Orchestration.TurnWatch.unrecorded/3" => @unrecorded,
      "HalC2.Orchestration.TurnWatch.ending/2" => @partway,
      "HalC2.Orchestration.TurnWatch.ended/1" => @partway,
      "HalC2.Orchestration.TurnWatch.attempted/2" =>
        "for tests: waits on TurnWatch's next try at an unrecorded end; changes nothing",
      "HalC2.Orchestration.TurnWatch handle_call {:posted, _, _}" => @watch_crash,
      "HalC2.Orchestration.TurnWatch handle_cast {:posted, _, _}" => @watch_crash,
      "HalC2.Orchestration.TurnWatch handle_call _" => @watch_crash,
      "HalC2.Orchestration.TurnWatch handle_cast _" => @watch_crash,
      "HalC2.Orchestration.TurnWatch handle_info _" => @watch_crash,
      "HalC2.Orchestration.TurnWatch handle_info {:\"ETS-TRANSFER\", _, _, _}" => @watch_crash,
      "HalC2.Orchestration.TurnWatch handle_cast {:unrecorded, _, _, _}" => @unrecorded,
      "HalC2.Orchestration.TurnWatch handle_call {:attempted, _}" =>
        "for tests: answers when a try at an unrecorded end fails or records; changes nothing",
      "HalC2.Orchestration.TurnWatch handle_info {:retry, _}" => @unrecorded,
      "HalC2.Orchestration.TurnWatch handle_info {:attempted, _, _}" => @unrecorded,
      "HalC2.Orchestration.TurnWatch.watch_leftover/2" => @unrecorded,
      "HalC2.Orchestration.TurnWatch.leftover_ended/3" => @unrecorded,
      "HalC2.Orchestration.TurnWatch.leftover_recorded/2" => @unrecorded,
      "HalC2.Orchestration.TurnWatch handle_call {:watch_leftover, _, _, _}" => @unrecorded,
      "HalC2.Orchestration.TurnWatch handle_cast {:leftover_ended, _, _, _}" => @unrecorded,
      "HalC2.Orchestration.TurnWatch handle_cast {:leftover_recorded, _, _}" => @unrecorded,
      "HalC2.Orchestration.TurnWatch handle_info {:retry_leftover, _}" => @unrecorded,
      "HalC2.Orchestration.TurnWatch handle_info {:leftover_attempted, _, _}" => @unrecorded,
      "HalC2.Codex.ThreadRuntime handle_call {:steer, _, _}" => @steer,
      "HalC2.Codex.ThreadRuntime handle_call {:respond, _, _}" => @items,
      "HalC2.Codex.ThreadRuntime handle_call {:rollback, _}" =>
        "rolls back the checkout between turns; no run changes",
      "HalC2.Codex.ThreadRuntime handle_call {:upload_feedback, _}" =>
        "sends feedback; no run changes",
      "HalC2.Codex.ThreadRuntime handle_call :settle" => "a barrier for tests; changes nothing",
      "HalC2.Codex.ThreadRuntime handle_call :archive" =>
        "between turns, just before IdleSessions' release, has Codex put the conversation away; changes no run, and a turn that comes between the two opens it again as it starts; prop/hal_c2/codex_archived_child_prop_test.exs runs it",
      "HalC2.Codex.ThreadRuntime handle_call :mcp_session" =>
        "reads the connection an MCP app's requests use; changes nothing",
      "HalC2.Codex.ThreadRuntime handle_call {:mcp_origin_run_id, _, _}" =>
        "reads the run id that issued an MCP tool call for flow attribution; changes no run",
      "HalC2.Codex.ThreadRuntime handle_call :mcp_resume" =>
        "opens an unloaded native thread again for an MCP app's request; no run changes",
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
      "HalC2.Codex.ThreadRuntime handle_info _" =>
        "ignores what it does not know, and hands every message to Unrecorded.handle_info/4, which only acts when the store fails (#{@unrecorded})",
      "HalC2.Codex.ThreadRuntime handle_call _" =>
        "hands every call to Unrecorded.handle_call/4, which only acts while the store fails a turn (#{@unrecorded})",
      "HalC2.Orchestration.TurnWatch.start_link/1" =>
        "starts the process TurnWatch's rules run in",
      "HalC2.Orchestration.IdleSessions.start_link/1" => "starts the timer the idle rules run on",
      "HalC2.Orchestration.IdleSessions.mark/3" =>
        "records which runtimes to release at the turn's end; it changes no run, and the release is release_marked/1",
      "HalC2.Orchestration.IdleSessions.unmark/1" =>
        "records which runtimes to release at the turn's end; it changes no run, and the release is release_marked/1",
      "HalC2.Orchestration.IdleSessions.marked/1" =>
        "reads which runtimes to release at the turn's end, or at the next turn's start before it reaches them; it changes no run, and the release is release_marked/1",
      "HalC2.Orchestration.IdleSessions.settle_quiet_tasks/0" =>
        "the periodic check's settling of delegated tasks, public for the delegation property; it ends no run and releases no session, and proof/models/delegation.maude has it as sweep",
      "HalC2.Orchestration.Recovery.leaving/1" =>
        "stands in for :init stopping in a test; stopping?/0 is abstracted",
      "HalC2.Orchestration.Recovery.start_reattach/0" =>
        "connects to programs that outlive the MC, which here stop with it; Durable's own tests hold it",
      "HalC2.Codex.ThreadRuntime handle_info :runtime_mode_set" =>
        "ends what the user always allowed this session; no turn starts or ends",
      "HalC2.Codex.ThreadRuntime handle_info {:command_stop, _, _}" =>
        "notes that the user is stopping a background command, so its end wakes no one; changes no run",
      "HalC2.Codex.ThreadRuntime handle_call {:adopt, %{dir: _, snapshot: _}}" =>
        "programs here stop with the MC; a failed adoption settles as restart does",
      "HalC2.Codex.ThreadRuntime handle_info {:json_rpc, _, {:checkpoint, _}}" =>
        "saves state to a file for a later boot; no run changes",
      "HalC2.Codex.ThreadRuntime handle_info :durable_save" =>
        "saves state to a file for a later boot; no run changes",
      "HalC2.Codex.ThreadRuntime handle_info {:leftover_deadline, _}" =>
        "fails a follow-up held behind a turn left over from one the store could not record (#{@unrecorded})",
      "HalC2.Codex.ThreadRuntime handle_info {:leftover_ended, _, _}" =>
        "records the end of a turn left over from one the store could not record (#{@unrecorded})",
      "HalC2.Orchestration.Recovery.start_link/0" => "runs run/0 at boot, as restart does",
      "HalC2.Orchestration.Recovery.stopping?/0" =>
        "a runtime stopping with the MC leaves its turn to Recovery, as restart's wipe does",
      "HalC2.Orchestration.Recovery.cut_off?/1" =>
        "reads whether a restart ended an item; changes nothing, and no run's status turns on it",
      "HalC2.Orchestration.Recovery.cut_off/1" =>
        "marks an item its runtime ends as cut off, for cut_off?/1 to read; changes no run",
      "HalC2.Orchestration.Recovery.background_note/2" =>
        "builds the note the next turn reads about background work that ended; it changes no run, and what commits it is end_orphaned_work/1, release_session/3 or the settle",
      "HalC2.Orchestration.Recovery.end_orphaned_work/1" =>
        "ends the background items a finished run left marked running once no provider process is left to run them; no run's status changes",
      "HalC2.Orchestration.Recovery.deliverable?/2" =>
        "checks a continuation is still wanted when its effect runs; one sent is a message as dispatch/1 has it, one not wanted sends nothing",
      "HalC2.Orchestration.Recovery.retry/2" =>
        "sends a continuation its agent never took again, as a message dispatch/1 starts; proof/models/delegation.maude has the wait and the retry",
      "HalC2.Orchestration.Recovery.goes_on?/3" =>
        "reads whether a thread still wants its continuation; changes nothing",
      "HalC2.Orchestration.Recovery.unstarted?/2" =>
        "reads whether a run is still to start, as settle and start-lost ask; changes nothing",
      "HalC2.Orchestration.Recovery.never_began?/1" =>
        "reads whether a run ended before its agent took the prompt; changes nothing"
    },
    environment: %{
      "crash" => "the runtime's process crashes",
      "raise" => "begin_turn/2 raises before it calls the runtime",
      "time-out" => "start_turn/2's call to the runtime times out",
      "lose-start" => "the effects worker crashes with a turn's start",
      "refused" => "the provider refuses to start the turn",
      "exit" => "the app-server exits under a turn",
      "background" => "the provider completes a turn leaving a command running",
      "go-on" => "the provider goes on with a turn, asked to stop it or not",
      "restart" => "the MC stops and starts again"
    },
    scenarios: %{
      "mc/orchestration/runs.feature" => [
        "A provider that dies while starting the turn fails the run",
        "A provider session that cannot be opened fails the run",
        "A turn that ends after its thread was deleted stays cancelled",
        "A turn that starts after its thread was deleted stays cancelled",
        "A turn that starts after its start gave up stays failed",
        "A turn stuck retrying fails once the provider has been silent too long",
        "Force stop ends the turn and kills the thread's own agent",
        "The next queued message starts when a run ends",
        "Interrupting the running turn",
        "Interrupting when nothing is running is refused",
        "Interrupting a run the thread does not have changes nothing",
        "Stopping the provider session of an idle thread",
        "Stopping the provider session while a turn runs is refused"
      ],
      "mc/orchestration/recovery-and-idle-sessions.feature" => [
        "A turn whose runtime crashes ends as failed",
        "Stopping a turn whose runtime is gone ends it",
        "A session that is still in use is never released",
        "A message sent as its idle session is released still runs",
        "A turn cut off by a restart is interrupted at boot"
      ],
      "mc/orchestration/queue-and-steering.feature" => [
        "A held queue does not start when a run the user did not start ends"
      ]
    }

  # Rules the environment may or may not take; the code's own may not stop. Codex ending
  # a turn asked to stop is among them: it may never act on the stop and go on with the
  # turn, and Force stop is then the way out.
  @faults ~w(crash raise time-out lose-start refused exit restart retry-out go-on
             stop-answered)
  # Every step the code takes by itself, and two that need Codex: it ends a turn no one
  # stopped ([finish]), and answers the runtime's own stop, which starts the deadline
  # ([deadline]). A user's stop ends by neither of these, but by Codex acting on it
  # ([stop-answered]) or by the user's Force stop, so neither is in the list.
  @fair ~w(dispatch begin-turn start-failed start-next take started finish deadline interrupted
           stale-pin no-turn stop-work interrupt-any interrupt-unknown interrupt-undriven delete
           stop-runtimes abandon start-lost
           end-abandoned release-session release-idle keep-turn retry archive-release
           archive-idle archive-keep)

  # turns(faults, interrupt, delete, idle timer): an interrupt pinned to r1, the run
  # the client read as active, one for whatever runs (`any`), or one for a run the
  # thread does not have (`unknown`), at dispatch or come to interrupt_undriven/2.
  @inits [
    "turns(2, empty, false, ready)",
    "turns(2, intr(r1), false, ready)",
    "turns(2, intr(any), false, ready)",
    "turns(2, empty, true, ready)",
    "turns(3, intr(r1), true, ready)",
    "turns(2, intr(unknown), false, ready)",
    "turns(2, undriven(unknown), false, ready)",
    # An archive releasing the runtime alongside IdleSessions.
    "turns(2, archiving, false, ready)",
    "turns(2, archiving intr(r1), false, ready)"
  ]

  for init <- @inits do
    test "a thread never runs two turns at once, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "twice", [])
    end

    test "a run that ended stays as it ended, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "flipped", [])
    end

    test "an interrupt pinned to a run never ends another, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "stray", [])
    end

    test "a thread's turns never get stuck, from #{init}", %{proof: proof} do
      refute_deadlock(proof, unquote(init), "settled", besides: @faults)
    end
  end

  test "an interrupt for an unknown run reaches no runtime", %{proof: proof} do
    refute_reachable(proof, "turns(2, intr(unknown), true, ready)", "reached", [])
  end

  # Each part of #461's fix, switched off, lets in the bad state it keeps out.
  test "without the refusal, an unknown run's interrupt reaches the runtimes", %{proof: proof} do
    assert_reachable(proof, "turns(2, intr(unknown) unrefused, false, ready)", "reached")
  end

  test "with the fallback, an unknown run's interrupt ends another", %{proof: proof} do
    assert_reachable(proof, "turns(2, undriven(unknown) fallback, false, ready)", "stray")
  end

  # IdleSessions releases a runtime between its check for an active run and a message
  # that starts one there: the runtime keeps a turn it took, and a start it stopped
  # under is tried again.
  for init <- [
        "turns(0, intr(r1), true, ready)",
        "turns(0, intr(any), true, ready)",
        "turns(0, intr(r1), false, ready)",
        "turns(0, archiving, false, ready)"
      ] do
    test "no run fails unless something faults, from #{init}", %{proof: proof} do
      refute_reachable(proof, unquote(init), "failed?", [])
    end
  end

  # Every run ends, and a queued message starts once none is active.
  @all_end "[] (active(r1) -> <> ~ active(r1)) /\\ [] (active(r2) -> <> ~ active(r2)) /\\ " <>
             "[] (active(q) -> <> ~ active(q)) /\\ [] (waiting(q) -> <> ~ waiting(q)) /\\ " <>
             "[] (waiting(r2) -> <> ~ waiting(r2))"

  # So they do where no user stops a turn.
  for init <- [
        "turns(2, empty, false, ready)",
        "turns(2, empty, true, ready)",
        "turns(1, intr(unknown), false, ready)",
        "turns(1, archiving, false, ready)"
      ] do
    test "every run ends, and a queued message starts once none is active, from #{init}",
         %{proof: proof} do
      assert_ltl(proof, unquote(init), @all_end, fair: @fair)
    end
  end

  # After a user's stop they do if Codex acts on it, and they do if the user takes Force
  # stop; the MC alone gets every run to its end or to waiting for one of the two.
  for init <- [
        "turns(2, intr(r1), false, ready)",
        "turns(1, intr(r1), true, ready)",
        "turns(1, intr(any), false, ready)"
      ] do
    for {way, rule} <- [
          {"Codex acts on a stop", "stop-answered"},
          {"the user force stops", "force-stop"}
        ] do
      test "every run ends, and a queued message starts, when #{way}, from #{init}",
           %{proof: proof} do
        assert_ltl(proof, unquote(init), @all_end, fair: [unquote(rule) | @fair])
      end
    end

    test "every run ends or waits on a user's stop, and so does what queued behind it, from #{init}",
         %{proof: proof} do
      formula =
        for(
          state <- ~w[active(r1) active(r2) active(q) waiting(q) waiting(r2)],
          do: "[] (#{state} -> <> (~ #{state} \\/ stopping))"
        )
        |> Enum.join(" /\\ ")

      assert_ltl(proof, unquote(init), formula, fair: @fair)
    end
  end

  # With neither, a stopped run stays active: the MC does not end it by itself.
  test "a run whose stop Codex never acts on goes on until Force stop", %{proof: proof} do
    assert_raise ExUnit.AssertionError, fn ->
      assert_ltl(proof, "turns(0, intr(r1), false, ready)", @all_end, fair: @fair)
    end
  end
end
