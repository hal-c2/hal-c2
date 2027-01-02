# Sources:
#   https://github.com/pingdotgg/t3code/pull/39027
#   https://github.com/pingdotgg/t3code/pull/39299
#   https://github.com/pingdotgg/t3code/pull/39502
#   https://github.com/pingdotgg/t3code/pull/31021
#   https://github.com/pingdotgg/t3code/pull/37325
#   https://github.com/pingdotgg/t3code/pull/37156
#   https://github.com/pingdotgg/t3code/pull/31038
#   https://github.com/pingdotgg/t3code/pull/36635
#   https://github.com/pingdotgg/t3code/pull/36526
#   https://github.com/pingdotgg/t3code/pull/31640
#   https://github.com/pingdotgg/t3code/pull/14424
#   https://github.com/pingdotgg/t3code/pull/34639
#   https://github.com/pingdotgg/t3code/pull/32349
#   https://github.com/pingdotgg/t3code/pull/29208
#   https://github.com/pingdotgg/t3code/pull/33152
#   https://github.com/pingdotgg/t3code/pull/33269
#   https://github.com/pingdotgg/t3code/pull/27252
#   https://github.com/pingdotgg/t3code/pull/23313
#   https://github.com/pingdotgg/t3code/pull/19646
#   https://github.com/pingdotgg/t3code/pull/24299
#   https://github.com/pingdotgg/t3code/pull/23169
#   https://github.com/pingdotgg/t3code/pull/22846
#   https://github.com/pingdotgg/t3code/pull/16303
#   https://github.com/pingdotgg/t3code/pull/19023
#   https://github.com/pingdotgg/t3code/pull/19131
#   https://github.com/pingdotgg/t3code/pull/15571
#   https://github.com/pingdotgg/t3code/pull/15442
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/24172
#   https://github.com/pingdotgg/t3code/pull/26782
#   https://github.com/pingdotgg/t3code/pull/28520
#   packages/contracts/src/orchestrationV2.ts (message.dispatch, message.updated, run.created,
#     run.updated, run-attempt.created, run-attempt.updated, node.updated, turn-item.updated,
#     provider-session.attached, provider-session.updated, provider-session.detach,
#     provider-session.detached, provider-thread.updated, provider-turn.updated,
#     checkpoint-scope.created, run.interrupt)
#   packages/contracts/src/rpc.ts (orchestration.dispatchCommand, provider.uploadFeedback)
#   apps/server-ex/lib/hal_c2/orchestration.ex (dispatch_message, new_run, begin_turn, release_session)
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex
#   apps/server-ex/lib/hal_c2/codex/thread_runtime.ex (begin_turn, interrupt)
#   https://github.com/hal-c2/hal-c2/issues/1285 (a stop that ends an unrecorded turn, #1398)
#   apps/server-ex/proof/models/turns.maude
#   apps/server/src/orchestration-v2/ (run lifecycle)
#   apps/server/src/orchestration-v2/RunExecutionService.ts (interrupt outcome, open subagents, bare
#     compact command, preparation failure, events of threads sharing a provider process)
#   apps/server/src/orchestration-v2/Orchestrator.ts (interrupt request item)
#   apps/server/src/orchestration-v2/assistantStreaming.ts (what paragraph streaming holds back)
#   apps/server/src/orchestration-v2/EventSink.ts (late updates of an attempt that was replaced)
#   apps/server/src/orchestration-v2/ProviderFailure.ts (failure messages, redaction, retry titles)
#   apps/server/src/orchestration-v2/ProviderAdapterRegistry.ts (sign-in changes block session starts)
#   apps/server/src/orchestration-v2/ProviderTurnStartService.ts (sign-out and compact commands)
#   apps/server/src/orchestration-v2/ProviderSessionManager.ts (workspace checks, sign-out closes sessions)
#   apps/server/src/provider/Errors.ts (ProviderInstanceNotFoundError),
#     apps/server/src/provider/Services/ProviderInstanceRegistry.ts
#   docs/internals/glossary.md
#   https://github.com/pingdotgg/t3code/pull/34912
#   https://github.com/pingdotgg/t3code/pull/35013
#   https://github.com/pingdotgg/t3code/pull/35948
#   https://github.com/pingdotgg/t3code/pull/23650
Feature: Runs and turns
  Sending a message to an idle thread starts a run. The engine records the
  message, the run, its attempt and its root node, starts the provider turn, and
  writes what the provider streams back as turn items until the root completes.

  Background:
    Given an MC with a project "demo" rooted at a git repository
    And thread "t1" exists in "demo" with provider "codex"

  @mc
  Scenario: A message to an idle thread starts a run
    When the user sends "Add a test" to "t1"
    Then "t1" has a run with ordinal 1 that is starting
    And the run has an attempt and a root turn node
    And the user message "Add a test" is recorded with a turn-start turn item
    And the dispatch answers with the thread's stream sequence

  @mc
  Scenario: Run ordinals count up per thread
    Given "t1" has completed one run
    When the user sends another message to "t1"
    Then the new run has ordinal 2

  @mc
  Scenario: A message to an unknown thread is refused
    When the user sends "Hi" to thread "missing"
    Then the command fails with "unknown thread missing"

  @mc
  Scenario: A message to a thread whose provider instance is unknown is refused
    Given thread "t2" exists in "demo" with provider instance "removed_instance"
    And the MC has no provider instance "removed_instance"
    When the user sends "Hi" to "t2"
    Then the provider instance is reported as unavailable
    And no turn starts on any other provider

  @mc
  Scenario: The first run of a thread opens a provider session and provider thread
    When the user sends "Hi" to "t1"
    Then "t1" has a provider session for "codex" that is ready
    And "t1" has a provider thread for "codex" recording run ordinal 1
    And "t1" has one root checkpoint scope rooted at its working directory

  # Upstream #39502: a finished turn stayed running for minutes behind the output of twenty other
  # threads.
  @backlog @mc @priority-high
  Scenario: A finished turn does not wait behind the output of other threads
    Given twenty other threads' agents are streaming output faster than the MC can save it
    When the agent of "t1" finishes its turn
    Then the run of "t1" is completed before the other threads' waiting output is saved
    And what each thread's agent wrote is still saved in the order it was written

  @mc
  Scenario: A later run reuses the provider thread and moves the checkpoint scope to it
    Given "t1" has completed one run
    When the user sends another message to "t1"
    Then the provider thread records run ordinal 2
    And the root checkpoint scope follows the new run

  @mc
  Scenario: A stopped provider session is ready again for the next run
    Given the provider session of "t1" was stopped while idle
    When the user sends "Hi" to "t1"
    Then the provider session of "t1" is ready
    And the provider resumes its earlier conversation

  @mc
  Scenario: A run uses the message's model selection over the thread's
    Given "t1" uses model "gpt-a"
    When the user sends "Hi" to "t1" choosing model "gpt-b"
    Then the run records model "gpt-b"

  @mc
  Scenario: A run works in the thread's worktree when it has one
    Given "t1" is in worktree "/work/x"
    When the user sends "Hi" to "t1"
    Then the turn runs in "/work/x"

  @mc
  Scenario: A worktree that was removed is recreated before the turn starts
    Given "t1" is in worktree "/work/x" and that folder no longer exists
    When the user sends "Hi" to "t1"
    Then the worktree is recreated from the branch of "t1"
    And only then does the turn start

  @mc
  Scenario: A run works in the project root when the thread has no worktree
    When the user sends "Hi" to "t1"
    Then the turn runs in the root of "demo"

  @mc
  Scenario: A baseline checkpoint is captured before the first turn
    When the user sends "Hi" to "t1"
    Then a checkpoint for ordinal 0 exists before the turn starts

  @mc
  Scenario Outline: Provider output becomes turn items
    Given "t1" has a running turn
    When the provider reports <output>
    Then the run has a "<item>" turn item

    Examples:
      | output                      | item              |
      | assistant text              | assistant_message |
      | reasoning                   | reasoning         |
      | a command it ran            | command_execution |
      | a file it changed           | file_change       |
      | a web search                | web_search        |
      | a dynamic tool call         | dynamic_tool      |
      | a proposed plan             | proposed_plan     |
      | a to-do list                | todo_list         |

  @mc
  Scenario: Assistant text streams into a message that ends when the turn item finishes
    Given "t1" has a running turn
    When the provider streams assistant text in several chunks
    Then one assistant message grows with each chunk
    And the message stops streaming when the provider finishes it

  @mc
  Scenario Outline: Streaming mode decides how often assistant text is written
    Given project "demo" streams responses by "<mode>"
    And "t1" has a running turn
    When the provider streams assistant text
    Then the text is written <cadence>

    Examples:
      | mode      | cadence                                                             |
      | paragraph | a paragraph or closed code fence at a time, at most every 400 ms    |
      | turn      | only at a boundary such as the end of the item                       |

  @mc
  Scenario: Paragraph streaming is the default
    Given project "demo" has no response streaming setting
    When a turn streams assistant text
    Then the text is written a paragraph at a time

  @mc
  Scenario: Reasoning streams by the same mode as the reply
    Given project "demo" streams responses by "paragraph"
    And "t1" has a running turn
    When the provider streams reasoning text
    Then the reasoning is written a paragraph at a time, at most every 400 ms
    And by "turn" it is written only when the reasoning is finished

  @mc
  Scenario Outline: Paragraph streaming holds back text whose shape could still change
    Given project "demo" streams responses by "paragraph"
    And "t1" has a running turn
    When the provider has streamed <text so far>
    Then <what is written>

    Examples:
      | text so far                                             | what is written                                   |
      | a paragraph and half of the next line                   | only the paragraph is written                     |
      | a paragraph and an opened code block with blank lines   | nothing inside the open code block is written     |
      | a code block nested in a list item, then its close      | the text up to and including the close is written |
      | a first paragraph with no blank line after it yet       | nothing is written                                |

  @mc
  Scenario: The held-back tail is written when the reply finishes
    Given project "demo" streams responses by "paragraph"
    And the provider streamed a reply that ends without a blank line
    When the provider finishes the reply
    Then the whole reply is written at once, whatever was held back

  # Upstream #19023: a held-back reply written at turn end stays where it was said.
  @mc
  Scenario: A held-back reply cut off by a steer keeps its place
    Given the agent's reply is partly held back
    And the user steers the turn before the reply finishes
    When the turn ends and the held-back reply is written
    Then the reply appears before the steer and what followed it, where the agent said it

  @mc
  Scenario: Tool output streams without waiting for a paragraph
    Given "t1" has a running turn
    When a command the agent runs prints output
    Then the output is written as it arrives

  @mc
  Scenario: A completed turn completes the run and captures a checkpoint
    Given "t1" has a running turn
    When the provider completes the turn
    Then the run is completed
    And a ready checkpoint for the run exists with the files it changed
    And the run has a checkpoint turn item

  @mc
  Scenario: Items still running when the turn ends are closed
    Given "t1" has a running turn with a web search still running
    When the provider completes the turn
    Then no turn item of the run is still running

  @mc
  Scenario: A failed turn records the error on the provider session
    Given "t1" has a running turn
    When the provider fails the turn with "rate limited"
    Then the run is failed
    And the provider session's last error is "rate limited"

  @mc
  Scenario: A provider that dies while starting the turn fails the run
    Given the provider process exits while "t1" starts a turn
    Then the run is failed with "The provider stopped while starting the turn."
    And "t1" can take its next message

  @mc
  Scenario: A provider that dies while starting the turn says why
    Given the provider process exits saying "Config files in mise.toml are not trusted." while "t1" starts a turn
    Then the run is failed, and its error ends with "It said:\nConfig files in mise.toml are not trusted."

  # Upstream #39299: macOS refusing the CLI a project in Desktop, Documents or Downloads showed only
  # that the turn could not start.
  @backlog @mc @shared
  Scenario Outline: A provider CLI refused access to the project folder says how to grant it
    Given on macOS the <provider> CLI exits with code 1 as it starts, printing "Operation not permitted (EPERM)"
    When the user sends a message on <provider>
    Then the turn fails saying the CLI exited with code 1
    And it says to allow access under System Settings > Privacy & Security > Files and Folders
    And what the CLI printed is in the MC's log and not in the message

    @plugin-claude
    Examples:
      | provider |
      | Claude   |

    @plugin-codex
    Examples:
      | provider |
      | Codex    |

  # Upstream #16303: known reasons a provider refused a turn were hidden behind a generic failure.
  @mc @priority-low
  Scenario Outline: A turn the provider refuses to start says why
    Given the provider refuses to start the turn of "t1" because <cause>
    Then the run is failed with "<message>"
    And the provider's own details are not shown as the message

    Examples:
      | cause                                 | message                                                    |
      | an attached file could not be read    | An attachment could not be read. Attach it again.          |
      | it is still running the previous turn | The previous turn is still running. Wait for it to finish. |

  # Upstream #23169: a full disk or a database error failed the run while the provider kept
  # working, and every follow-up failed because the old provider turn was still running.
  @mc @priority-high
  Scenario: A run whose events cannot be recorded stops its provider turn
    Given "t1" has a running turn
    When the MC fails to record the turn's events
    Then the run is failed and the provider turn is interrupted together
    And "t1" can take its next message in the same provider conversation

  # Upstream #19646: a run whose failure could not be written stayed running after storage recovered.
  @mc @priority-high
  Scenario: A run failure that could not be recorded is recorded once storage recovers
    Given "t1" has a running turn
    When the MC fails to record the turn's events and then fails to record the run's failure
    And the database recovers
    Then the run is recorded as failed at the time it failed
    And "t1" no longer shows a running turn

  # hal-c2#1370: a crash of the watch that holds the failure took it along, and the run
  # stayed running until the next boot.
  @mc
  Scenario: A run failure that could not be recorded outlives a crash of the watch that holds it
    Given "t1" has a running turn
    When the MC fails to record the turn's events and then fails to record the run's failure
    And the watch that holds the run's failure crashes
    And the database recovers
    Then the run is recorded as failed at the time it failed
    And "t1" no longer shows a running turn

  # hal-c2#1398: a command that started and ended after the store failed was never recorded,
  # and its end, decided against what the store held, crashed the runtime and its session.
  @mc
  Scenario: A run whose events cannot be recorded goes on from what it could not record
    Given "t1" has a running turn
    When the MC fails to record a command the turn starts and ends
    Then the run is failed and the provider turn is interrupted together
    And "t1" can take its next message in the same provider conversation

  # Upstream #23169: a follow-up first stops the provider turn an earlier failed run left running.
  @mc
  Scenario: A follow-up first stops a provider turn an earlier failed run left running
    Given an earlier run of "t1" failed while its provider turn kept running
    When the user sends "t1" another message
    Then the left-over provider turn is interrupted first
    And the new turn runs in the same provider conversation

  # hal-c2#1398: Codex answering the stop was taken for the left-over turn's end, so the
  # follow-up started while Codex kept the old turn running.
  @mc
  Scenario: A follow-up whose stop of a left-over provider turn Codex ignores fails
    Given an earlier run of "t1" failed while its provider turn kept running
    When the user sends "t1" another message and Codex keeps the left-over turn running
    Then the new run fails because the previous turn is still running
    And the left-over provider turn still reads as running

  # hal-c2#1398: Codex ending a turn it kept running past the stop while the store refused
  # the thread's writes left that provider turn reading as running, its run long failed.
  @mc
  Scenario: A left-over provider turn that ends while the MC cannot record it reads as ended once storage recovers
    Given an earlier run of "t1" failed while its provider turn kept running
    When Codex ends the left-over turn while the MC cannot record it
    And the database recovers
    Then the left-over provider turn reads as interrupted

  # hal-c2#1436: a runtime that crashed while the store refused the thread's writes took
  # the left-over turn's end with it, heard or not, and the turn read as running until
  # the next boot, its run long failed.
  @mc
  Scenario: A left-over provider turn whose runtime crashes while the MC cannot record it reads as interrupted once storage recovers
    Given an earlier run of "t1" failed while its provider turn kept running
    When the Codex runtime of "t1" crashes while the MC cannot record it
    And the database recovers
    Then the left-over provider turn reads as interrupted

  @mc
  Scenario: A left-over provider turn's refused end still records once storage recovers after its runtime crashes
    Given an earlier run of "t1" failed while its provider turn kept running
    When Codex ends the left-over turn while the MC cannot record it
    And the Codex runtime of "t1" crashes while the MC cannot record it
    And the database recovers
    Then the left-over provider turn reads as interrupted

  # hal-c2#1398: the follow-up held for that turn's end could not start either, and its
  # runtime stopped with the left-over turn's end still unrecorded.
  @mc
  Scenario: A follow-up held for a left-over turn that ends while the MC cannot record it fails, the turn ended
    Given an earlier run of "t1" failed while its provider turn kept running
    When the user sends "t1" another message and the left-over turn ends while the MC cannot record it
    And the database recovers
    Then the new run fails because it could not be saved
    And the left-over provider turn reads as interrupted

  # hal-c2#1398: while the follow-up waited for the left-over turn to end, what Codex
  # reported of that turn was recorded as the follow-up's, and its approvals asked for it.
  @mc
  Scenario: A follow-up waiting on a left-over provider turn does not take that turn's reports
    Given an earlier run of "t1" failed while its provider turn kept running
    When the user sends "t1" another message and the left-over turn reports before it ends
    Then the left-over provider turn is interrupted first
    And the new run records nothing the left-over turn reported

  # Upstream #22846: the failure path wrote a turn that had already completed or failed as
  # interrupted, and wrote it even when the interrupt itself failed. hal-c2#1398: a Codex
  # goal's turn that completed, its run waiting for Codex's next, read as interrupted.
  @mc @priority-high
  Scenario Outline: A run whose events cannot be recorded keeps how its provider turn ended
    Given the provider turn of "t1" <state>
    When the MC fails to record the turn's events and interrupts the provider turn
    Then the provider turn reads as <outcome>

    Examples:
      | state                                     | outcome                                     |
      | had already completed                     | completed                                   |
      | had already completed toward a Codex goal | completed                                   |
      | had already failed                        | failed                                      |
      | was still running                         | interrupted                                 |
      | could not be interrupted                  | running, so the next message stops it first |

  # hal-c2#1285: a turn that ended inside the user's stop (Muse refusing it, so the MC
  # closed its host) left the failure on the runtime for the thread's next run, which
  # then lost its first event or failed with the old failure.
  @mc
  Scenario: A run whose events cannot be recorded leaves the next run to record as usual
    Given a Muse Code turn is running on a Muse that keeps its turn when the MC stops it
    When the MC fails to record the Muse Code turn's events
    And the user stops the Muse Code turn and Muse refuses
    Then the Muse Code run is failed because it could not be saved
    When the next message to Muse Code fails to open its session
    Then that run fails with Muse Code's own reason
    And the message after it runs and its reply is recorded

  # hal-c2#1398: Muse answering the MC's stop of a turn the store could not record, and
  # then never ending it, left the run running for good.
  @mc
  Scenario: A run whose events cannot be recorded ends when Muse Code does not end its stopped turn
    Given a Muse Code turn is running on a Muse that keeps its turn when the MC stops it
    And Muse Code has half a second to end a turn the MC stopped
    When the MC fails to record the Muse Code turn's events
    And Muse Code does not end the turn the MC stopped
    Then the Muse Code run is failed because it could not be saved
    And the next message to Muse Code runs and its reply is recorded

  # hal-c2#1398: an ACP agent other than Antigravity that never answered the MC's stop of a
  # turn the store could not record had no deadline, and left the run running for good.
  @mc
  Scenario: A run whose events cannot be recorded ends when an ACP agent never answers its stop
    Given a Grok turn is running on a Grok that never answers the MC's stop
    And Grok has half a second to answer a stop
    When the MC fails to record the Grok turn's events
    Then the Grok run is failed because it could not be saved
    And the next message to Grok runs and its reply is recorded

  # Review of hal-c2#1398: the MC stops a Grok that never answers its stop, which ends the
  # background work it kept from earlier turns, but the run's end recorded later left that
  # work running.
  @mc
  Scenario: A run whose events cannot be recorded ends the background work its stopped ACP agent took with it
    Given a Grok turn is running on a Grok that never answers the MC's stop, after a turn that left a command running in the background
    And Grok has half a second to answer a stop
    When the MC fails to record the Grok turn's events
    Then the Grok run is failed because it could not be saved
    And the earlier Grok turn's background command is failed

  # hal-c2#1398: a Pi turn that had shown output and went on after the MC's abort of it,
  # when the store could not record it, had no deadline and left the run running.
  @mc
  Scenario: A run whose events cannot be recorded ends when Pi goes on after its abort
    Given a Pi turn that has shown output is running on a Pi that ignores the MC's abort
    And Pi has half a second to end a turn the MC aborted
    When the MC fails to record the Pi turn's events
    Then the Pi run is failed because it could not be saved
    And the next message to Pi runs and its reply is recorded

  # hal-c2#382: stopping a general ACP turn waited forever when the agent never
  # answered its prompt after session/cancel; only Cursor and Antigravity had a
  # deadline.
  @mc
  Scenario: Stopping an ACP turn the agent never answers ends it anyway
    Given a Grok turn is running on a Grok that never answers the MC's stop
    And Grok has half a second to answer a stop
    When the user interrupts the run
    Then the Grok run is interrupted
    And the next message to Grok runs after the interrupted one

  @mc
  Scenario: A provider session that cannot be opened fails the run
    Given the provider's session cannot be opened while "t1" starts a turn
    Then the run is failed
    And "t1" can take its next message

  # Upstream #19131: a run fails when its provider stream ends without a terminal event
  @mc @priority-high
  Scenario: A provider stream that ends without ending its turn fails the run
    Given "t1" has a running turn with a subagent still running
    When the provider's event stream ends without saying the turn ended
    Then the run and its subagents are failed
    And "t1" can take its next message
    But a stream the MC ends because it is shutting down leaves the run for recovery

  # A delete, or a start that gave up waiting on the provider, ends a run while its
  # provider turn still starts or ends; that end stands.
  @mc
  Scenario: A turn that ends after its thread was deleted stays cancelled
    Given "t1" has a running turn
    When the provider ends the turn while "t1" is deleted
    Then the run of "t1" stays cancelled

  @mc
  Scenario: A turn that starts after its thread was deleted stays cancelled
    When "t1" is deleted while its turn starts
    Then the run of "t1" stays cancelled

  # The conversation the first turn opened may hold its prompt under an id the MC never
  # learnt, so the second does not go into it, and what Codex reports of the first turn is
  # not the thread's (#1363 review).
  @mc
  Scenario: A turn that starts after its start gave up stays failed
    Given the start of a turn in "t1" gave up while a second message waits
    When the provider starts the first turn anyway
    Then the first run of "t1" stays failed and the second runs alone
    And the second run starts a new Codex conversation
    And the first turn's usage leaves the context meter of "t1" alone

  # Whether and how often to retry is each provider plugin's own behaviour; the core
  # only waits for the plugin to give up.
  @mc
  Scenario: A provider plugin's own retries run before the run fails
    Given a provider whose plugin retries opening its session
    And opening the session fails the first time
    When the user sends "Hi" to "t1"
    Then the plugin opens the session again
    And the run fails only once the plugin gives up

  @mc @shared @priority-high
  Scenario: A failed turn keeps the output it had already produced
    Given the provider streamed part of its answer to "t1" and then failed
    When the failure is recorded
    Then the partial answer stays in the failed run
    And the run is marked failed

  @mc
  Scenario: Late updates from an attempt that was replaced are ignored
    Given a turn of "t1" was restarted as a new attempt
    When the first attempt reports a late change to the run or to its provider conversation
    Then the run keeps following the new attempt
    And the provider conversation the new attempt claimed is not changed

  @mc @shared
  Scenario: A provider retry is recorded as a retry
    Given the provider retries a failed request during a turn of "t1"
    When the retry is recorded
    Then the turn's work log shows a provider retry
    And no second user turn is created

  @mc
  Scenario Outline: A provider retry says how it ended
    Given the provider is retrying a failed request during a turn of "t1"
    When <ending>
    Then the retry's entry in the turn's work log reads "<title>"
    And the turn has only that one entry for the failure

    Examples:
      | ending                                       | title                  |
      | the retry succeeds                           | Provider recovered     |
      | the provider gives up                        | Provider error         |
      | the provider gives up on its usage limit     | Usage limit reached    |
      | the user stops the turn while it is retrying | Provider retry stopped |
      | the provider's session dies while it retries | Provider error         |

  # Upstream #26782: a database that could not be written during a turn read as "Provider turn failed."
  @mc @priority-high
  Scenario Outline: A failed turn says what the user can do about it
    When a turn of "t1" fails because <cause>
    Then the run fails with "<message>"

    Examples:
      | cause                                                   | message                                                                                                                  |
      | the provider's session could not be opened              | The provider session could not be opened. Check that the provider is installed and signed in, then retry the turn.       |
      | the provider's conversation could not be resumed        | The provider conversation could not be resumed. Retry the turn; if it keeps failing, check the provider and server logs. |
      | the provider could not start the turn                   | The provider could not start this turn. Retry the turn; if it keeps failing, check the provider setup and server logs.   |
      | the provider's event stream closed mid-turn             | The provider event stream closed unexpectedly. Retry the turn; if it keeps failing, check the provider and server logs.  |
      | the MC cannot write its database while recording it     | The MC could not write its database. Check free disk space and that its data folder is writable, then retry the turn.    |
      | of an internal error the provider did not explain       | Provider turn failed.                                                                                                    |

    # The MC resends or replaces a handoff it cannot confirm (`HalC2.Orchestration.Handoff`)
    # rather than fail the run, so no run fails this way yet.
    @backlog
    Examples:
      | cause                                                   | message                                                                                                                  |
      | the MC cannot tell whether handed-over history arrived  | HAL-C2 could not confirm whether conversation history reached the provider. Retry the turn to recover the session.       |

  # Upstream #37156: a request over the gateway's size limit failed with the gateway's raw HTML page.
  @backlog @mc @shared
  Scenario: A turn whose request is too large for the provider says so and how to go on
    When a turn of "t1" fails because the provider's gateway answers 413 with an HTML page
    Then the thread says its request is too large for the provider and that trying again fails the same way
    And it suggests starting a fresh session with /clear or continuing in a new thread
    And the gateway's HTML is not shown
    And a rate limit that mentions the number 413 keeps its own message

  @mc @priority-high
  Scenario Outline: A failure message never shows credentials
    When the provider fails a turn of "t1" with a message holding <secret>
    Then the failure the thread records shows <shown>

    Examples:
      | secret                                         | shown                                    |
      | a URL with a user name, password and query     | the URL without its credentials or query |
      | a bearer or basic authorization value          | "[REDACTED]" in place of the value       |
      | an API key, token, password or secret          | "[REDACTED]" in place of the value       |
      | a prefixed key, client secret or refresh token | "[REDACTED]" in place of the value       |
      | a URL that cannot be read                      | "[REDACTED_URL]" in place of the URL     |
  # Upstream #23313: values under keys like "client_secret" or "clientSecret" survived, being no bare key word.
  @mc @priority-high
  Scenario Outline: A failure message hides values under compound credential keys
    When the provider fails a turn of "t1" with a message holding <text>
    Then the failure the thread records shows <shown>

    Examples:
      | text                                                 | shown                                          |
      | client_secret=abc refresh_token=def                  | client_secret=[REDACTED] refresh_token=[REDACTED] |
      | {"client_secret":"abc"}                              | {"client_secret":"[REDACTED]"}                 |
      | clientSecret: abc                                    | clientSecret: [REDACTED]                       |
      | max_tokens=4096 input_tokens: 12                     | max_tokens=4096 input_tokens: 12               |


  @mc @priority-low
  Scenario: A very long failure message is cut short
    When the provider fails a turn of "t1" with a message longer than 4,096 characters
    Then the failure the thread records is at most 4,096 characters and ends with "…"

  @mc
  Scenario: A turn cannot start while its provider's sign-in is changing
    Given the user is signing in to or out of the provider of "t1"
    When the user sends "Hi" to "t1"
    Then the run fails with "This provider's sign-in is changing. Try again after it finishes."

  @mc
  Scenario: A sign-in change holds back every instance that shares the login
    Given two instances of a provider share one saved login
    When the user signs out of the first while a turn is starting on the second
    Then the second's turn fails with "This provider's sign-in is changing. Try again after it finishes."

  @mc
  Scenario: Signing out of a provider stops the sessions of that instance
    Given "t1" is idle with a provider session
    When the user signs out of the provider instance of "t1"
    Then the provider process for "t1" stops
    And sessions on other instances keep running

  @mc
  Scenario: A sign-out sent as a message is handled by the MC, not the agent
    Given the provider of "t1" has a sign-out command
    When the user sends that command by itself to "t1"
    Then the provider instance is signed out and the run completes with "Provider signed out"
    And the command is not sent to the agent

  @mc
  Scenario: A sign-out sent as a message signs out the provider the thread last ran on
    Given "t1" last ran on one provider instance and the user has since picked another
    When the user sends the sign-out command by itself to "t1"
    Then the instance "t1" last ran on is signed out

  @mc
  Scenario: A sign-out sent as a message that fails says why
    Given the provider of "t1" cannot be signed out
    When the user sends the sign-out command by itself to "t1"
    Then the run fails with "Provider sign-out failed" and the provider's reason

  # Upstream #39027: an agent or a scheduled task could sign out the account everyone shares.
  @backlog @mc @priority-high
  Scenario Outline: A sign-out command that no person sent signs nobody out
    Given the provider of "t1" has a sign-out command
    When <sender> sends that command by itself to "t1"
    Then the run fails saying only a person who may manage providers can sign out
    And the provider stays signed in

    Examples:
      | sender           |
      | another agent    |
      | a scheduled task |

  # Upstream #39027: with a file attached the words are an ordinary prompt and need no extra permission.
  @backlog @mc @priority-low
  Scenario: A sign-out command sent with an attachment goes to the agent
    Given the provider of "t1" has a sign-out command
    When the user sends that command to "t1" with a file attached
    Then the agent receives it as an ordinary message
    And the provider stays signed in

  @mc
  Scenario: Compacting a thread with no conversation is refused
    Given "t1" has no conversation yet
    When the user sends "/compact" to "t1"
    Then the run fails with "Cannot compact an empty thread" and "Start a conversation before compacting this thread."
    And no provider process is started for it

  # Upstream #24172: a fork's first /compact was refused as an empty thread.
  @mc
  Scenario Outline: A fork's first compact compacts the history it inherited
    Given "t2" is a <kind> fork of "t1" with no turns of its own
    When the user sends "/compact" to "t2"
    Then the provider is asked to compact the history "t2" inherited

    Examples:
      | kind     |
      | native   |
      | portable |

  # Upstream #24172: a fork's first /compact is refused only when its handoff carries no messages.
  @mc
  Scenario: A portable fork whose handoff carries no messages cannot compact
    Given "t2" is a portable fork of "t1" whose handoff carries no messages
    When the user sends "/compact" to "t2"
    Then the run fails with "Cannot compact an empty thread"

  @mc @priority-high
  Scenario: A workspace that is missing or is not a folder fails the turn before the provider starts
    Given the workspace of "t1" is not a worktree and its folder is gone
    When the user sends "Hi" to "t1"
    Then the run fails
    And no provider process is started for it

  @mc
  Scenario: The next queued message starts when a run ends
    Given "t1" has a running turn and a queued message "Next"
    When the provider completes the turn
    Then a run for "Next" starts
    And the remaining queued messages move up one place

  @mc
  Scenario: Interrupting the running turn
    Given "t1" has a running turn
    When the user interrupts the run
    Then the run is interrupted

  @mc
  Scenario: Interrupting a run that already ended leaves the turn running now alone
    Given "t1" has a running turn after a run that ended
    When the user interrupts the run that ended
    Then the command fails with "no running turn"
    And the running turn is still running

  @mc
  Scenario: Interrupting a run the thread does not have changes nothing
    Given "t1" has a running turn and a queued message "Next"
    When the user interrupts a run the thread does not have
    Then the command fails with "no running turn"
    And the running turn is still running
    And the running turn was not asked to stop
    And no queued message is held

  @mc
  Scenario: Interrupting when nothing is running is refused
    When the user interrupts the run of idle thread "t1"
    Then the command fails with "no running turn"

  @mc
  Scenario: Stopping the provider session of an idle thread
    Given "t1" is idle with a provider session
    When the user stops the session of "t1"
    Then the provider session is removed from "t1"
    And the provider process for "t1" stops

  @mc
  Scenario: Stopping the provider session while a turn runs is refused
    Given "t1" has a running turn
    When the user stops the session of "t1"
    Then the command fails with "Interrupt the current turn before stopping the session."

  @mc
  Scenario: Starting again after the session was stopped resumes the provider conversation
    Given the user stopped the session of "t1"
    When the user sends "Hi" to "t1"
    Then a provider session is opened again and resumes the provider thread

  @mc @plugin-codex
  Scenario: Sending feedback about a thread goes to Codex
    Given "t1" has run a Codex turn
    When the user uploads feedback for "t1"
    Then the feedback is sent to Codex

  @mc
  Scenario: Feedback for a thread with no provider session yet is refused
    When the user uploads feedback for a thread with no runs
    Then it fails with "No provider session has run in this thread yet."

  @mc
  Scenario: Feedback for a provider that does not accept it is refused
    Given "t1" has run a Claude turn
    When the user uploads feedback for "t1"
    Then it fails with "Provider 'claudeAgent' does not support feedback uploads."

  @mc @priority-high
  Scenario: An interrupt is recorded as a request and then as its outcome
    Given "t1" has a running turn
    When the user interrupts the run giving the reason "wrong branch"
    Then the run records an item titled "Interrupt requested" saying "wrong branch"
    And once the provider stops, an item titled "Interrupted" saying "Stopped by user"

  # Upstream #24299: every interrupt said "Run interrupted by user", even one an agent asked for.
  @mc
  Scenario Outline: An interrupt's outcome says who stopped the run
    Given "t1" has a running turn
    When <who>
    Then once the provider stops, an item titled "Interrupted" says "<says>"

    Examples:
      | who                                                     | says                                 |
      | the user presses Stop                                   | Stopped by user                      |
      | an agent stops it through HAL-C2's tools                | Stopped by an agent                  |
      | an agent stops it through HAL-C2's tools with "wrong branch" | Stopped by an agent: wrong branch |
      | an agent cancels its delegated task                          | Stopped by an agent                  |
      | the provider ends the run with no stop asked for        | Stopped by the provider              |

  @mc @priority-low
  Scenario: An interrupt without a reason says only that it was requested
    Given "t1" has a running turn
    When the user interrupts the run without a reason
    Then the run records an item titled "Interrupt requested" saying "Interrupt requested"

  @mc
  Scenario: Interrupting a run that has no provider conversation is refused
    Given "t1" has a run that never reached a provider conversation
    When the user interrupts that run
    Then the command fails saying the run is not interruptible

  # A failure the provider itself reports is not this case: there the subagents carry on in their
  # own threads (providers/codex.feature, "A failed Codex turn does not hold the thread for its
  # subagents"). Here the provider process is gone, so nothing can report the subagent again.
  # A store that refused the runtime's own end of the subagent leaves it to the run's end recorded
  # once storage recovers (hal-c2#1398), as does a provider process that exits before then, even
  # after the turn completed.
  @mc
  Scenario Outline: A turn that does not complete ends the provider subagents it left open
    Given "t1" has a running turn with a provider subagent still at work
    When the turn ends because <cause>
    Then the subagent, its item on the turn and the work in its own thread end as <status>
    And nothing of the subagent is left streaming

    Examples:
      | cause                                                                                             | status      |
      | the user interrupts it                                                                            | interrupted |
      | its provider process exits                                                                        | failed      |
      | its thread is deleted                                                                             | cancelled   |
      | the MC cannot record it or its subagent's thread until storage recovers                           | failed      |
      | it completes while the MC cannot record it and its provider process exits before storage recovers | failed      |

  # Upstream #37325: commands and subagents of a provider process that had died stayed Running until the user pressed Stop.
  @backlog @mc @shared @priority-high
  Scenario Outline: Work a provider process was running ends when that process dies
    Given "t1" has <work> in its provider's process
    When the provider's process is killed
    Then that work is shown as ended, not as running
    And "t1" no longer reads as working or waiting
    And work the user stopped before that keeps the outcome Stop gave it

    Examples:
      | work                                                           |
      | a command running in its current turn                          |
      | a provider subagent still at work after its turn has completed |

  # hal-c2#1398: a completed Codex turn leaves its subagents at work in their own threads, and
  # the run's end recorded once storage recovered ended them anyway.
  @mc
  Scenario: A completed turn the MC cannot record leaves its provider subagents at work
    Given "t1" has a running turn with a provider subagent still at work
    When the turn completes while the MC cannot record it, until storage recovers
    Then the run is failed while the subagent, its item on the turn and the work in its own thread run on

  @mc
  Scenario Outline: Only a bare compact command compacts the conversation
    Given "t1" has completed one run
    When the user sends <message> to "t1"
    Then <outcome>

    Examples:
      | message                               | outcome                                         |
      | "/compact"                            | the provider is asked to compact, not to answer |
      | " /COMPACT "                          | the provider is asked to compact, not to answer |
      | "/compact" with "shot.png" attached   | the provider receives it as an ordinary message |

  @mc
  Scenario: Compacting on a provider that cannot compact fails the run
    Given "t1" runs on a provider that offers no context compaction
    When the user sends "/compact" to "t1"
    Then the run fails with "This provider does not support context compaction."
    And "t1" can take its next message

  @mc
  Scenario: A run the MC cannot prepare fails with a short message
    Given the MC hits an internal error while getting the run of "t1" ready
    When the user sends "Hi" to "t1"
    Then the run fails with "Run preparation failed."
    And the internal error text is not shown on the run

  @mc @priority-high
  Scenario: Output of another thread on a shared provider process stays off this run
    Given "t1" and thread "t2" share one provider process and both have a running turn
    When the provider reports output for the turn of "t2"
    Then nothing is recorded on the run of "t1"
    And the output is recorded on the run of "t2"

  # Upstream #15442: Stop recovers a run whose provider is gone
  @mc @priority-high
  Scenario: Stop settles a run whose provider disappeared before it finished
    Given a run is still active because its provider vanished before reporting an end
    When the user stops the thread
    Then the run is settled as stopped with its partial output kept
    And its pending requests are closed and its checkpoint is captured
    And a late result from the provider cannot undo the stop or replace a newer attempt

  # Upstream #28520: a run whose provider turn had already completed stayed running through Stop and
  # Force stop, and every later message stayed queued until the server restarted.
  @mc @shared @priority-high
  Scenario Outline: Stopping a run whose provider turn already finished ends it
    Given "t1" has a run still running whose provider turn already completed
    When the user chooses "<stop>"
    Then the run ends as interrupted
    And the next message to "t1" starts a run

    Examples:
      | stop       |
      | Stop       |

    Examples:
      | stop       |
      | Force stop |

  # Upstream #31021: an OpenCode 1 server that never answered the Stop was retried for good instead of offering Force stop.
  # Upstream #27252: under kernel memory throttling every provider froze for hours; Stop waited on
  # the provider with no time limit and queued every later action of the thread behind it.
  @mc @shared @priority-high
  Scenario: A Stop the agent does not answer within 15 seconds says so and offers Force stop
    Given "t1" has a running turn whose provider does not answer
    When the user presses Stop
    Then the thread says "Stopping" until the turn really ends
    And after 15 seconds it says "Agent not responding to Stop" and offers "Force stop"
    And the turn is not marked stopped while the agent may still be running
    And later actions on "t1" are not held behind the Stop

  # Upstream #27252
  @mc @shared @priority-high
  Scenario: Force stop ends the turn and kills the thread's own agent
    Given the user was offered "Force stop" for "t1"
    When the user chooses "Force stop"
    Then the agent of "t1" and its processes are killed, even while the kernel throttles them
    And the turn ends saying "Force stopped by user"
    And the next message to "t1" starts a fresh provider session

  # Upstream #27252: a provider plugin's own runtime is the thread's agent too, and the
  # programs it started go with it, whether or not they name the thread.
  @mc @priority-high
  Scenario: Force stop kills a provider plugin's own runtime and the programs it started
    Given a provider plugin runs the turn of "t1" in a runtime of its own that ignores Stop
    When the user force stops "t1"
    Then the plugin's runtime for "t1" and every program it started are killed, even while the kernel throttles them
    And the turn ends saying "Force stopped by user"

  # Upstream #27252: Codex and OpenCode serve every thread of an instance from one process there.
  # The MC runs one per thread, so the process threads share is a provider plugin's own.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui
  Scenario Outline: Force stop leaves a shared provider process running while other threads work in it
    Given "t1" and <others> share one provider process
    When the user force stops "t1"
    Then the turn of "t1" ends
    And <outcome>

    Examples:
      | others                       | outcome                                                                          |
      | two threads that are working | the process keeps running and the user is told it still serves 2 working threads |
      | only idle threads            | the process is released and the idle threads reopen it on their next turn        |

  # Upstream #27252: killing processes stays a user decision.
  @mc
  # Deleting a project with force=true also ends its threads' processes, as part of
  # deleting them; that is the delete's own decision, not a force stop.
  Scenario: HAL-C2's tools offer agents no force stop
    When an agent looks for a way to force stop a thread through HAL-C2's tools
    Then none is offered

  # Upstream #15571: an interrupted provider start cleans up its session
  @mc @priority-high
  Scenario: Stopping during a slow provider start leaves no session behind
    Given a provider session is still starting
    When the user stops the thread before the start completes
    Then the half-started provider session is cleaned up

  # Upstream #33152: a provider that announced a retry and then went silent left the turn, its
  # run and any delegated task running for good.
  @mc @priority-high
  Scenario: A turn stuck retrying fails once the provider has been silent too long
    Given the provider announced a retry in 30 seconds for the running turn of "t1"
    When the provider sends nothing more for 15 minutes and 30 seconds
    Then the turn of "t1" fails
    And a parent waiting on "t1" as a delegated task hears that it failed

  # Upstream #33152: Claude and Pi stream long replies without other events, so a retry counts as
  # recovered as soon as the reply starts.
  @mc @plugin-claude @plugin-pi
  Scenario: A retry counts as recovered once the reply starts
    Given Claude announced a retry for the running turn
    When Claude starts streaming its reply
    Then the retry shows as recovered
    And a long reply is not cut off as silence

  # Upstream #33269: /compact on a provider that cannot compact failed with the generic "could not
  # start this turn", so the user retried in vain.
  @mc
  Scenario: Compacting on a provider that cannot compact says why
    Given a thread on a provider with no compaction of its own
    When the user sends "/compact"
    Then the turn fails saying the provider cannot compact a conversation
    And it does not suggest retrying
  # Upstream #34912: a Stop that arrived while a turn was starting could finish before the
  # provider opened its turn, leaving the newly started turn running orphaned on the provider.
  @mc @priority-high
  Scenario: Stopping a thread interrupts a provider turn that opens while the stop is in flight
    Given a thread's run is starting and the user triggers Stop before the provider confirms the turn
    When the provider opens the turn right as or after the stop is recorded
    Then the MC immediately interrupts that provider turn so it does not keep running orphaned

  # Upstream #35013: if reading recovery state threw a transient storage error while resuming a run,
  # the recovery fiber died and left the thread stuck in "starting" forever.
  @mc @priority-high
  Scenario: A run whose recovery state cannot be read retries and then settles as failed
    Given a thread has a run left in "starting" state when recovery runs
    When reading its recovery state fails transiently
    Then recovery retries and resumes the run if a retry succeeds
    And if retries are exhausted, the run settles as failed with an error item instead of staying "starting"

  # Upstream #31038: Force stop no longer tears down a queued follow-up that started during cleanup.
  @mc @priority-high
  Scenario: Force stop spares a follow-up that has already started
    Given the user chooses Force stop on a turn with another message queued
    When the follow-up starts on the same session before cleanup finishes
    Then the follow-up keeps running on that session

  # Upstream #36526: resume stopped provider threads natively.
  @mc @shared @priority-high
  Scenario: Resume explains when the provider cannot continue natively
    Given a stopped thread has no unsent request and its provider lacks native resume
    When the user chooses Resume
    Then the user sees why resume is unavailable and no message is added

  # Upstream #36526: resume stopped provider threads natively.
  @mc @shared @priority-high
  Scenario: Resume uses the original unsent request
    Given a provider never accepted the request before the user stopped the turn
    When the user chooses Resume
    Then the composer retains the original request and the provider receives it

  # Upstream #36635: a locked database no longer leaves a thread stuck in "starting".
  @mc @shared @priority-high
  Scenario: A temporary database lock cannot strand a turn in startup
    Given a database lock prevented recording the outcome of a failed turn start
    When the lock clears
    Then the MC can retry or report failure and the thread leaves "starting"

  # Upstream #31640: preserve run start time when steering restarts a turn.
  @mc @shared @priority-high
  Scenario: A steer that restarts a turn keeps the run clock
    Given a run started five minutes ago
    When a steer starts a replacement attempt
    Then every client counts those five minutes in the run's elapsed time

  # Upstream #32349: the next turn no longer waits for the previous turn's git status refresh.
  @mc @priority-high
  Scenario: The next turn can start during the previous Git status refresh
    Given a turn has finished its checkpoint and the Git status refresh is still pending
    When a follow-up is ready to run
    Then the follow-up starts without waiting for the refresh

  # Upstream #34639: turn recovery covers interrupted and cancelled runs' abandoned turns.
  @mc @priority-high
  Scenario Outline: A follow-up recovers abandoned turns on superseded attempts
    Given a run that was <state> left a provider turn running on an earlier attempt
    When the user sends a follow-up on that thread
    Then the MC stops the abandoned turn before starting the follow-up

    Examples:
      | state |
      | interrupted |
      | cancelled |
      | rolled back |

  # Upstream #14424: a failed turn start no longer leaves the thread stuck starting.
  @mc @shared @priority-high
  Scenario: Exhausting turn start retries releases the thread once storage recovers
    Given the MC exhausted its attempts to start a turn while storage was unavailable
    When storage recovers
    Then the thread shows "Turn failed to start" once
    And the next queued message can run

  # Upstream #35948: stopping a turn polled until the provider went idle and could finish before
  # the attempt settled, letting an abort overwrite a concurrent failure such as a usage limit.
  @mc
  Scenario: Stopping a turn waits for the attempt to settle without overwriting a concurrent failure
    Given a thread has a running turn that hits a usage-limit failure as the user clicks Stop
    When the stop request finishes
    Then the MC waits for both the provider turn and the run attempt to settle
    And the recorded outcome keeps the usage-limit failure instead of overwriting it as cancelled

  # Upstream #23650: when an invalid provider event failed schema decoding, logging the error
  # triggered a second schema validation failure that obscured the original cause.
  @mc
  Scenario: An invalid provider event reports its event type and original validation cause cleanly
    Given a provider emits an event that fails schema validation
    When the MC handles that invalid provider event
    Then it reports the event type and original validation error without raising a secondary schema failure

  # Upstream #29208: turns stuck retrying a failing provider could stay running forever, blocking
  # unattended threads, scheduled tasks and delegated children.
  @mc @priority-high
  Scenario: A turn stuck in provider retries for 10 minutes fails instead of running forever
    Given a running turn enters a provider retry loop that never recovers
    When the turn stays stuck in provider retries for 10 minutes
    Then the MC fails the turn so unattended threads, scheduled tasks and delegated children do not hang indefinitely
