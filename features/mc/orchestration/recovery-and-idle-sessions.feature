# Sources:
#   https://github.com/pingdotgg/t3code/pull/39734
#   https://github.com/pingdotgg/t3code/pull/32413
#   https://github.com/pingdotgg/t3code/pull/37266
#   https://github.com/pingdotgg/t3code/pull/38582
#   https://github.com/pingdotgg/t3code/pull/25603
#   https://github.com/pingdotgg/t3code/pull/27222
#   https://github.com/pingdotgg/t3code/pull/27836
#   https://github.com/pingdotgg/t3code/pull/20306
#   https://github.com/pingdotgg/t3code/pull/22846
#   https://github.com/pingdotgg/t3code/pull/12513
#   https://github.com/pingdotgg/t3code/pull/19291
#   https://github.com/pingdotgg/t3code/pull/18461
#   https://github.com/pingdotgg/t3code/pull/16917 (covered: an idle Codex thread's session is released; background work keeps it)
#   https://github.com/pingdotgg/t3code/pull/19750
#   https://github.com/pingdotgg/t3code/pull/17715
#   https://github.com/pingdotgg/t3code/pull/17223
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/hal-c2/hal-c2/issues/3305
#   https://github.com/hal-c2/hal-c2/issues/3888
#   https://github.com/hal-c2/hal-c2/issues/4225 (a turn left starting as its start was lost)
#   packages/contracts/src/orchestrationV2.ts (run.updated, run-attempt.updated, provider-turn.updated,
#     node.updated, turn-item.updated, message.updated, runtime-request.updated,
#     provider-thread.updated, provider-session.updated, queue.resume)
#   packages/contracts/src/settings.ts (continueThreadsAfterServerUpdate)
#   apps/server-ex/lib/hal_c2/orchestration/recovery.ex
#   apps/server-ex/lib/hal_c2/orchestration/idle_sessions.ex
#   apps/server-ex/lib/hal_c2/subprocess/orphans.ex
#   https://github.com/hal-c2/hal-c2/issues/254 (provider CLIs left running by an MC that died)
#   https://github.com/hal-c2/hal-c2/issues/451 (tracking set up late, reaping first)
#   https://github.com/hal-c2/hal-c2/issues/380 (commands a provider that already exited left in its group)
#   https://github.com/hal-c2/hal-c2/issues/387 (commands in a session of their own outlive that kill)
#   https://github.com/hal-c2/hal-c2/issues/411 (a pid reused between the check and the kill)
#   apps/server-ex/lib/hal_c2/claude/thread_runtime.ex (background subagents and commands, also between turns)
#   https://github.com/hal-c2/hal-c2/issues/474 (a stop naming an earlier run ended what a later run left)
#   apps/server/src/orchestration-v2/Adapters/ClaudeAdapterV2.ts (task_started, task_notification, pendingBackgroundTasks)
#   apps/server-ex/lib/hal_c2/codex/thread_runtime.ex (commands left running in background terminals)
#   apps/server/src/orchestration-v2/Adapters/CodexAdapterV2.ts (settledTurns, terminalizeRunningCommandItems,
#     thread/backgroundTerminals/terminate, background command continuation)
#   apps/server/src/orchestration-v2/testkit/fixtures/turn_interrupt_mid_tool/codex_transcript.ndjson
#   apps/server-ex/lib/hal_c2/orchestration/limit_recovery.ex
#   apps/server-ex/config/runtime.exs (HAL_C2_MC_NO_AUTO_ACTIONS)
#   apps/server-ex/lib/hal_c2/orchestration/turn_watch.ex
#   apps/server/src/orchestration-v2/ (startup recovery, idle session reaper)
#   apps/server/src/orchestration-v2/ProviderRuntimeRecoveryService.ts (shutdown reconciliation, runs
#     waiting on a checkpoint)
#   apps/server/src/orchestration-v2/ProviderContinuationService.ts (wake messages, retries, dropped wakes)
#   apps/server/src/orchestration-v2/ProviderSessionManager.ts (close time limit, sessions shared by threads)
#   apps/server/src/orchestration-v2/UsageLimitRecoveryWorker.ts (limit recovery at the reset time)
#   apps/server/src/orchestration-v2/RestartContinuation.ts (which cut-off turns are continued, once)
#   packages/contracts/src/orchestrationV2.ts (OrchestrationV2LimitRecovery)
#   docs/user/ (continuing threads after an update)
#   https://github.com/pingdotgg/t3code/pull/15323
#   https://github.com/pingdotgg/t3code/pull/15604
#   https://github.com/pingdotgg/t3code/pull/19229
#   https://github.com/pingdotgg/t3code/pull/28646
#   https://github.com/pingdotgg/t3code/pull/29647
#   https://github.com/pingdotgg/t3code/pull/30560
#   https://github.com/pingdotgg/t3code/pull/27192
#   https://github.com/pingdotgg/t3code/pull/29036
Feature: Recovering from restarts and releasing idle sessions
  Provider processes that cannot go on through a restart (reattach-after-restart.feature)
  are killed at the next boot, before any thread goes on. At boot the engine ends
  every turn that was cut off, so no thread is stuck running, and can ask cut-off
  threads to continue. While the MC runs, a turn whose runtime crashes ends as failed, and
  stopping a turn nothing drives any more ends it. The MC also stops provider
  processes that sat idle.

  Background:
    Given an MC with a project "demo"

  # Upstream #28646: a cancelled answer, reasoning or plan cut by a restart stayed marked as streaming.
  @mc
  Scenario: A turn cut off by a restart is interrupted at boot
    Given thread "t1" had a running turn with a streaming answer and a running command
    When the MC restarts
    Then the run, its attempt, its provider turn and its nodes are interrupted
    And the running command item is interrupted
    And the answer stops streaming
    And the provider thread of "t1" is idle

  @mc
  Scenario: A provider process an MC that died left running is killed at its next boot
    Given a provider process with a command in the background was running when the MC died
    When the MC restarts
    Then the provider process and its background command have been killed

  # hal-c2/hal-c2#451: a program is refused while it could not be found again, and a
  # moment's failure ends with the moment. What the boot could not reap goes first.
  @mc
  Scenario: Programs refused because tracking could not be set up at boot run once it can be
    Given a provider process with a command in the background was running when the MC died
    And the MC restarted unable to make the directory of its program records
    Then a program start is refused
    When the directory of program records can be made again
    And a program starts
    Then the provider process and its background command have been killed

  # hal-c2/hal-c2#387: a command that started a session or group of its own has left
  # the provider's process group, so the boot goes by the mark it still carries.
  @mc
  Scenario: A command a dead MC's provider ran in a session of its own is killed at the next boot
    Given a provider process with a command in a session of its own was running when the MC died
    When the MC restarts
    Then the provider process and its background command have been killed

  # hal-c2/hal-c2#380: with no leader to check the group against, the boot goes by
  # the mark in the commands' environment, which macOS gives it no way to read.
  @mc
  Scenario: A command left in the group of a provider that already exited is killed at the next boot
    Given a provider process had exited leaving a command in its group when the MC died
    When the MC restarts
    Then the provider process and its background command have been killed

  @mc
  Scenario: A native subagent thread left running by a restart is settled
    Given a native provider subagent thread of "t1" was running when the MC stopped
    When the MC restarts
    Then the subagent thread is settled or interrupted
    And it is not left running

  # Upstream #19229: a question the agent asked was gone after a restart, and the thread only
  # said how long it had worked. Here it covers a program the MC could not reattach.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A question whose program a restart ended is still asked
    Given the agent of "t1" asked the user a question
    And its program was not reattached when the MC restarted
    Then the question of "t1" is still waiting for the user
    And "t1" is still shown as waiting for input

  # Upstream #19229: the answer goes back as a user message, each question followed by its
  # answer, in a new run that resumes the same conversation.
  @mc @priority-high
  Scenario: Answering a question whose program a restart ended starts a run with the answer
    Given the agent of "t1" asked "Which colour?" and its program was ended by a restart
    When the user answers "Blue"
    Then a new run of "t1" starts in the same provider conversation
    And the agent receives a message giving "Which colour?" with the answer "Blue"

  @mc
  Scenario: Work cut off by a restart says the restart ended it
    Given thread "t1" had a running turn with a running command
    When the MC restarts
    Then the command says it was cancelled because the server restarted before the provider work completed

  @mc
  Scenario: A clean shutdown ends running turns before the MC stops
    Given thread "t1" has a running turn with a running command
    When the MC shuts down cleanly
    Then the run and the command are ended before the MC stops
    And the command says it was cancelled because the server shut down before the provider work completed

  @mc
  Scenario: A turn that had finished but not yet captured its checkpoint is not cut off
    Given the provider turn of "t1" had ended and its checkpoint was still to be captured when the MC stopped
    When the MC restarts
    Then the run is not ended as cut off
    And it completes once its checkpoint is captured

  @mc
  Scenario: Recovery happens before clients are served
    Given thread "t1" had a running turn
    When the MC restarts and a client connects
    Then the client never sees "t1" as running

  # A sidebar row is written a moment after the change it shows, so a crash or a power cut in
  # that moment leaves the row behind. A thread is then not passed over for what its row said.
  @mc
  Scenario: A turn that started just before the MC was killed is ended at the next boot
    Given thread "t1" started a turn and the MC was killed while its sidebar row still showed it idle
    When the MC restarts and a client connects
    Then the turn of "t1" is ended as interrupted
    And the client never sees "t1" as running

  @mc
  Scenario: The sidebar shows the last changes made before the MC was killed
    Given thread "t1" was renamed to "Release notes" and the MC was killed while its sidebar row still had the old title
    When the MC restarts and a client connects
    Then the first sidebar row the client gets for "t1" is titled "Release notes"

  @mc
  Scenario: Only threads that showed an active run are opened at boot
    Given thread "t1" was idle and thread "t2" was running when the MC stopped
    When the MC restarts
    Then only "t2" is settled

  @mc
  Scenario: A settled thread continues when a restart ended its background work
    Given project "demo" continues threads after a server update
    And thread "t1" finished its turn and left a command running in the background
    When the MC restarts
    Then "t1" receives one continuation turn
    And the continuation names the background command the restart ended

  # Upstream #29647: a long label cut inside an emoji left half of it, and Codex dropped the whole
  # continuation it could not read.
  @mc @priority-high
  Scenario: A long background command label is shortened without splitting an emoji
    Given project "demo" continues threads after a server update
    And thread "t1" left running a background command whose long label has an emoji where it is shortened
    When the MC restarts
    Then the continuation names the command by a shortened label that ends on a whole character
    And Codex receives the continuation

  # Review of hal-c2#2412: a command that fits is named as it was run, lines and all, so
  # the agent can start a multi-line script again as it was.
  @mc
  Scenario: A background command that fits is named as it was run
    Given project "demo" continues threads after a server update
    And thread "t1" left running a short background command over several lines
    When the MC restarts
    Then the continuation names the command exactly as it was run

  # Upstream #19291: a run that ended to wait on a monitor or subagent never woke after an update,
  # and its delegating parent took the interim message as the result.
  @mc @priority-high
  Scenario Outline: A run that ended to wait on work the restart stopped is continued
    Given project "demo" continues threads after a server update
    And thread "t1" ended its turn to wait on <work>
    When the MC restarts
    Then "t1" receives one continuation turn
    And the continuation names <work> the restart ended

    Examples:
      | work                  |
      | a monitor             |
      | a subagent            |
      | a background task     |

  # Upstream #19291. A continuation keeps the task working until it ends (see "A restart does not
  # report a delegated child's interrupted result as final"); with none, the
  # interim message is not the task's result. Upstream #27468: a monitor holds the task only
  # when the child marked it as work it waits on (hal_c2_background_wait), so the monitor
  # here is one the child marked.
  @mc @priority-high
  Scenario Outline: A task whose child waited on work the restart stopped is not completed by it
    Given the project does not continue threads after an update
    And thread "parent" has a running turn on "codex" in worktree "/work/p"
    And a task delegated to "t1" ended its turn to wait on <work>
    When the MC restarts
    Then the task delegated to "t1" ends "interrupted", not "completed"

    Examples:
      | work                  |
      | a monitor             |
      | a subagent            |
      | a background task     |

  @mc
  Scenario: A shutdown releases every provider session at once
    Given ten threads have provider sessions open
    When the MC shuts down cleanly
    Then the sessions are released side by side, not one after another
    And none is left running for the next MC to resume beside it

  # Upstream #12513: helpers that ignored SIGTERM hung shutdown and survived the backend;
  # they are now killed a second after the stop request.
  @mc
  Scenario: A helper process that ignores the stop request does not outlive the MC
    Given a provider's helper process ignores the request to stop
    When the MC shuts down
    Then the helper is killed a second after it was asked to stop
    And the MC finishes shutting down

  # hal-c2/hal-c2#3305: the stop signalled the program's group by its id after the program
  # was reaped, when the id could lead another program's group by then. Nothing can make
  # the kernel hand a pid out again, so the other group is one started after the program.
  @mc
  Scenario: Stopping a program never signals a process group another program took
    Given a program the MC ran has stopped
    And another program now leads a process group with the id the stopped one's had
    When the MC ends what the stopped program left in its group
    Then the other program is still running

  # The boot kills what a dead MC's records name before it takes requests
  # (`HalC2.Subprocess.Orphans`); a process no MC recorded is not its to stop.
  @mc @priority-high
  Scenario: Agents a killed MC left running are stopped before new ones start
    Given an MC was killed while its agents were still running
    When a new MC on the same files launches its first agent
    Then the agents the killed MC left are stopped first
    And terminals the user started are left alone

  @mc
  Scenario: A cut-off thread continues after the restart when the project allows it
    Given project "demo" continues threads after a server update
    And thread "t1" was mid-turn on a provider conversation that can resume
    When the MC restarts
    Then "t1" receives "Continue where you left off." from the server on the same model
    And it starts immediately

  # Upstream #27836: a command the cut turn started could still be running after the restart,
  # and the agent, told only to continue, ran a deploy or push a second time.
  @mc @priority-high
  Scenario: A thread continued after a restart is told to check before repeating what it did
    Given project "demo" continues threads after a server update
    And thread "t1" was running a deploy when the MC restarted
    When "t1" is continued after the restart
    Then the message starts with "Continue where you left off."
    And it tells the agent its last turn was cut short and a command it started may have finished or still be running
    And it tells the agent to confirm an action did not take effect before repeating it, and to say so when it cannot tell

  @mc
  Scenario Outline: A cut-off thread is not continued
    Given project "demo" continues threads after a server update
    And thread "t1" was mid-turn when the MC stopped
    And <reason>
    When the MC restarts
    Then no continuation message is sent to "t1"

    Examples:
      | reason                                                  |
      | the project does not continue threads after an update   |
      | "t1" is archived                                        |
      | "t1" is deleted                                         |
      | a newer message was sent to "t1" after that run         |
      | the run was waiting on the user rather than running     |
      | the provider conversation has no native thread to resume |

  @mc
  Scenario: A thread switched to another provider since its cut-off turn is not continued
    Given project "demo" continues threads after a server update
    And thread "t1" was mid-turn on "codex" when the MC stopped
    And "t1" is now set to run on "claudeAgent"
    When the MC restarts
    Then no continuation message is sent to "t1"

  @mc
  Scenario: A continuation cut off by a second restart before its agent started is sent on
    Given project "demo" continues threads after a server update
    And the continuation turn of "t1" had not reached its provider when the MC stopped again
    When the MC restarts
    Then "t1" is continued from that turn

  @mc
  Scenario: A cut-off turn is continued only once
    Given project "demo" continues threads after a server update
    And thread "t1" was mid-turn on a provider conversation that can resume
    When the MC restarts and its recovery runs twice for "t1"
    Then "t1" receives one "Continue where you left off." message

  # Upstream #18461: a turn that crashed the server was otherwise resumed after every restart.
  @mc
  Scenario: A thread is continued at most three times in a row without the user
    Given project "demo" continues threads after a server update
    And "t1" has been continued after 3 restarts in a row without a message from the user
    And thread "t1" was mid-turn on a provider conversation that can resume
    When the MC restarts
    Then no continuation message is sent to "t1"
    And "t1" waits for the user's next message
    When the user sends "Try again" to "t1"
    Then "t1" may be continued after a later restart again

  # A cut-off run is ended at the next boot: its time down is not time it worked.
  @mc
  Scenario: A crash loop is stopped however long the MC stayed down between restarts
    Given project "demo" continues threads after a server update
    And "t1" has been continued after 3 restarts in a row, each a minute's work before the MC was down ten minutes
    And thread "t1" was mid-turn on a provider conversation that can resume
    When the MC restarts
    Then no continuation message is sent to "t1"
    And "t1" waits for the user's next message

  # Upstream #20306: the restart guard counts only continuations requested within five minutes
  # of the interrupted run finishing; rapid loops still stop at three.
  @mc
  Scenario: Continuations far apart do not use up the restart limit
    Given project "demo" continues threads after a server update
    And "t1" has been continued after 3 restarts, each after more than five minutes of work
    And thread "t1" was mid-turn on a provider conversation that can resume
    When the MC restarts
    Then "t1" receives "Continue where you left off." from the server

  # Upstream #18461.
  @mc
  Scenario Outline: A cut-off thread that should not be answered for is not continued
    Given project "demo" continues threads after a server update
    And thread "t1" was mid-turn when the MC stopped
    And <reason>
    When the MC restarts
    Then no continuation message is sent to "t1"

    Examples:
      | reason                                                         |
      | the restart closed an approval "t1" was waiting on             |
      | the restart closed a question "t1" was asking the user         |
      | the restart closed a request for a secret from "t1"            |
      | the provider's turn had already ended                          |
      | "t1" is settled                                                |
      | "t1" is snoozed until tomorrow                                 |

  @mc
  Scenario: A continuation is checked again when it is delivered
    Given project "demo" continues threads after a server update
    And the continuation of "t1" was recorded but not yet delivered
    When "t1" is archived before it is delivered
    Then no continuation message is sent to "t1"

  # Upstream #27222: a continuation whose resumed session timed out before its prompt reached the
  # provider failed for good, and the delegated task it belonged to settled on that failure.
  @mc @priority-high
  Scenario: A continuation that fails before its agent took the prompt is tried again
    Given project "demo" continues threads after a server update
    And the continuation of "t1" failed before its provider accepted the prompt
    When a minute passes, and if that fails too another three minutes
    Then "t1" is continued again, at most twice
    And a delegated task "t1" works on stays open until the last try's outcome

  # Upstream #27222
  @mc
  Scenario Outline: A failed continuation is not tried again when trying again cannot help
    Given project "demo" continues threads after a server update
    And the continuation of "t1" failed before its provider accepted the prompt, because <reason>
    Then "t1" is not continued again
    And the failure shows in "t1"

    Examples:
      | reason                                         |
      | the provider's usage limit was reached         |
      | the provider refused it for lack of permission |
      | the provider found the request invalid         |
      | the user stopped "t1" while it waited to retry |

  # Upstream #27222: a parent's Stop just before an update was cut off before reaching its
  # delegated children, and recovery continued them anyway.
  @mc @priority-high
  Scenario: A delegated child is not continued after its parent was stopped
    Given project "demo" continues threads after a server update
    And thread "child" was mid-turn on a task that thread "parent" delegated
    And the user stopped "parent" just before the MC stopped
    When the MC restarts
    Then no continuation message is sent to "child"
    And the task is settled as cancelled

  # The runtime is the MC's process driving the provider; its provider process
  # goes down with it.
  @mc
  Scenario Outline: A turn whose runtime crashes ends as failed
    Given thread "t1" exists in "demo"
    And "t1" has a running turn on "<provider>" and a queued message "Next"
    When the runtime running the turn of "t1" crashes
    Then the run of "t1" fails saying the session ended unexpectedly
    And a run for "Next" starts

    Examples:
      | provider    |
      | codex       |
      | claudeAgent |
      | opencode    |

  # That part is the effects worker. The providers and their turns run apart from it.
  @mc
  Scenario: A turn fails when the part of the MC that was starting it crashes
    Given a provider is working on a turn of "t2"
    And thread "t1" exists in "demo"
    And a turn of "t1" is starting, with a queued message "Next"
    When the part of the MC that starts turns crashes and is started again
    Then the turn of "t1" fails, saying to send the message again
    And a run for "Next" starts
    And the provider is still working on the turn of "t2"

  # Nothing is left to interrupt, so the stop ends the run itself. The stop holds the
  # queue behind it, as any Stop does (queue-and-steering.feature).
  @mc
  Scenario: Stopping a turn whose runtime is gone ends it
    Given thread "t1" exists in "demo"
    And "t1" has a running turn on "codex" and a queued message "Next"
    And the runtime running the turn of "t1" stops without ending it
    When the user stops "t1"
    Then the run of "t1" is interrupted
    And "Next" is held

  @mc
  Scenario: Idle provider sessions are released after 30 minutes
    Given thread "t1" has a live provider process and no activity for 30 minutes
    When the MC checks for idle sessions
    Then the provider process of "t1" stops
    And its provider session is stopped

  @mc
  Scenario: A session with background tasks is kept for up to 4 hours
    Given thread "t1" has background tasks running and no activity for 1 hour
    When the MC checks for idle sessions
    Then the provider process of "t1" keeps running
    And it is released once 4 hours pass without activity

  @mc
  Scenario: A Claude background subagent keeps its session past the idle timeout
    Given thread "t1" left a Claude subagent and a command running in the background
    And "t1" has had no activity for 30 minutes
    When the MC checks for idle sessions
    Then the provider process of "t1" keeps running
    And "t1" lists the subagent and the command as background work

  @mc
  Scenario: A Claude session is released once its background work is done
    Given thread "t1" left a Claude subagent and a command running in the background
    When Claude reports the subagent completed with "3 files" and the command stopped
    And "t1" has had no activity for 30 minutes
    And the MC checks for idle sessions
    Then the provider process of "t1" stops
    And the subagent of "t1" is completed with "3 files"
    And "t1" lists no background work

  # Claude reports a subagent a stop ended as cancelled (Upstream #19464); a rewind cuts
  # its work off.
  @mc
  Scenario Outline: Stopping or rewinding a Claude thread ends its background work
    Given thread "t1" left a Claude subagent and a command running in the background
    When the user <action>
    Then the subagent of "t1" is <subagent> and its command interrupted
    And "t1" lists no background work

    Examples:
      | action                        | subagent    |
      | stops "t1"                    | cancelled   |
      | rewinds "t1" to its first run | interrupted |

  @mc
  Scenario Outline: A Claude subagent the MC first hears of between turns keeps its session
    Given thread "t1" finished a Claude turn
    When Claude <starts> between turns
    And "t1" has had no activity for 30 minutes
    And the MC checks for idle sessions
    Then the provider process of "t1" keeps running
    And "t1" lists the subagent "Check the tests" as background work
    When Claude reports that subagent completed
    Then "t1" lists no background work

    Examples:
      | starts                                    |
      | launches a subagent in the background     |
      | reports progress on a subagent it resumed |

  # Upstream's cap counts from the workflow's last report, not from the turn's end.
  @mc @plugin-claude
  Scenario: A Claude workflow that keeps reporting progress outlives the background cap
    Given thread "t1" left a Claude workflow running in the background
    And the workflow reports progress at least once every hour
    When four hours have passed since the turn ended
    And the MC checks for idle sessions
    Then the provider process of "t1" keeps running
    And "t1" lists the workflow as background work

  @mc @plugin-claude
  Scenario: A Claude workflow silent for the whole background cap is stopped
    Given thread "t1" left a Claude workflow running in the background
    And the workflow has reported nothing for four hours
    When the MC checks for idle sessions
    Then the provider process of "t1" stops

  @mc
  Scenario: Stopping a thread settles its native subagents' own threads
    Given thread "t1" has a provider-native subagent running with its own thread
    When the user stops "t1"
    Then the subagent reads as stopped, not running, and its timer stops
    And the subagent's thread no longer shows a working turn

  @mc
  Scenario: A restart settles a native subagent the stop left running
    Given thread "t1" was stopped while its native subagent's record still read as running
    When the MC restarts
    Then the subagent and its thread read as stopped

  # Upstream #22846: ending a native subagent's turn left the provider turn under it running.
  # The MC records no provider turn under a native subagent: what it runs reads from the
  # subagent, its tool calls and its own thread (#1187).
  @mc
  Scenario Outline: Ending a native subagent's turn ends what it runs
    Given thread "t1" has a provider-native subagent running with its own thread
    When <event>
    Then the subagent, its tool calls and its own thread no longer read as running

    Examples:
      | event                                   |
      | the user stops only the subagent        |
      | the user interrupts "t1"                |
      | the MC restarts after it stopped        |

  @mc @plugin-codex
  Scenario: A Codex background command keeps its session past the idle timeout
    Given thread "t1" left a Codex command running in the background
    And "t1" has had no activity for 30 minutes
    When the MC checks for idle sessions
    Then the provider process of "t1" keeps running
    And "t1" lists the command "npm run dev" as background work

  @mc @plugin-codex
  Scenario: A Codex session is released once its background command ends
    Given thread "t1" left a Codex command running in the background
    When Codex reports the command exited with "bye"
    And "t1" has had no activity for 30 minutes
    And the MC checks for idle sessions
    Then the provider process of "t1" stops
    And the command of "t1" is completed with "bye"
    And "t1" lists no background work

  @mc @plugin-codex
  Scenario Outline: Stopping or rewinding a Codex thread stops its background command
    Given thread "t1" left a Codex command running in the background
    When the user <action>
    Then the command of "t1" is interrupted
    And Codex is asked to terminate the command's terminal
    And "t1" lists no background work

    Examples:
      | action                        |
      | stops "t1"                    |
      | rewinds "t1" to its first run |

  # A restart reads the run it stops before that run ends; by the time the stop
  # arrives a later run may have left work running that is not the restart's to end.
  @mc
  Scenario: A stop naming an earlier run leaves the Claude work a later run left
    Given thread "t1" left a Claude subagent and a command running in the background
    When a client stops run 1 of "t1"
    Then the stop is refused
    And "t1" lists the subagent and the command as background work
    When a client stops run 2 of "t1"
    Then the subagent of "t1" is cancelled and its command interrupted

  @mc @plugin-codex
  Scenario: A stop naming an earlier run leaves the Codex command a later run left
    Given thread "t1" left a Codex command running in the background
    When a client stops run 1 of "t1"
    Then the stop is refused
    And "t1" lists the command "npm run dev" as background work
    When a client stops run 2 of "t1"
    Then the command of "t1" is interrupted

  # The client's stop names the thread's latest run, wherever it ran.
  @mc @plugin-codex
  Scenario: A stop naming a later run on Claude ends the Codex command an earlier run left
    Given thread "t1" left a Codex command running in the background
    And "t1" ran its latest turn on Claude
    When a client stops run 3 of "t1"
    Then the command of "t1" is interrupted
    And Codex is asked to terminate the command's terminal

  # Stopping a running turn ends only that turn, as it does on one provider. The next
  # stop comes between turns and ends the work an earlier run left.
  @mc @plugin-codex
  Scenario: A stop of a Claude turn leaves the Codex command an earlier run left
    Given thread "t1" left a Codex command running in the background
    And "t1" is running its latest turn on Claude
    When a client stops run 3 of "t1"
    Then run 3 of "t1" is interrupted
    And "t1" lists the command "npm run dev" as background work
    When a client stops run 3 of "t1"
    Then the command of "t1" is interrupted

  # Codex leaves a unified exec process running when it interrupts a turn.
  @mc @plugin-codex
  Scenario: Stopping a Codex turn stops the command it started in a terminal
    Given thread "t1" has a Codex turn running a command in a terminal
    When the user stops "t1"
    Then the command of "t1" is interrupted
    And Codex is asked to terminate the command's terminal

  @mc @plugin-codex
  Scenario: A Codex background command fails when Codex exits
    Given thread "t1" left a Codex command running in the background
    When the Codex process of "t1" exits
    Then the command of "t1" is failed
    And "t1" lists no background work

  # Upstream offers Codex a continuation turn saying the command finished.
  @mc @plugin-codex
  Scenario: A finished Codex background command wakes the thread
    Given thread "t1" left a Codex command running in the background
    When Codex reports the command exited with "bye"
    Then "t1" runs a turn telling Codex the background command finished

  @mc @plugin-codex
  Scenario Outline: A Codex background command's wake says how the command ended
    Given thread "t1" left the Codex command "npm run dev" running in the background
    When Codex reports the command ended <ending>
    Then the wake of "t1" is marked <outcome> and reads "<summary>"
    And its turn tells Codex "<told>"

    Examples:
      | ending               | outcome   | summary                               | told                                               |
      | with exit code 0     | completed | Background command finished           | Background command completed (exit 0): npm run dev |
      | with exit code 2     | failed    | Background command exited with code 2 | Background command completed (exit 2): npm run dev |
      | without an exit code | unknown   | Background command finished           | Background command completed: npm run dev          |

  @mc @plugin-codex
  Scenario: A Codex background command's wake carries the end of its output
    Given thread "t1" left a Codex command running in the background
    When the command ends after writing 5,000 characters of output
    Then Codex is told the command ended, followed by "Output tail:" and the last 1,000 characters
    And a command line longer than 200 characters is cut there and ends with "..."

  @mc @plugin-codex
  Scenario: A Codex background command wakes the thread once
    Given thread "t1" left a Codex command running in the background
    When Codex reports the command ended twice
    Then "t1" runs one turn for it

  @mc @plugin-codex
  Scenario Outline: A Codex command that ends without having been left running wakes nothing
    Given thread "t1" has a Codex command <situation>
    When the command ends
    Then no turn starts in "t1" for it

    Examples:
      | situation                               |
      | still running inside its own turn       |
      | left running by a turn the user stopped |
      | left running by a turn that failed      |
      | left running by a subagent              |

  @mc @plugin-codex
  Scenario: A Codex background command that will not end fails the stop
    Given thread "t1" left a Codex command running in the background
    When the user stops "t1" and Codex still lists the command's terminal after being asked to end it
    Then the stop fails saying the background terminal remained active after termination

  @mc
  Scenario: A wake for finished background work waits behind the running turn
    Given thread "t1" has a running turn and work left running in the background
    When the provider reports the background work finished
    Then "t1" gets one message from the agent reading "Background task completed."
    And it runs after the running turn

  @mc
  Scenario: A wake that cannot be delivered is tried again
    Given thread "t1" left work running in the background
    When the work finishes and the wake cannot be delivered at first
    Then the MC tries again, waiting 100 milliseconds at first and never more than 5 seconds between tries
    And "t1" is woken once

  @mc
  Scenario Outline: A wake for a thread the user put away is dropped
    Given thread "t1" left work running in the background and was then <state>
    When the work finishes
    Then no turn starts in "t1"

    Examples:
      | state    |
      | archived |
      | deleted  |

  @mc
  Scenario: Background work a stopped MC left running is ended at boot
    Given thread "t1" had a Claude subagent and a command running in the background when the MC stopped
    When the MC restarts and a client connects
    Then the subagent and the command of "t1" are interrupted
    And "t1" lists no background work

  @mc
  Scenario Outline: A session that is still in use is never released
    Given thread "t1" has a live provider process and no activity for 2 hours
    And "t1" <state>
    When the MC checks for idle sessions
    Then the provider process of "t1" keeps running

    Examples:
      | state                            |
      | has an active run                |
      | waits on an approval or question |

  @mc
  Scenario: A provider process whose thread was deleted is released
    Given a provider process is live for a thread that was deleted
    When the MC checks for idle sessions
    Then that provider process stops

  @mc
  Scenario: A provider process that will not close is still released
    Given the provider process of "t1" does not exit when it is asked to
    When the session of "t1" is released
    Then the session is recorded as stopped after at most 30 seconds
    And "t1" can take its next message

  # Dropped: each thread has a provider session of its own, and a provider's native subagents are
  # entities of their parent thread, so no session serves several threads (#904).
  @dropped @mc
  Scenario: A session serving several threads stays until the last one leaves
    Given one provider session serves thread "t1" and a subagent thread of "t1"
    When the subagent thread leaves the session while its turn is running
    Then only the subagent thread's turn is interrupted
    And the provider process keeps running for "t1"

  # Dropped: each thread has a provider session of its own, and a provider's native subagents are
  # entities of their parent thread, so no session serves several threads (#904).
  @dropped @mc
  Scenario: A provider that serves one thread per session refuses a second thread
    Given a provider whose sessions serve one thread each has a session for "t1"
    When another thread is attached to that session
    Then it fails saying the provider does not support attaching multiple app threads to one session

  @mc
  Scenario: The idle check runs every five minutes
    Given thread "t1" became idle 30 minutes ago
    When five minutes pass
    Then the provider process of "t1" has been released

  @mc
  Scenario: A released session starts again on the next message
    Given the idle session of "t1" was released
    When the user sends "Back" to "t1"
    Then the provider starts again and resumes its conversation

  # The check found the thread idle and the message reached the provider process first;
  # a provider process that took the turn instead keeps it.
  @mc
  Scenario: A message sent as its idle session is released still runs
    Given thread "t1" has a live provider process and no activity for 30 minutes
    When the MC releases the session of "t1" as the user sends "Back" to "t1"
    Then the provider starts again and resumes its conversation

  # The user-facing flow, cancelling and dropping a resume are in threads/limited-threads.feature.
  @mc
  Scenario: A thread stopped by a usage limit is resumed at the reset time
    Given the latest run of "t1" failed on a usage limit that resets at 14:00
    And "t1" records a limit recovery with auto-resume for that run and reset
    When 14:00 passes
    Then the engine continues "t1" once, without a new message from the user

  # A scratch MC on a copy of real data, started on copied data, names real checkouts.
  @mc
  Scenario: An MC without automatic actions resumes nothing at the reset time
    Given the MC runs without automatic actions
    And the latest run of "t1" failed on a usage limit that resets at 14:00
    And "t1" records a limit recovery with auto-resume for that run and reset
    When 14:00 passes
    Then nothing is sent to "t1"

  # Upstream #15323: a child the restart interrupted reported that as its result before its
  # continuation ran.
  @mc @priority-high
  Scenario: A restart does not report a delegated child's interrupted result as final
    Given project "demo" continues threads after a server update
    And thread "parent" has a running turn on "codex" in worktree "/work/p"
    And the agent in "parent" delegates a task
    And the continuation a restart asks of the subagent waits to be sent
    When the MC restarts
    Then the task is "running" however often it is checked while the continuation waits
    When the continuation is sent
    Then the task, its node and its turn item end "completed"

  # Upstream #30560: a restart between saving a message and starting its run left the message
  # sent and its run held, and resuming the queue marked the thread done.
  @mc @priority-high
  Scenario: A message whose run never started before a restart waits in the queue
    Given the user sent "Next" in "t1" and the MC stopped before its provider started the run
    When the MC restarts
    Then "Next" waits in the held queue as not yet sent, in the order it was sent
    When the user resumes the queue of "t1"
    Then the run for "Next" starts and the agent answers it

  # Upstream #32413: a run was marked running before its provider took the prompt, so a restart in
  # between cancelled it and the prompt was lost.
  @mc @backlog @priority-high
  Scenario Outline: A prompt nobody is watching that its provider never took is sent again after a restart
    Given "continue threads after restarts" is on
    And <prompt> was sent to "t1" and the MC stopped before the provider took it
    When the MC restarts
    Then the same run of "t1" sends the prompt once and goes on
    And whoever is waiting on it is not told it was cancelled

    Examples:
      | prompt                         |
      | a delegated task               |
      | a message from another agent   |
      | a scheduled task's prompt      |

  # Upstream #32413: the same guards as continuing a cut off turn hold back the resend.
  @mc @backlog
  Scenario Outline: A prompt its provider never took is not sent again when <reason>
    Given "continue threads after restarts" is on
    And a delegated task was sent to "t1" and the MC stopped before the provider took it
    And <reason>
    When the MC restarts
    Then the prompt is not sent again

    Examples:
      | reason                                                  |
      | the user stopped "t1"                                   |
      | "t1" is snoozed                                         |
      | "t1" is archived                                        |
      | it was already sent again three times without being taken |

  # Upstream #15323: a restart continued a run the user had stopped and started the queue held behind it.
  @mc @priority-high
  Scenario: A restart keeps queued work waiting and work the user stopped stopped
    Given project "demo" continues threads after a server update
    And the user had asked to stop the running turn of "t1", with a message queued behind it
    When the MC restarts
    Then no continuation is asked of "t1"
    And the message queued on "t1" is held for the user

  @mc
  Scenario: A turn the user had asked to stop is not continued after a restart
    Given project "demo" continues threads after a server update
    And the user had asked to stop the running turn of "t1"
    When the MC restarts
    Then no continuation is asked of "t1"

  # Upstream #15604: a thread whose session the idle release had stopped is not woken for
  # the stale background records it left; the next turn the user starts hears what ended.
  @mc @priority-high
  Scenario: A settled thread stays asleep after a restart
    Given project "demo" continues threads after a server update
    And a completed thread has leftover background tool or subagent records
    When the MC restarts
    Then the thread is not woken
    And its background cleanup note reaches the provider once, on the next manual turn

  # Releasing the session ends the work its dead process left listed (#3504), so the note
  # is kept then: the next turn hears it whether or not the MC restarts first.
  @mc
  Scenario: A turn after a dead session was released hears what background work ended
    Given a completed thread has leftover background tool or subagent records
    Then its background cleanup note reaches the provider once, on the next manual turn

  # Upstream #19750: work a subagent started belongs to that subagent, so losing it leaves
  # the parent waiting on the subagent. The note names the subagent to resume.
  @mc @plugin-claude
  Scenario: A restart that cut a Claude subagent's background command wakes the thread
    Given "continue threads after restarts" is on
    And a background Claude subagent of "t1" started a background command and ended its turn
    And "t1" ended its turn waiting on the subagent
    When the MC restarts and the command could not be kept
    Then "t1" is continued with a note naming the subagent by its id
    And the note says the work will not report back on its own and should be resumed and awaited

  # Upstream #37266: the note asked the agent to resume the subagent but not how, and most agents redid its work.
  @backlog @mc @plugin-claude
  Scenario: A restart note tells Claude how to resume a subagent it lost
    Given "continue threads after restarts" is on
    And a turn of "t1" was waiting on the Claude subagent "a44c0ed8" when the MC restarted
    When "t1" is continued after the restart
    Then the note says to resume "a44c0ed8" by sending it a message with Claude's SendMessage tool
    And a subagent of another provider, or one with no known id, is named without that advice

  @mc @plugin-codex
  Scenario: A turn cut by a restart is told which native subagents it was waiting on
    Given "continue threads after restarts" is on
    And a running Codex turn of "t1" was waiting on a native subagent
    When the MC restarts and the turn could not be kept
    Then the continuation of "t1" names the subagent by its own thread id
    And says it will not report back on its own

  @mc
  Scenario: A wake that never started does not hide the run that lost the work
    Given "continue threads after restarts" is on
    And a wake of "t1" was still starting when the MC stopped, after a settled run whose background work was lost
    When the MC restarts
    Then "t1" is continued from the settled run that lost the work

  # Upstream #27192: a run cancelled by a restart or shutdown looked like one the user or the
  # provider stopped.
  @mc @priority-high
  Scenario Outline: A run cut off by the MC <stopping> says so in the thread
    Given "t1" has a running turn
    And a message is queued behind it
    When the MC <stopping>
    Then the cancelled run of "t1" shows "<notice>" once
    And a queued run that never started shows no notice

    Examples:
      | stopping           | notice           |
      | restarts           | Server restarted |
      | shuts down cleanly | Server shut down |

  # Upstream #39734: the call's own record of running ended too, not only its row in the timeline.
  # Upstream #38582: a Pi thread stayed Waiting on the worktree handoff that had moved it.
  # Upstream #29036: a tool call cut off when a session was released left the thread stuck showing "Waiting on background task" across later turns.
  @mc
  Scenario: A tool call cut off by releasing a session does not leave the thread stuck waiting
    Given a thread has an in-flight tool call when its provider session is released, such as during a worktree handoff
    When the thread continues with a subsequent turn
    Then the cut-off tool call is closed out cleanly
    And the thread does not stay stuck showing "Waiting on background task"

  # Upstream #25603: the automatic crash-recovery guard forgot older crashes after five minutes,
  # allowing an unfinished turn to crash and restart the server indefinitely.
  @mc @priority-high
  Scenario: The crash recovery budget is preserved cumulatively across server restarts
    Given an unfinished turn has repeatedly caused server process losses across restarts even more than five minutes apart
    When the cumulative process-loss count reaches the recovery limit on the fourth recovery attempt
    Then automatic recovery is declined instead of restarting the turn indefinitely, while planned shutdowns do not spend the budget
