# Sources:
#   https://github.com/pingdotgg/t3code/pull/39297
#   https://github.com/pingdotgg/t3code/pull/39247
#   https://github.com/pingdotgg/t3code/pull/39413
#   https://github.com/pingdotgg/t3code/pull/37901
#   https://github.com/pingdotgg/t3code/pull/38638
#   https://github.com/pingdotgg/t3code/pull/37738
#   https://github.com/pingdotgg/t3code/pull/39528
#   https://github.com/pingdotgg/t3code/pull/32414
#   https://github.com/pingdotgg/t3code/pull/38112
#   https://github.com/pingdotgg/t3code/pull/39455
#   https://github.com/pingdotgg/t3code/pull/38869
#   https://github.com/pingdotgg/t3code/pull/37332
#   https://github.com/pingdotgg/t3code/pull/37214
#   https://github.com/pingdotgg/t3code/pull/37942
#   https://github.com/pingdotgg/t3code/pull/38436
#   https://github.com/pingdotgg/t3code/pull/37793
#   https://github.com/pingdotgg/t3code/pull/24475
#   https://github.com/pingdotgg/t3code/pull/36411
#   https://github.com/pingdotgg/t3code/pull/34924
#   https://github.com/pingdotgg/t3code/pull/32307
#   https://github.com/pingdotgg/t3code/pull/32331
#   https://github.com/pingdotgg/t3code/pull/34958
#   https://github.com/pingdotgg/t3code/pull/31905
#   https://github.com/pingdotgg/t3code/pull/15622
#   https://github.com/pingdotgg/t3code/pull/30334
#   https://github.com/pingdotgg/t3code/pull/32573
#   https://github.com/pingdotgg/t3code/pull/33426
#   https://github.com/pingdotgg/t3code/pull/33420
#   https://github.com/pingdotgg/t3code/pull/25680
#   https://github.com/pingdotgg/t3code/pull/26776
#   https://github.com/pingdotgg/t3code/pull/23456
#   https://github.com/pingdotgg/t3code/pull/29909
#   https://github.com/pingdotgg/t3code/pull/22579
#   https://github.com/pingdotgg/t3code/pull/30390
#   https://github.com/pingdotgg/t3code/pull/22117
#   https://github.com/pingdotgg/t3code/pull/20037
#   https://github.com/pingdotgg/t3code/pull/16595
#   https://github.com/pingdotgg/t3code/pull/20025
#   https://github.com/pingdotgg/t3code/pull/19801
#   https://github.com/pingdotgg/t3code/pull/19759
#   https://github.com/pingdotgg/t3code/pull/15331
#   https://github.com/pingdotgg/t3code/pull/21487
#   https://github.com/pingdotgg/t3code/pull/20310
#   https://github.com/pingdotgg/t3code/pull/19058
#   https://github.com/pingdotgg/t3code/pull/19019
#   https://github.com/pingdotgg/t3code/pull/20213
#   https://github.com/pingdotgg/t3code/pull/19538
#   https://github.com/pingdotgg/t3code/pull/19521
#   https://github.com/pingdotgg/t3code/pull/18459
#   https://github.com/pingdotgg/t3code/pull/14416
#   https://github.com/pingdotgg/t3code/pull/17028
#   https://github.com/pingdotgg/t3code/pull/19102 (covered: a task's own worktree, cut from the caller's local commits)
#   https://github.com/pingdotgg/t3code/pull/17696
#   https://github.com/pingdotgg/t3code/pull/18065
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/23886
#   https://github.com/pingdotgg/t3code/pull/24782
#   https://github.com/pingdotgg/t3code/pull/24887
#   https://github.com/pingdotgg/t3code/pull/23542
#   packages/contracts/src/orchestrationV2.ts (subagent.updated, delegated_task.request,
#     delegated_task.wake-policy, delegated_task.completion-delivery.acknowledge,
#     delegated_task.completion-delivery.dispose, notification.delivery.accept, node.updated,
#     turn-item.updated)
#   packages/contracts/src/orchestratorMcp.ts (delegate_task, task_status, task_cancel, error codes)
#   apps/server-ex/lib/hal_c2/orchestration/delegation.ex
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex (abandon: a crashed caller's run)
#   apps/server-ex/lib/hal_c2/orchestration/recovery.ex (a lost completion settles at boot)
#   apps/server-ex/lib/hal_c2/mcp/tools.ex (delegate_task, task_status, task_cancel)
#   apps/server/src/orchestration-v2/ (delegated task reactor and completion delivery)
#   apps/server/src/orchestration-v2/Orchestrator.ts (wake policy, completion cohorts, at most two
#     wakes per turn, dropped in hal-c2/hal-c2#892), Notification.ts, NotificationMailbox.ts,
#     SubagentProjection.ts (notification summaries, result fallbacks, work states, subagent
#     thread titles)
#   apps/server/src/mcp/ (orchestrator toolkit)
#   https://github.com/pingdotgg/t3code/pull/15115
#   https://github.com/pingdotgg/t3code/pull/25359
#   https://github.com/pingdotgg/t3code/pull/25672
#   https://github.com/pingdotgg/t3code/pull/25666
#   https://github.com/pingdotgg/t3code/pull/25675
#   https://github.com/pingdotgg/t3code/pull/22581
#   https://github.com/pingdotgg/t3code/pull/22653
#   https://github.com/pingdotgg/t3code/pull/22709
#   https://github.com/pingdotgg/t3code/pull/28133
#   https://github.com/pingdotgg/t3code/pull/26682
#   https://github.com/pingdotgg/t3code/pull/25662
#   https://github.com/pingdotgg/t3code/pull/28204
#   https://github.com/pingdotgg/t3code/pull/29842
#   https://github.com/pingdotgg/t3code/pull/27468
#   https://github.com/pingdotgg/t3code/pull/29906
#   https://github.com/pingdotgg/t3code/pull/27753
#   https://github.com/pingdotgg/t3code/pull/33469
#   https://github.com/pingdotgg/t3code/pull/32815
#   https://github.com/pingdotgg/t3code/pull/33446
#   https://github.com/pingdotgg/t3code/pull/32504
#   https://github.com/pingdotgg/t3code/pull/21676
#   https://github.com/pingdotgg/t3code/pull/27387
#   https://github.com/pingdotgg/t3code/pull/34568
#   https://github.com/pingdotgg/t3code/pull/34790
#   https://github.com/pingdotgg/t3code/pull/34877
#   https://github.com/pingdotgg/t3code/pull/34915
#   https://github.com/pingdotgg/t3code/pull/35032
#   https://github.com/pingdotgg/t3code/pull/29773
#   https://github.com/pingdotgg/t3code/pull/36473
#   https://github.com/pingdotgg/t3code/pull/36529
#   https://github.com/pingdotgg/t3code/pull/36525
Feature: Delegating tasks to subagents
  A running agent can hand a task to a subagent. The engine starts a child thread
  marked as a subagent of the caller, records the task in the caller's timeline,
  and brings the child's answer back when it finishes.

  Background:
    Given an MC with a project "demo"
    And thread "parent" has a running turn on "codex" in worktree "/work/p"

  @mc
  Scenario: Delegating a task starts a subagent thread
    When the agent in "parent" delegates "Write the migration\nUse the new schema"
    Then a new thread marked as a subagent of "parent" exists
    And it was created by an agent through MCP
    And its first message ends with the task prompt
    And its title is "Write the migration"

  @mc
  Scenario: The subagent is told whom it works for and that its last message is the report
    When the agent in "parent" delegates a task
    Then the subagent's first message names "parent" as the thread that delegated it
    And it says the final message is the report to that thread
    And it says to finish its own work, including its own workers, before the last turn

  @mc
  Scenario: Task titles are cut to 80 characters
    When the agent in "parent" delegates a task whose first line is 120 characters long
    Then the subagent thread's title is the first 80 characters

  @mc
  Scenario: The subagent works where the caller works
    When the agent in "parent" delegates a task
    Then the subagent thread works in worktree "/work/p"

  @mc
  Scenario: A task that asks to inherit works where the caller works
    When the agent in "parent" delegates a task with workspace "{'type':'inherit'}"
    Then the subagent thread works in worktree "/work/p"

  @mc
  Scenario: A task can ask for its own new worktree, cut from the caller's local commits
    Given "parent" has a commit that is not on any other branch
    When the agent in "parent" delegates a task with workspace "{'type':'worktree'}"
    Then the subagent thread works in a new worktree other than "/work/p"
    And that worktree has the caller's commit
    And the task's status reports that worktreePath and branch
    And the task in "parent" says the subagent works there
    And the subagent's first turn starts in it, after it was prepared

  @mc
  Scenario: A task's new worktree can name its branch and base
    When the agent in "parent" delegates a task with workspace "{'type':'worktree','baseRef':'main','branch':'task/a'}"
    Then the subagent thread works in a new worktree on branch "task/a"
    # startFromOrigin defaults to false; true fetches and starts from origin's copy of baseRef

  @mc
  Scenario: A caller that needs approval can ask for the root checkout it already works in
    Given the task's caller "parent" works in the project root
    And the task's caller "parent" is approval-required
    When the agent in "parent" delegates a task with workspace "{'type':'root'}"
    Then the subagent thread works in the project root

  @mc
  Scenario: A task can use another worktree of the project
    Given the project has another worktree "/work/other" on branch "other"
    When the agent in "parent" delegates a task with workspace "{'type':'existing_worktree','worktreePath':'/work/other'}"
    Then the subagent thread works in worktree "/work/other" on branch "other"

  # hal-c2/hal-c2#896: a second subagent sent into a worktree the first still worked in
  # undid its changes there.
  @mc
  Scenario: A worktree another task of the caller still works in is refused
    Given the project has another worktree "/work/other" on branch "other"
    And the agent in "parent" delegated a task with workspace "{'type':'existing_worktree','worktreePath':'/work/other'}"
    When the agent in "parent" delegates a task with workspace "{'type':'existing_worktree','worktreePath':'/work/other'}"
    Then the tool fails with code "worktree_in_use"
    And "parent" has only the first task

  @mc
  Scenario: A worktree is free again once the task that worked in it has ended
    Given the project has another worktree "/work/other" on branch "other"
    And the agent in "parent" delegated a task with workspace "{'type':'existing_worktree','worktreePath':'/work/other'}"
    And the subagent completes
    When the agent in "parent" delegates a task with workspace "{'type':'existing_worktree','worktreePath':'/work/other'}"
    Then the subagent thread works in worktree "/work/other" on branch "other"

  @mc
  Scenario Outline: A workspace that cannot be honoured refuses the task before it starts
    Given the task asks for the workspace "<workspace>"
    When the agent in "parent" delegates a task
    Then the tool fails with code "workspace_invalid"
    And "parent" has no subagent task
    And the project has no worktree besides "/work/p"

    Examples:
      | workspace                                                |
      | {'type':'existing_worktree','worktreePath':'/nowhere'}   |
      | {'type':'existing_worktree','worktreePath':'relative'}   |
      | {'type':'worktree','branch':'main'}                      |
      | {'type':'worktree','baseRef':'no-such-ref'}              |

  @mc
  Scenario: A caller that needs approval cannot ask for another workspace
    Given the task asks for the workspace "{'type':'worktree'}"
    And the task's caller "parent" is approval-required
    When the agent in "parent" delegates a task
    Then the tool fails with code "workspace_escalation_denied"
    And "parent" has no subagent task

  # Upstream #20213: worktree delegation from a checkout outside the project is refused
  @mc
  Scenario: A new worktree is refused for a caller working outside the project's repository
    Given a caller thread whose checkout is not part of its project's repository
    When it delegates a task in a new worktree
    Then the delegation is refused with advice to share the caller's workspace
    And no task is created

  @mc
  Scenario: A worktree that cannot be prepared ends the task, not the caller's checkout
    Given adding the next worktree fails
    When the agent in "parent" delegates a task with workspace "{'type':'worktree'}"
    Then the task ends "failed" with the result "Workspace preparation failed"
    And the subagent never ran
    And retrying the subagent's setup is refused

  # hal-c2/hal-c2#4372: the follow-up only said it was queued, and nothing would start it.
  @mc
  Scenario: A follow-up to a subagent whose worktree failed says so, and its caller can retry
    Given adding the next worktree fails
    And the agent in "parent" delegated a task with workspace "{'type':'worktree'}"
    And the task ends "failed" with the result "Workspace preparation failed"
    When "parent" sends the subagent "Carry on" in the same child thread
    Then the answer and the follow-up's status say the worktree is missing and what to do
    When adding a worktree works again and the agent resumes the subagent's queue
    Then the subagent works on "Carry on" in a worktree of its own

  @mc
  Scenario: Cancelling a worktree's preparation ends the task
    Given the next worktree is held while it is prepared
    And the agent in "parent" delegated a task with workspace "{'type':'worktree'}"
    When the worktree setup is cancelled
    Then the task ends "cancelled" with the result "Workspace preparation was cancelled"
    And the subagent never ran

  # hal-c2/hal-c2#708: a task still making its worktree read as working, so its caller
  # could not tell a slow setup from an agent at work.
  @mc
  Scenario: A task whose worktree is still being prepared says so
    Given the next worktree is held while it is prepared
    And the agent in "parent" delegated a task with workspace "{'type':'worktree'}"
    When the agent asks for the task's status
    Then it says the subagent's workspace is being prepared, at which stage and since when
    When the worktree is ready
    Then the task's status says its subagent is working

  @mc
  Scenario: The subagent uses the caller's model unless the task names another
    When the agent in "parent" delegates a task without naming a provider
    Then the subagent runs on "codex" with the caller's model

  @mc
  Scenario: A task can name another provider, which uses its default model
    When the agent in "parent" delegates a task to "claudeAgent" without a model
    Then the subagent runs on "claudeAgent" with that provider's default model

  @mc
  Scenario: The caller's timeline records the task
    When the agent in "parent" delegates a task
    Then "parent" has a subagent task owned by the app with a node and a turn item
    And the task id starts with "node:subagent:"

  @mc
  Scenario Outline: Delegation is refused when it cannot be honoured
    Given <situation>
    When the agent in "parent" delegates a task
    Then the tool fails with code "<code>"

    Examples:
      | situation                                                         | code                               |
      | "parent" has no active run on the calling provider                | parent_not_active                  |
      | the task names a provider this MC does not have                   | provider_unavailable               |
      | the task asks for full access while "parent" is approval-required | runtime_mode_escalation_denied     |
      | the task asks for default mode while "parent" is in plan mode     | interaction_mode_escalation_denied |

  # The turn's mode counts, not the thread's: the user may have gone on in another
  # while it works (hal-c2#4315).
  @mc
  Scenario: A turn that plans delegates no building once the user has switched its thread to build
    Given the running turn of "parent" was sent in "plan" mode, and the user has switched it to "default" since
    When the agent in "parent" delegates a task in "default" mode
    Then the tool fails with code "interaction_mode_escalation_denied"

  @mc
  Scenario: A turn that builds may delegate building after the user has switched its thread to plan
    Given the running turn of "parent" was sent in "default" mode, and the user has switched it to "plan" since
    When the agent in "parent" delegates a task in "default" mode
    Then the subagent works in "default" mode

  @mc
  Scenario: A task asking for an access mode its provider lacks is refused with the modes it has
    Given "parent" is in full access
    When the agent in "parent" delegates a task to Muse Code asking for auto-accept edits
    Then the tool fails and lists the access modes Muse Code offers

  @mc
  Scenario: A task that inherits an access mode its provider lacks gets the broadest one it has
    Given "parent" is in auto-accept edits
    When the agent in "parent" delegates a task to Muse Code without naming an access mode
    Then the subagent runs in the broadest mode Muse Code offers that does not exceed "parent"'s

  # Upstream #26682: thread launch, and delegation to a linked environment that launches through
  # it, stored a mode the provider lacked, and the thread ran supervised.
  @mc @priority-high
  Scenario Outline: A thread launched with an access mode its provider lacks steps down too
    Given "parent" is in auto
    When <how> on Pi without naming an access mode
    Then the new thread runs in auto-accept edits, the broadest mode Pi offers that does not exceed auto
    And asking for auto by name is refused with the modes Pi offers

    Examples:
      | how                                                    |
      | the agent in "parent" launches a thread                |

    # The MC does not delegate to another MC's environment yet.
    @backlog
    Examples:
      | how                                                    |
      | the agent in "parent" delegates a task to another MC   |

  # `hal_c2_thread_launch` runs the same check as `create_threads`.
  @mc
  Scenario: A project thread launched with an access mode its provider lacks steps down
    Given "parent" is in full access
    When the agent in "parent" launches a project thread on a provider that offers no full access without naming an access mode
    Then the project thread runs in auto-accept edits, the broadest mode that provider offers

  @mc
  Scenario: A project launch asking for an access mode its provider lacks is refused
    Given "parent" is in full access
    When the agent in "parent" launches a project thread on Muse Code asking for auto-accept edits
    Then the launch fails listing the access modes Muse Code offers and starts no thread

  @mc
  Scenario: The orchestrator's capabilities list each provider's access modes
    When an agent asks for the orchestrator's capabilities
    Then each provider lists the access modes it offers

  # Upstream #29842: capabilities offered providers turned off for the caller's project, which
  # delegate_task then refused.
  @mc
  Scenario: The orchestrator's capabilities mark a provider turned off for the caller's project
    Given "opencode" is turned off for the project of "parent" and on in another project
    When the agent in "parent" asks for the orchestrator's capabilities
    Then "opencode" is listed as unable to run a child task, saying it is off for this project

  # Upstream #14416: agents asked for a read-only reviewer picked a supervised mode, and the
  # child sat on its first approval with nobody to answer it.
  @mc
  Scenario: The delegation tool says a supervised access mode pauses the subagent
    When an agent reads the description of delegate_task
    Then it says to leave the access mode inherited unless the user asks for a supervised subagent
    And that a supervised subagent waits for a person on each action that needs approval
    And that a narrower mode is not a read-only switch, so a limit belongs in the task itself

  # A Claude subagent shares its thread's MCP credential; Claude names the tool call
  # behind each MCP call, which tells the subagent's calls from Claude's own.
  @mc
  Scenario: A Claude subagent cannot delegate a task
    Given thread "lead" on "claudeAgent" has a subagent running
    When the subagent in "lead" delegates a task
    Then the tool fails with code "capability_denied"
    And the refusal says a native subagent can't own HAL-C2 workers and to start such work with delegate_task
    And "lead" has no delegated task

  @mc
  Scenario: Claude still delegates while its subagent runs
    Given thread "lead" on "claudeAgent" has a subagent running
    When Claude in "lead" delegates a task itself
    Then "lead" has a delegated task

  # Upstream #38869: a background subagent may delegate after its parent's turn ended.
  # Dropped: a provider's own subagent cannot own HAL-C2 workers here, whether or not its parent's
  # turn is running ("A Claude subagent cannot delegate a task"); the agent it works for delegates
  # instead.
  @dropped @mc
  Scenario: A background subagent delegates a task after its parent's turn ended
    Given the turn of "lead" ended while a native subagent it started is still running
    When that subagent delegates a task
    Then the task starts and shows among the agents of "lead"

  @mc
  Scenario Outline: A delegation without a task prompt is refused, not started empty
    When the agent in "parent" delegates with <task>
    Then the tool fails with code "invalid_task"
    And "parent" has no subagent task

    Examples:
      | task                |
      | a title and no task |
      | a blank task        |

  # Upstream #38436: some agents send the whole target as JSON text, and the task failed though an object worked.
  @backlog @mc
  Scenario: A task whose target is sent as JSON text is delegated like one sent as an object
    When the agent in "parent" delegates with the target '{"providerInstanceId":"codex","model":"gpt-6.2-sol"}' sent as text
    Then the subagent runs on the model "gpt-6.2-sol" of "codex"
    But a target that is text of any other kind, a list or an object with a wrong field is refused before a subagent starts
    And the tool still describes its target to agents as an object

  @mc
  Scenario: Waiting for a task returns its result when it finishes
    When the agent in "parent" delegates a task and waits
    And the subagent completes with "Migration written"
    Then the wait returns status completed with summary "Migration written"

  @mc
  Scenario: A wait that times out leaves the task running
    When the agent in "parent" delegates a task and waits 1 second
    And the subagent is still working after 1 second
    Then the wait returns the task as working and says the wait timed out

  # Upstream #34924: running delegates leave the agent free to continue independent work.
  @mc @priority-high
  Scenario: Running delegates leave the agent free to continue independent work
    Given an agent has other work after starting an asynchronous delegate
    When the agent receives a still-running task result
    Then the guidance says to continue that work without waiting or polling and end the turn when done

  # Upstream #24782: a running task's result tells the agent its completion wakes it, so it ends its turn.
  # Upstream #24887: the hint says not to wait on the task or poll it.
  @mc @priority-high
  Scenario Outline: A task result that is still running tells the agent to end its turn
    Given the agent in "parent" delegated a task that is <state>
    When the agent in "parent" <checks> the task
    Then the result <hint> that the completion wakes "parent", so it should end its turn and not poll

    Examples:
      | state                                    | checks                     | hint         |
      | still running                            | asks for the status of     | says         |
      | still running                            | waits 1 second on          | says         |
      | still running                            | waits on "parent"'s run of | says         |
      | finished                                 | asks for the status of     | does not say |
      | blocked on a question for the user       | asks for the status of     | does not say |
      | blocked on an approval                   | asks for the status of     | does not say |

  @mc
  Scenario: A wait returns as soon as the subagent asks a question it is blocked on
    When the agent in "parent" delegates a task and waits
    And the subagent asks the user a question and stops until it is answered
    Then the wait returns the task as working with a pending question, not timed out
    And the result tells the agent how to read and answer the question on the subagent's thread
    And the task's later result still wakes "parent"
    But a question the subagent asks while it keeps working does not end the wait

  # Upstream #20037: a child waiting for approval left both agents blocked inside the wait.
  @mc @priority-high
  Scenario: A wait returns when the subagent is blocked on an approval
    When the agent in "parent" delegates a task and waits
    And the subagent's run stops on an approval
    Then the wait returns the task as working with the approval's request, kind and run
    And the subagent keeps running once the approval is answered
    And the task's later result still wakes "parent"

  # Upstream #32573: a wait that returned after "parent"'s run had ended used up the result, so "parent" was never woken.
  @mc
  Scenario: A wait that returns after its caller's run ended still wakes the caller
    Given the agent in "parent" delegated a task and waits on it
    And "parent"'s run ends before the wait returns
    When the task finishes
    Then "parent" is woken with the task's result

  @mc @plugin-codex
  Scenario: A Codex wait is not cut short by Codex's own tool time limit
    Given thread "parent" runs on Codex
    When the agent in "parent" delegates a task and waits 30 minutes
    And the subagent is still working after 10 minutes
    Then the wait is still open

  # The user is not watching a worker's thread; the agent that delegated it is, and
  # answers for it.
  @mc
  Scenario Outline: A subagent's question reaches the agent that delegated it <when>
    Given the agent in "parent" delegated a task
    And <turn>
    When the subagent asks the user a question and stops until it is answered
    Then "parent" hears once of the subagent's question, with its task and thread
    And the message tells it to answer the question itself

    Examples:
      | when                     | turn                                 |
      | after its turn ended     | the turn of "parent" ended           |
      | while its turn still runs | the turn of "parent" is still running |

  # A worker holds no more than its caller's modes: a caller at full access may already
  # do what its worker asks, and decides; otherwise the approval is the user's.
  @mc
  Scenario Outline: A subagent's approval reaches the agent that delegated it, which <decides>
    Given the agent in "parent" delegated a task
    And "parent" is now in <mode> mode
    When the subagent's run stops on an approval
    Then "parent" hears once of the subagent's approval, with its task and thread
    And the message tells it <told>

    Examples:
      | decides                      | mode               | told                             |
      | decides it                   | full-access        | the approval is its to decide    |
      | passes it on to the user     | approval-required  | to pass the approval on to the user |

  @mc
  Scenario: A subagent's question notice says how the subagent waits, and goes when answered
    Given the agent in "parent" delegated a task and its turn has ended
    When the subagent asks the user a question
    Then it is told whether the subagent is blocked or still working
    And a wake still queued when the question is answered is cancelled

  # The MC refuses to archive a thread whose delegated task still works (threads/
  # archive-delete.feature, "Archiving waits for delegated work"). A caller archived
  # while its task worked comes from an MC that archived it before that refusal, and
  # keeps running across the upgrade.
  @mc
  Scenario Outline: A subagent's question does not reach its delegating agent when <why>
    Given <situation>
    When the subagent's question opens
    Then "parent" does not hear of the subagent's question

    Examples:
      | why                              | situation                                                                  |
      | the agent is waiting on the task | the agent in "parent" delegated a task and is waiting                      |
      | the parent is archived           | the agent in "parent" delegated a task and an earlier MC archived "parent" |
      | the task was cancelled           | the agent in "parent" delegated a task it cancelled                        |

  # Upstream #29909: a question notice queued behind the parent's running turn, and an orchestrator
  # whose turn ran for hours never saw its subagents' questions. Here a notice is steered
  # in at the turn's next safe point: Claude folds it in at its next tool boundary rather
  # than cancelling the tools it has pending.
  @mc
  Scenario: A subagent's question is steered into the parent's running Codex turn
    Given the agent in "parent" delegated a task
    And the turn of "parent" is still running
    When the subagent asks the user a question and stops until it is answered
    Then the question notice is steered into the running turn of "parent"
    And the model the user picked for "parent" is left as it was

  @mc @plugin-claude
  Scenario: A subagent's question is folded into the parent's running Claude turn at its next tool boundary
    Given the agent in "parent" delegated a task and runs on Claude
    And the turn of "parent" is still running
    When the subagent asks a question meant for "parent"
    Then the question notice is sent to Claude to read at its next tool boundary
    And the tools Claude has pending keep running

  # Upstream #29909: a question notice whose steer missed the turn's end was lost on the retry.
  @mc @priority-high
  Scenario: A question notice that misses the end of the parent's turn is queued
    Given a subagent's question notice is being steered into the turn of "parent"
    When that turn ends before the notice lands
    Then the notice is queued for "parent" on the model the user picked for it

  # Nothing starts a held queue but a resume, so a worker left with one never ends its
  # task: its caller is told, to resume or cancel it.
  @mc
  Scenario: A subagent left with only a held queue tells the agent that delegated it
    Given the agent in "parent" delegated a task
    When the subagent's turn ends with its queue held
    Then "parent" hears once that the subagent's queue is held, and how to resume it
    And the task is still "running"

  # A thread that is moving to another machine takes no message (hal-c2#3759).
  @mc
  Scenario: An agent whose thread was moving hears of its subagent's held queue once the move is called off
    Given the agent in "parent" delegated a task
    And "parent" is moving to another machine
    When the subagent's turn ends with its queue held
    Then "parent" hears nothing of the subagent's queue
    When the move of "parent" is called off
    Then "parent" hears once that the subagent's queue is held, and how to resume it
    And the task is still "running"

  # A restart holds a queue behind a turn it ends; with the turn not continued, no run
  # of the subagent ends to tell its caller.
  @mc
  Scenario: A subagent whose queue a restart held tells the agent that delegated it
    Given the project does not continue threads after an update
    And the agent in "parent" delegated a task
    And the subagent has two messages queued behind its turn
    When the MC restarts
    Then "parent" hears once that the subagent's queue is held, and how to resume it
    And the task is still "running"

  @mc
  Scenario: An MC without automatic actions does not start the delegating agent over a held queue
    Given the MC runs without automatic actions
    And the project does not continue threads after an update
    And the agent in "parent" delegated a task
    And the subagent has two messages queued behind its turn
    When the MC restarts
    Then "parent" hears nothing of the subagent's queue
    And the task is still "running"

  @mc
  Scenario: A wait gives up before the caller's MCP client would
    Given thread "acp" exists in "demo"
    And "acp" has a running turn on "grok"
    And the MCP client of an ACP provider gives up on a tool call after 1 second
    When the agent in "acp" on "grok" delegates a task to "codex" and waits 2 hours
    Then the wait returns the task as working and says the wait timed out

  @mc
  Scenario Outline: Wait timeouts are clamped
    When the agent in "parent" delegates a task and waits <asked> ms
    Then the wait lasts at most <used> ms

    Examples:
      | asked      | used      |
      | 0          | 1         |
      | 99,000,000 | 3,600,000 |
      | none       | 240,000   |

  @mc
  Scenario: A background task delivers its result to the caller as a message
    Given the agent in "parent" delegated a task without waiting
    When the subagent completes with "Done"
    Then "parent" receives a system message carrying the delegated task result "Done"
    And the message runs after the caller's active turn
    And the task delivery is "delivered"

  # Upstream #23542: a subagent that returned an interim result and later woke itself for its
  # background command delivered that later result to nobody.
  @mc @priority-high
  Scenario: A subagent's own later wake delivers its result to the caller too
    Given the agent in "parent" delegated a task without waiting
    And the subagent answered "WAITING" and left a command running in the background
    When the command ends and the subagent's provider wakes it to finish with "Canary 42"
    Then "parent" receives a system message carrying the delegated task result "Canary 42"

  # Upstream #39297: a result under a new task id could not be matched to the task that had failed, and the work was done twice.
  @backlog @mc
  Scenario: A result that comes after its task failed names the subagent's thread
    Given the agent in "parent" was told that a task it delegated had failed
    When the user sends "continue" to the subagent and it completes with "Done"
    Then "parent" receives the result "Done" with the id of the subagent's thread
    And that is the thread id "parent" was given when it delegated the task

  # The later two land while the caller is busy, so they ride one wake whatever the
  # timing (#634).
  @mc
  Scenario: Later completions that land while the caller works share one wake
    Given the agent in "parent" delegated tasks "one", "two" and "three" without waiting
    And "parent" was woken for the completion of "one"
    When "two" and "three" complete afterwards, while "parent" works on another turn
    Then "parent" is woken again for them
    And completions that arrive together share one wake turn

  @mc
  Scenario: A completion delivered twice wakes the caller once
    Given the agent in "parent" delegated a task without waiting
    When the subagent completes
    And the same completion is delivered again after a reconnect
    Then "parent" receives one wake turn
    And the repeat is acknowledged without another wake

  @mc
  Scenario: A waited-for task that finishes while the caller is busy is only acknowledged
    Given the agent in "parent" delegated a task and is waiting
    When the subagent completes
    Then the task delivery is "acknowledged"
    And no result message is queued into "parent"

  @mc
  Scenario: A waited-for task that finishes after the caller went idle is delivered
    Given the agent in "parent" delegated a task and waited until it timed out
    And the turn of "parent" ended
    When the subagent completes
    Then "parent" receives the delegated task result as a message

  # hal-c2#3174: a turn steered or stopped as it waits gives up on its tool call, whose
  # answer then reaches nobody.
  @mc @priority-high
  Scenario: A waited-for task whose tool call the provider cancelled is delivered
    Given the agent in "parent" delegated a task and is waiting
    When the provider of "parent" cancels that tool call
    And the subagent completes
    Then "parent" receives the delegated task result as a message

  # The task runs in its own thread, so it outlives the caller's runtime.
  @mc
  Scenario: A task keeps working when its caller's runtime crashes
    Given the agent in "parent" delegated a task that is still working
    When the runtime running the turn of "parent" crashes
    Then the turn of "parent" fails
    And the task, its node and its turn item are "running"
    When the subagent completes
    Then the task, its node and its turn item are "completed"

  # The report of a child's end can be lost: a thread it reads failing every retry,
  # or the MC stopping first. The child's own runs still say how the task ended.
  @mc
  Scenario: A task whose end never reached its caller settles when the MC starts
    Given the agent in "parent" delegated a task that completed
    And the caller was never told the task ended
    When the MC restarts
    Then the task, its node and its turn item are "completed"
    And the task summary is "Done"
    And the task ended when its child's turn did
    And the task delivery is "disposed"

  # With that turn gone, nothing the caller's thread shows says it has a task to settle
  # (hal-c2#3760).
  @mc
  Scenario: A task whose end never reached its caller settles when the MC starts, the turn that delegated it rolled back
    Given the agent in "parent" delegated a task that completed
    And the caller was never told the task ended
    And the turn that delegated the task was rolled back since
    When the MC restarts
    Then the task, its node and its turn item are "completed"
    And the task summary is "Done"
    And the task ended when its child's turn did
    And the task delivery is "disposed"

  @mc
  Scenario: A task whose answer was rolled back settles as cancelled when the MC starts
    Given the agent in "parent" delegated a task that completed
    And the caller was never told the task ended
    And the user rolled back the task's turn in its thread
    When the MC restarts
    Then the task, its node and its turn item are "cancelled"

  # A report that fails, as on a thread restarting under it, is tried again; it settles
  # the task as the child's run ended, and when, not as things stood when the report
  # was sent. A thread that is only busy is waited for (hal-c2/hal-c2#644).
  @mc
  Scenario: A task whose end report failed settles on the retry
    Given the agent in "parent" delegated a task without waiting
    When the subagent completes and the first report of its end fails
    Then the task, its node and its turn item are "completed"
    And the task ended when its child's turn did
    And "parent" receives one wake turn

  @mc
  Scenario: A task rolled back before its end report is retried settles as cancelled
    Given the agent in "parent" delegated a task without waiting
    When the subagent completes, and the user rolls back its turn before the caller hears it
    Then the task, its node and its turn item are "cancelled"
    And "parent" is told the task was cancelled without an answer

  # Its next turn reports when it ends.
  @mc
  Scenario: A task rolled back and at work again when its end report is retried keeps running
    Given the agent in "parent" delegated a task without waiting
    When the subagent completes, and the user rolls back its turn and asks again before the caller hears it
    Then the task, its node and its turn item are "running"

  # Hal-c2#524: a rollback is a reason to check the task, as a run's end is. The work the
  # rolled-back turn left running is no longer the task's.
  @mc
  Scenario: Rolling back the turn a task waited on settles it
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the user rewinds the subagent to before its turn, keeping its files
    Then the task, its node and its turn item end "cancelled"

  # Its turn is interrupted at boot and continued; it reports when the continued turn ends.
  @mc
  Scenario: A task still working when the MC stopped ends with the turn that continues it
    Given project "demo" continues threads after a server update
    And the agent in "parent" delegates a task
    When the MC restarts
    Then the task, its node and its turn item end "completed"
    And the task ended when its child's turn did

  # Hal-c2#3649: Claude Code, resumed, first reports the background work its last process
  # left, in a turn that says nothing and ends before the one that continues the subagent.
  @mc
  Scenario: A task continued after a restart does not end while Claude reports the work the restart cut off
    Given project "demo" continues threads after a server update
    And the agent in "parent" delegated a task to Claude that is still working
    When the MC restarts and Claude reports the work the restart cut off in a turn that says nothing
    Then the subagent's continued turn is still running
    And the task is still "running"
    When Claude answers the subagent's continued turn with "Hello from claude"
    Then the task, its node and its turn item end "completed"
    And the task summary is "Hello from claude"
    And "parent" is told once that the task is "completed"

  # Upstream #32414: a task that was going on after a restart also said it was last cancelled, so
  # the agents that had delegated it stopped it and began again.
  @mc @backlog @priority-high
  Scenario: A task that goes on after a restart is not also reported as cancelled
    Given project "demo" continues threads after a server update
    And the agent in "parent" delegated a task that is still working
    When the MC restarts and the agent in "parent" asks for the task's status
    Then the task is "running" and names no cancelled outcome
    When the continued turn is itself cut off and not continued
    Then the status gives that turn's outcome

  # Its turn is interrupted at boot and not continued, so nothing will ever report it.
  # Hal-c2#3649: its caller may wait for it with its own turn over, so it is told.
  @mc
  Scenario: A task whose subagent is not continued after a restart is interrupted
    Given the project does not continue threads after an update
    And the agent in "parent" delegates a task
    When the MC restarts
    Then the task, its node and its turn item are "interrupted"
    # Hal-c2#619: a subagent that stopped partway has no answer, only the last thing it said.
    And the task's status says its subagent stopped before it finished
    And "parent" is told once that the task is "interrupted"

  # Upstream #19058: the task result is the subagent's last answer even when its messages share a timestamp.
  @mc
  Scenario: The task result is the subagent's last answer
    When the subagent's turn ends with two assistant messages
    Then the task summary is the last one

  @mc
  Scenario: A task that fails without an answer says why it failed
    When the subagent fails without an assistant message
    Then the delivered result says why it failed

  # hal-c2/hal-c2#896: a subagent whose task was reported failed got past the error and
  # went on editing the worktree its caller had given to another.
  @mc
  Scenario: A task that fails stops its subagent
    When the subagent fails without an assistant message
    Then the subagent's provider is stopped

  @mc
  Scenario: Checking a task's status
    Given the agent in "parent" delegated a task
    When the agent asks for the task's status
    Then it sees the child thread, provider, model, status and whether child runs are pending
    And the work state is "working" until the task ends and "result_available" after

  # Upstream #19759: a finished task's status no longer repeats its result
  @mc
  Scenario: A finished task's status gives its result once
    Given the agent in "parent" delegated a task that finished with its answer
    When the agent asks for the task's status
    Then the answer is given once, not again as the latest answer
    And a later answer that differs from the result is still given

  @mc
  Scenario: A task's work state says whether its subagent works, waits on work it left, or has ended
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the agent in "parent" asks for the task's status
    Then the work state is "waiting_for_children"
    When the command ends and the subagent's turn about it ends
    Then the work state is "result_available"

  # Hal-c2#2612: a caller whose context was compacted kept its tasks' ids without their
  # node:subagent: prefix, and task_status found none of them while their workers' commands ran on.
  @mc
  Scenario Outline: A task is found by <name> while its subagent's work runs on
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the agent in "parent" asks for the status of the task by "<name>"
    Then it is the task, and the work state is "waiting_for_children"

    Examples:
      | name                    |
      | its id                  |
      | its id without a prefix |
      | its subagent's thread   |

  # Hal-c2#2612: task_cancel takes the same names as task_status.
  @mc
  Scenario Outline: A task is cancelled by <name> while its subagent's work runs on
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the agent in "parent" cancels the task by "<name>"
    Then the task is cancelled and its delivery disposed

    Examples:
      | name                    |
      | its id                  |
      | its id without a prefix |
      | its subagent's thread   |

  # Upstream #17028: a wake held for the user only the user can resume, so it is not work the task owes.
  # The user's stop ends a subagent's turn interrupted, as everywhere else here.
  @mc
  Scenario Outline: A task whose subagent's queued wakes are held for the user settles
    Given the agent in "parent" delegated a task whose subagent has a pull request wake queued
    When <event>
    And the subagent's queued wake is held for the user
    Then the task settles as "<status>" with that run as its result
    And its status says no child runs are pending
    And the held wake stays for the user to resume or discard

    Examples:
      | event                                   | status      |
      | the user stops the subagent             | interrupted |
      | the subagent's provider fails its turn  | failed      |

  # Hal-c2#1757: a restart held a subagent's delegated-result wake and its task ran on for days.
  @mc
  Scenario: A task left running behind a held wake settles when the MC starts
    Given a task whose subagent's turn ended and whose only queued wake is held for the user
    And the task is still "running"
    When the MC restarts
    Then the task settles with its subagent's last run as its result

  @mc
  Scenario: Checking a task that does not exist
    When the agent in "parent" asks for the status of task "node:subagent:none"
    Then the tool fails with code "task_not_found"

  @mc
  Scenario: Cancelling a running task interrupts the subagent
    Given the agent in "parent" delegated a task that is still working
    When the agent cancels the task
    Then the subagent's turn is interrupted
    And the task is cancelled and its delivery disposed

  # The end of the interrupted turn would otherwise start it, for a task that is over.
  @mc
  Scenario: Cancelling a task cancels what its subagent has queued
    Given the agent in "parent" delegated a task that is still working
    And a message is queued behind the subagent's turn
    When the agent cancels the task
    Then the subagent's turn is interrupted and the message behind it cancelled
    And the task is cancelled and its delivery disposed

  # Upstream #21487: the task follows its run into queued, starting and its end, recovery puts
  # held runs back to idle, and cancelling removes the task's own run from a held queue.
  @mc
  Scenario: A task's status follows its subagent's queued run
    Given the agent in "parent" delegated a task whose run is queued behind the subagent's turn
    When the agent asks for the task's status
    Then the status says the task is queued
    When the run starts
    Then the status says the task is working

  # Upstream #21487
  @mc
  Scenario: Cancelling a task removes its run from a held queue and leaves the rest
    Given the agent in "parent" delegated a task whose run waits in a queue held for the user
    And another message waits in the same queue
    When the agent cancels the task
    Then the task's run is removed from the queue
    And the other message stays queued

  @mc
  Scenario Outline: A task that ends <ending> <fate> its subagent's open questions
    Given the agent in "parent" delegated a task whose subagent asked a question and kept working
    When the task ends <ending>
    Then the question is <state>

    Examples:
      | ending      | fate   | state                    |
      | cancelled   | closes | dismissed                |
      | interrupted | closes | dismissed                |
      | completed   | keeps  | still open to be answered |
      | failed      | keeps  | still open to be answered |

  @mc
  Scenario: Cancelling a finished task is refused
    Given the agent in "parent" delegated a task that completed
    When the agent cancels the task
    Then the tool fails with code "task_not_cancellable"

  @mc
  Scenario: A client or agent changes a task's wake policy after starting it
    Given the agent in "parent" delegated a task and is waiting
    When the wake policy is changed to always
    Then the result is delivered as a message when the task ends

  @mc
  Scenario: The caller acknowledges or disposes a task's completion delivery
    Given a delegated task of "parent" finished with a delivered result
    When the caller acknowledges the delivery naming the run that saw it
    Then the task records which run observed its result
    And disposing a delivery stops it from being delivered again

  # Upstream #25672: an acknowledgement written from a stale read put a settled run back to running.
  # Upstream #25666: accepting a delivery from a stale read put a checkpointed run back to waiting.
  @mc @priority-high
  Scenario Outline: Acknowledging a task's delivery leaves a settled run settled
    Given a delegated task of "parent" finished with a delivered result
    And the caller's run <settled> just before the caller <command> the delivery
    Then the run stays <state>
    And the next run of "parent" can start

    Examples:
      | settled                        | command         | state     |
      | failed in the provider         | acknowledges    | failed    |
      | completed its checkpoint       | acknowledges    | completed |
      | completed its checkpoint       | disposes        | completed |
      | completed its checkpoint       | accepts         | completed |

  # Upstream #25662: a wake-policy change planned from a stale read put a checkpointed run back to running.
  @mc @priority-high
  Scenario: Changing a task's wake policy leaves a settled run settled
    Given the agent in "parent" delegated a task that wakes it only once it is idle
    And the run of "parent" completed its checkpoint just before the wake policy is changed to always
    Then the run stays completed
    And the next run of "parent" can start

  # Upstream #23456: settling a finished Codex parent unloaded a subagent a client had open, so
  # the subagent's next reply never showed and its run never ended.
  @mc @plugin-codex @priority-high
  Scenario: A subagent open in a client keeps its replies after its parent settles
    Given a delegated Codex subagent of "parent" is open in a client
    When the user settles "parent"
    And the user sends the subagent another message
    Then the subagent's reply is shown and its run completes

  @mc
  Scenario: The provider confirms it accepted a mailbox delivery
    Given a delegated task result was delivered into "parent" as a message
    When the provider accepts the delivery
    Then the message is recorded as accepted, separately from the agent reading it

  @mc
  Scenario: Delegated tasks can be requested with a command outside MCP
    When a client requests a delegated task for the active run of "parent"
    Then a subagent thread starts as if the agent had delegated it

  @mc
  Scenario Outline: A task's role frames the subagent's prompt
    When the agent in "parent" delegates the task "Check the schema" with <role>
    Then the subagent's first message is <prompt>

    Examples:
      | role        | prompt                                                              |
      | role "qa"   | "Act as the qa sub-agent for this task." and then the task          |
      | role "general" | the task unchanged                                               |
      | no role     | the task unchanged                                                  |

  @mc
  Scenario Outline: A task can name a provider by its kind instead of a configured instance
    Given "parent" runs on a "codex" instance that is <parent_instance>
    And another healthy "codex" instance exists
    When the agent in "parent" delegates a task naming the provider kind "codex"
    Then the subagent runs on <instance>

    Examples:
      | parent_instance | instance                        |
      | healthy         | the instance "parent" runs on   |
      | disabled        | the other healthy instance      |

  @mc
  Scenario Outline: A task naming a provider that cannot run is refused with the reason
    When the agent in "parent" delegates a task and <naming>
    Then the tool fails with code "<code>"
    And the message says "<message>"

    Examples:
      | naming                                                     | code                 | message                                         |
      | names the provider kind "codex" but none is healthy        | provider_unavailable | No available V2 provider instance for driver codex. |
      | names an instance that is not registered                   | provider_unavailable | Provider instance ghost is not registered.      |
      | names an instance of a different kind than the kind given  | invalid_request      | Provider instance claude uses driver claudeAgent, not codex. |
      | names a model the provider does not advertise              | model_unavailable    | Model nope is not advertised by provider codex. Advertised models: gpt-6-luna, gpt-5.5. |

  # Upstream #39247: agents were refused models that the model picker offers for their folder.
  @backlog @mc @plugin-opencode
  Scenario: An agent can delegate to a model only its project defines
    Given the project of "parent" defines the OpenCode model "uni/medium-local" in its own configuration
    When the agent in "parent" looks up the models it can delegate to
    Then "uni/medium-local" is among OpenCode's models
    And a task it delegates on "uni/medium-local" starts
    But an agent in a project without that configuration is refused the model

  @mc
  Scenario Outline: A task's model options are checked against the model
    When the agent in "parent" delegates a task with <options>
    Then the tool fails with code "invalid_request"
    And the message names the model and the provider and says <problem>

    Examples:
      | options                                           | problem                                       |
      | the same option given twice                       | the option was specified more than once       |
      | an option the model does not have                 | the option is unknown and lists the supported options |
      | a true or false option given a word               | a boolean is expected                         |
      | a choice option given a value outside its choices | the value must be one of the choices          |

  @mc
  Scenario: Repeating a delegation with the same request key starts one subagent
    Given the agent in "parent" delegated a task with request key "k1"
    When it repeats the request with request key "k1"
    Then no second subagent thread is started
    And it receives the same task id

  @mc
  Scenario: Reading a finished subagent's answer acknowledges its delivery
    Given a delegated task of "parent" finished with an answer that fits one read
    When the agent in "parent" reads the subagent's thread from the start
    Then the task's delivery is "acknowledged" and "parent" is not woken for it

  # Hal-c2#514: an agent that read the result with task_status has it, and is not sent it again.
  @mc
  Scenario: Reading a finished task's status acknowledges its delivery
    Given a delegated task of "parent" finished with an answer that fits one read
    When the agent asks for the task's status
    Then the task's delivery is "acknowledged" and "parent" is not woken for it

  @mc
  Scenario: Reading one earlier message of a finished subagent does not acknowledge its result
    Given a delegated task of "parent" finished after a progress message
    When the agent in "parent" reads just the progress message of the subagent's thread
    Then the task's delivery is still pending

  @mc
  Scenario: Waiting on a subagent's thread does not acknowledge its delivery
    Given a delegated task of "parent" finished
    When the agent in "parent" waits on the subagent's thread
    Then the wait reports only the status
    And the task's delivery is still pending

  # Dropped: upstream #22581 replaced this with the scenario below, which the MC carries.
  @mc @dropped
  Scenario: Cancelling a task whose subagent has nothing running or in the background is refused
    Given the agent in "parent" delegated a task that is not finished and whose subagent has nothing running or in the background
    When the agent cancels the task
    Then the tool fails with code "task_not_cancellable"

  # Upstream #22581: a task left running with no run of its subagent bound to it can never
  # finish, so cancelling it clears it instead of being refused.
  @mc @priority-high
  Scenario: Cancelling a task whose subagent has nothing running or in the background clears it
    Given the agent in "parent" delegated a task that is not finished and whose subagent has nothing running or in the background
    When the agent cancels the task
    Then the tool reports the task "cancelled"
    And the task, its node and its turn item are "cancelled"

  # Upstream #22581: Stop on a subagent that was never given a run clears its task on
  # the caller even while the caller is idle, whatever else the subagent is doing.
  # Upstream #22653: same change as #22581.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Stopping a stuck subagent clears its task even when the caller is idle
    Given "parent" is idle and lists a delegated task as running
    And no run of the subagent was ever bound to that task
    When the user stops the subagent
    Then the task, its node and its turn item are "cancelled"
    And "parent" is not woken with a result

  # Upstream #25675: a delegated stop that never returned held its thread's work, even after a
  # restart; each attempt is now bounded at 30 seconds and retried, then fails.
  @mc @priority-high
  Scenario: A delegated task's stop that hangs gives up so later runs can start
    Given the agent in "parent" delegated a task whose subagent does not answer a stop
    When the task is stopped
    Then each attempt to stop it gives up after 30 seconds and is retried
    And once the retries run out the stop fails
    And the next run of "parent" can start

  # Upstream #25675: the same holds for a stop replayed when the MC starts.
  @mc
  Scenario: A hung delegated stop replayed after a restart does not block later runs
    Given a delegated task's stop was still running when the MC stopped
    And its subagent does not answer a stop
    When the MC starts and replays the stop
    Then the stop fails once its retries run out
    And later runs of that thread can start

  # Upstream #22653: a subagent whose run is bound to the task keeps its normal settlement.
  @mc
  Scenario: Stopping a subagent whose run belongs to the task settles it the usual way
    Given the agent in "parent" delegated a task whose subagent is running its turn
    When the user stops the subagent
    Then the subagent's turn is interrupted
    And the task settles from that turn's outcome and "parent" is woken once

  # Upstream #22653: Stop on a task that already ended sends its state again, so a client
  # with a stale copy stops showing it as running.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Stopping a task that already ended brings a stale client up to date
    Given a client still shows a delegated task of "parent" as running
    And the task already ended as "cancelled"
    When the user stops the subagent
    Then the client shows the task as "cancelled"

  # Upstream #22653: cancelling a task whose subagent's run already ended stops the subagent
  # first, so nothing else on it keeps running.
  @mc
  Scenario: Cancelling a task whose subagent's run ended stops the subagent
    Given the agent in "parent" delegated a task whose subagent's run ended with other work still going
    When the agent cancels the task
    Then the subagent's work is stopped
    And the task is "cancelled"

  # Dropped: the wake carries the worker's whole result in a <delegated_task_result> envelope,
  # proved by "The parent hears the subagent's result" in timeline/plans-and-subagents.feature. A pointer to task_status would cost the
  # agent a round trip and lose the result when the task is disposed.
  @dropped @mc
  Scenario Outline: The message that wakes the caller names the finished tasks and how to read them
    Given the turn of "parent" ended while <tasks> were still working
    When <tasks> finish
    Then the agent of "parent" is woken with "<text>"

    Examples:
      | tasks                         | text                                                                                                                |
      | task "task-1"                 | Delegated task task-1 reached a terminal state. Use task_status with taskId task-1 to read the result.             |
      | tasks "task-1" and "task-2"   | Delegated tasks task-1, task-2 reached terminal states. Use task_status with each taskId to read the results.      |

  # Upstream #22117: results come in the completion message, not a history handoff, which could
  # fail a long parent conversation. Results within the budget stay whole in the message.
  # Dropped: as with the scenario above, the wake carries the whole result. Sending only a
  # pointer for large ones costs the agent a round trip and loses the result once the task is disposed.
  @dropped @mc
  Scenario: A task result too large for the wake message is left for task_status
    Given the agent in "parent" delegated a task titled "Audit deps"
    When the task completes with a result larger than 16,000 bytes
    Then "parent" is woken with the task's title and status
    And the message says to read the whole result with task_status
    And the result is kept intact for task_status

  @mc
  Scenario Outline: A delivered task result shows in the caller's timeline as a notification
    Given the turn of "parent" ended while <tasks> were still working
    When <ending> and "parent" is woken for it
    Then the timeline of "parent" shows a delegated task notification reading "<summary>"
    And the notification's outcome is "<outcome>"

    Examples:
      | tasks                       | ending                                | summary                    | outcome   |
      | a task titled "Audit deps"  | the task completes                    | Audit deps finished        | completed |
      | a task titled "Audit deps"  | the task fails                        | Audit deps failed          | failed    |
      | a task titled "Audit deps"  | the task is cancelled or interrupted  | Audit deps stopped         | cancelled |
      | a task with no title        | the task completes                    | Delegated task finished    | completed |
      | three tasks                 | all three complete                    | 3 delegated tasks finished | completed |
      | three tasks                 | two complete and one is cancelled     | 3 delegated tasks stopped  | cancelled |
      | three tasks                 | one fails and one is cancelled        | 3 delegated tasks failed   | failed    |

  @mc
  Scenario: A task set to wake only an idle caller does not interrupt a caller that is still working
    Given the agent in "parent" delegated a task that wakes it only once it is idle
    When the subagent completes while the turn of "parent" is still running
    Then "parent" is not woken and nothing is queued for it
    And the result can be read from the task's status

  # Upstream #39528: a finished task's result reaches a Claude turn that is still running at its next tool boundary.
  @mc
  Scenario Outline: A task set to always wake the caller reaches a caller that is still working
    Given "parent" runs on a provider that <steering>
    And the agent in "parent" delegated a task that always wakes it
    When the subagent completes while the turn of "parent" is still running
    Then the wake message <delivery>
    And the running turn is never interrupted or restarted for it

    Examples:
      | steering                       | delivery                                  |
      | can take messages mid-turn     | joins the running turn                    |
      | cannot take messages mid-turn  | waits in the queue behind the running turn |

  @mc
  Scenario: A task that finishes while a wake is still queued joins that wake
    Given a wake for the finished task "one" of "parent" is queued behind a running turn
    When task "two" of the same turn finishes
    Then no second wake is queued
    And the queued wake now names "one" and "two"

  @mc
  Scenario: A task that finishes while the wake turn runs is delivered in one follow-up wake
    Given "parent" is running the turn that woke it for task "one"
    When tasks "two" and "three" of the same original turn finish
    Then they are not added to the running wake
    And when that turn ends "parent" is woken once more, for "two" and "three" together

  # Dropped (#892): a result that landed after the second wake reached no one, though
  # the agent is told every task wakes it when done.
  @mc @dropped
  Scenario: A caller's turn is woken at most twice for the tasks it started
    Given the tasks of one turn of "parent" already woke it twice
    When another task of that turn finishes
    Then "parent" is not woken a third time
    And the task's result stays readable from its status

  @mc
  Scenario: Every task that finishes after the caller's last wake ended wakes it again
    Given the tasks of one turn of "parent" already woke it twice
    When "three" and then "four" finish, each after the wake before it ended
    Then "parent" is woken four times, once for each task

  @mc
  Scenario: Completions that land while the caller is busy share one wake, however many came before
    Given the tasks of one turn of "parent" already woke it twice
    When "three" and "four" complete afterwards, while "parent" works on another turn
    Then "parent" is woken again for them
    And completions that arrive together share one wake turn

  # Upstream #22579: a completion that waited in the queue started on the model the thread had
  # when it was queued, and put the thread back on it. Upstream's fix kept a message the user
  # queued on the model it was queued with; here it gives way to the later switch on purpose,
  # as every queued pick does (composer/model-and-mode.feature, the selection revision).
  @mc @priority-high
  Scenario: A queued completion starts on the model the thread has now
    Given the completion of "one" is queued for "parent" while it works on "gpt-5.4"
    When the user switches "parent" to "gpt-5.5" before the completion is delivered
    Then the wake for "one" runs on "gpt-5.5"
    And the thread "parent" stays on "gpt-5.5"
    And a message the user queued before the switch runs on "gpt-5.5" too

  @mc
  Scenario: Each delegated result reaches its caller exactly once
    Given the agent in "parent" delegated tasks "one", "two", "three" and "four" without waiting
    And "parent" was woken for the completion of "one"
    When "two" and "three" complete afterwards, while "parent" works on another turn
    And "four" finishes after the wake for them ended
    Then each task's result reached "parent" in exactly one wake turn
    And every task's delivery is "delivered"

  @mc
  Scenario: A task that finishes after its siblings' wakes were cancelled is still woken
    Given the agent in "parent" delegated tasks "one", "two" and "three" without waiting
    When task "one" of the same turn finishes
    And the agent acknowledges the result of "one"
    And task "two" of the same turn finishes
    And the agent acknowledges the result of "two"
    And task "three" of the same turn finishes
    Then a wake for task "three" is queued

  # Upstream #28204: interrupting a completion wake disposed the undelivered results of sibling
  # tasks it never carried, so they never woke the caller.
  @mc @priority-high
  Scenario Outline: Interrupting a completion wake keeps the sibling results it did not carry
    Given the agent in "parent" delegated tasks "one", "two" and "three" without waiting
    And "parent" is in the wake turn for the completion of "one"
    And "two" <when>
    When the user interrupts the wake turn
    Then "parent" is woken again for "two"
    And "one" is not delivered again

    Examples:
      | when                                  |
      | finished before the interrupt         |
      | finishes after the interrupt          |

  # Upstream #28204: Stop, unlike an interrupt, still ends every task of the cohort.
  @mc
  Scenario: Stopping a completion wake still stops its sibling deliveries
    Given "parent" is in the wake turn for the completion of "one" while "two" still works
    When the user stops "parent"
    Then "parent" is not woken for "two"

  # A caller archived while its task works comes from an earlier MC, as above: this MC
  # refuses that archive.
  @mc
  Scenario Outline: A task result is not delivered into a caller that is gone
    Given the agent in "parent" delegated a task without waiting
    And "parent" was <gone> while the task was still working
    When the subagent completes
    Then "parent" is not woken and no message is added to it
    And the task's delivery is "disposed"
    And the result can still be read from the task's status

    Examples:
      | gone                      |
      | archived by an earlier MC |
      | deleted                   |

  # The turn the result starts fails, so the agent never read it (hal-c2#3759).
  @mc
  Scenario: A task result that came while the caller's provider was turned off is delivered once it is on again
    Given the agent in "parent" delegated a task that takes a while
    And the turn of "parent" ended
    And "Codex" is turned off for the project of "parent"
    When the subagent finishes its turn
    Then the turn the result started in "parent" fails, as "Codex" is turned off
    And the agent of "parent" is not given the result
    When "Codex" is turned on again for the project of "parent"
    Then the agent of "parent" is given the result once
    And the task delivery is "delivered"

  @mc
  Scenario: Stopping the caller's turn stops its tasks from waking it later
    Given the agent in "parent" delegated tasks "one" and "two" without waiting
    When the user presses Stop on "parent"
    Then "parent" is not woken for either
    And a wake already queued for that turn is cancelled

  # Only the user's Stop gives up what a task still owes. A turn cut off by an agent, by
  # another message or by an interrupt that is not the user's Stop used to lose it (hal-c2#3173).
  @mc @priority-high
  Scenario Outline: A turn cut off by anything but the user's Stop still hears of its tasks
    Given the agent in "parent" delegated tasks "one" and "two" without waiting
    When the turn of "parent" is cut off by <what>
    Then "parent" is woken once for "one"
    And once "two" finishes, "parent" is woken once for "two"

    Examples:
      | what                                         |
      | an agent with hal_c2_thread_interrupt        |
      | the user's message sent to go in at once     |
      | a client's interrupt that leaves tasks going |

  # Upstream #15331: stopping a wake turn left the tasks it delegated able to wake the caller again;
  # both sets are stopped now. Stop also ends the work it delegated (#1213).
  @mc
  Scenario: Stopping a wake turn also keeps the tasks it delegated from waking the caller
    Given "parent" was woken to hear that task "one" finished
    And during that wake it delegated task "two" without waiting
    When the user presses Stop on "parent"
    Then the subagent of "two" is stopped
    And the task "two" is cancelled
    And "parent" is not woken for "two"
    And the result of "one" can still be read, and that "two" was cancelled

  # Upstream #20310: Stop on the parent cancels a follow-up task left running after its
  # subagent finished, when the subagent has no run, request or background work left. Upstream kept
  # a task whose subagent still worked; here Stop ends every task the thread delegated (#1213).
  @mc
  Scenario: Stopping the caller ends a task left running after its subagent finished
    Given the agent in "parent" sent a follow-up to the task "one"
    And the subagent of "one" has finished with nothing running, queued or waiting
    But "one" still shows as running on "parent"
    And the agent in "parent" also delegated task "two", whose subagent is still working
    When the user presses Stop on "parent"
    Then the task "one" is cancelled
    And the subagent of "two" is stopped
    And the task "two" is cancelled

  # Upstream #23886: the Stop button stopped the thread but left subagents delegated in
  # earlier turns running, with their completions muted, so the parent never heard back.
  @mc @priority-high
  Scenario: Stopping a thread stops the subagents it delegated in earlier turns
    Given the agent in "parent" delegated task "one" in an earlier turn
    And the subagent of "one" is still working
    When the user presses Stop on "parent"
    Then the subagent of "one" is stopped
    And the task "one" is cancelled

  # Upstream #23886: a Stop that changes nothing on the thread still stops its subagents.
  @mc @priority-high
  Scenario: Pressing Stop again on a stopped thread stops subagents left running
    Given "parent" is stopped but the subagent of its task "one" is still working
    When the user presses Stop on "parent" again
    Then the subagent of "one" is stopped

  # Only the user's Stop reaches the subagents: an agent interrupting a run (or a scheduled
  # prompt's clean-up, or a move) stops that run and leaves the delegated work going.
  @mc
  Scenario: An agent interrupting a thread's run leaves its delegated tasks running
    Given the agent in "parent" delegated task "one" in an earlier turn
    And the subagent of "one" is still working
    When an agent interrupts the run of "parent" with hal_c2_thread_interrupt
    Then the subagent of "one" keeps working

  @mc
  Scenario Outline: Acknowledging tasks of a queued wake trims or cancels the wake
    Given a wake for the finished tasks "one" and "two" of "parent" is queued
    When the agent <reads>
    Then the queued wake <outcome>

    Examples:
      | reads                                   | outcome                     |
      | acknowledges the result of "one"        | names only "two"            |
      | acknowledges the results of both tasks  | is cancelled and never runs |
      | disposes the delivery of both tasks     | is cancelled and never runs |

  @mc
  Scenario Outline: Delivery commands only apply to tasks the MC started for that thread
    Given a subagent that the provider of "parent" started by itself
    When a client tries to <action> for that subagent
    Then the command fails saying it is not an app-owned task of thread "parent"

    Examples:
      | action                              |
      | acknowledge its completion delivery |
      | dispose its completion delivery     |
      | change its wake policy              |

  @mc
  Scenario: Setting the wake policy a task already has is refused
    Given the agent in "parent" delegated task "task-1" that always wakes it
    When the wake policy of "task-1" is set to always again
    Then the command fails with "Delegated task task-1 already wakes the parent with completionWake always."

  @mc
  Scenario Outline: Switching a finished task to always wake the caller
    Given a task of "parent" that wakes it only once idle finished while its turn was running
    And the turn of "parent" <state>
    When the task's wake policy is changed to always
    Then <outcome>

    Examples:
      | state            | outcome                                                              |
      | is still running | the result is delivered to "parent" now                              |
      | has ended        | no wake is sent and the result stays readable from the task's status |

  @mc
  Scenario Outline: A delegated task needs a turn of the caller that is still active
    When a client requests a delegated task for <target> of "parent"
    Then the command fails saying <reason>

    Examples:
      | target                                             | reason                                         |
      | a run that already ended                           | the parent run is not active                   |
      | the active run and a node that is not part of it   | the parent node is not part of the active run  |

  # hal-c2/hal-c2#2909: a subagent stopped by its usage limit was reported only by its
  # provider's message, without when the limit resets, so its caller retried work that
  # could not start before then.
  @mc
  Scenario: A task stopped by a usage limit says so and when the limit resets
    When the subagent's turn stops on a usage limit that resets in two hours
    Then the task's result says the usage limit was reached and when it resets
    And so does the task's status

  # Upstream #37738: a Codex hook that stopped the subagent before it began was reported as a finished task.
  @backlog @mc @plugin-codex @priority-high
  Scenario: A task a Codex hook stopped says so
    Given a Codex hook refuses new sessions with the reason "Plugin guard blocked this session."
    When an agent delegates a task to a Codex subagent and the hook ends its turn
    Then the task's result tells the agent that a hook stopped it, with "Plugin guard blocked this session."
    And so does the task's status
    And the subagent's thread shows the same reason as a warning

  @mc
  Scenario Outline: What a task's result says when the subagent left no answer
    When the subagent's turn <ending>
    Then the task's result reads "<result>"

    Examples:
      | ending                                                    | result                                             |
      | completes without an assistant message                    | Child task completed without an assistant result.  |
      | is interrupted without an assistant message               | Child task ended with status interrupted.          |

  @mc
  Scenario: A task whose subagent is waiting on tasks of its own is not finished yet
    Given the agent in "parent" delegated a task
    And the subagent's turn ended while a task it delegated itself is still working
    When the agent in "parent" asks for the task's status
    Then the work state is "waiting_for_children"
    When the subagent's own task is done and the subagent's turn about it ends
    Then the work state is "result_available"
    And the task summary is the answer of the subagent's turn about its own task

  # Upstream #38112: the parent went on showing a task as running while its subagent's run was waiting.
  @backlog @mc @shared
  Scenario: A task shows as waiting while its subagent's run waits
    Given the agent in "parent" delegated a task and its subagent is working
    When the subagent's run starts waiting
    Then the task, its node and its card in "parent" say it is waiting
    And they say it is running again once the subagent's run goes on

  @mc
  Scenario: A subagent the provider started without a title or prompt is named after its parent
    Given "parent" is titled "Fix the parser"
    When the provider of "parent" starts its second subagent with neither a title nor a prompt
    Then the subagent's thread is titled "Fix the parser subagent 2"

  @mc
  Scenario Outline: A task whose subagent still owes work is not finished yet
    Given the agent in "parent" delegated a task
    And the subagent's turn ended while <owed>
    When the agent in "parent" asks for the task's status
    Then the task is still running and the work state is "<state>"

    Examples:
      | owed                                                              | state                |
      | a command it started is still running in the background           | waiting_for_children |
      | a task it delegated finished but that result has not reached it   | working              |

  # Upstream #22709: the task was only looked at again when a run of the subagent ended, so
  # work that settled later left it running until the MC restarted. hal-c2#2988: a subagent
  # Codex spawned that ended after the subagent's turn left the task waiting on its children,
  # holding its worktree.
  @mc @priority-high
  Scenario Outline: A task finishes when the work its subagent left behind settles
    Given the agent in "parent" delegated a task
    And the subagent answered "Done" while <owed>
    When that work settles
    Then the task finishes with "Done"
    And "parent" is woken once with that result

    Examples:
      | owed                                               |
      | a command it started was running in the background |
      | a task it delegated itself was still running       |
      | a subagent Codex spawned for it was still running  |

  # hal-c2#3831: the caller heard only at the MC's next look at idle tasks, minutes later.
  @mc @priority-high
  Scenario: A task whose subagent's session ends with a command still running is interrupted at once
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the subagent's provider session ends
    Then the task, its node and its turn item end "interrupted"
    And "parent" is told once that the task is "interrupted"

  # Upstream #27468: a monitor the subagent left running, though it said it was not waiting on it,
  # kept the task from finishing until the user next spoke in the parent.
  @mc @priority-high
  Scenario: A task finishes while its subagent leaves running a monitor it does not wait on
    Given the agent in "parent" delegated a task
    And the subagent answered "Done" with a monitor running that it marked as not waited on
    When the subagent's turn ends
    Then the task finishes with "Done"
    And "parent" is woken once with that result

  # Upstream #37942: a later run that ends without text keeps the report of the task's earlier run.
  @mc
  Scenario: A turn that only handled a monitor update is not the task's result
    Given the agent in "parent" delegated a task
    And the subagent answered "Done: 3 files" with a turn to handle an update from a monitor queued behind it
    When that turn ends without a word
    Then the task summary is "Done: 3 files"

  # Upstream #37901: the answer given once an awaited monitor had finished was dropped for an interim one.
  @mc @backlog @priority-high
  Scenario: The answer a subagent gives once its awaited monitor ends is the task's result
    Given the agent in "parent" delegated a task whose subagent awaits a monitor and answered "INTERIM A"
    And an update from the monitor made the subagent answer "INTERIM B"
    When the monitor finishes and the subagent answers "FINAL"
    Then "parent" is woken once, with "FINAL" as the task's result

  @mc
  Scenario: A rolled-back turn of the subagent is not the task's result
    Given the agent in "parent" delegated a task
    And the subagent answered "First" and then "Second", with a third turn still working
    And the subagent's second turn was rolled back before the task settled
    When the third turn ends without a word
    Then the task summary is "First"

  # hal-c2/hal-c2#508: a turn that leaves work running is not the subagent's end.
  @mc
  Scenario: A subagent's own later turn that finishes its background work delivers the task's result
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the command ends and the subagent's turn about it ends
    Then "parent" receives one result message, with the answer of the subagent's turn about the command
    And no result message to "parent" says "The dev server is running."

  # Codex and Claude end the work's item before the turn it wakes is queued.
  @mc
  Scenario: A task is not settled between its subagent's background work ending and the turn that work wakes
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the command ends and the subagent's turn about it ends
    Then the task ended when its child's turn did
    And the task summary is the answer of the subagent's turn about the command

  @mc
  Scenario: A Grok subagent's background work ending settles its task with its last answer
    Given the agent in "parent" delegated a task to Grok whose subagent left work running in the background
    When the agent in "parent" asks for the task's status
    Then the work state is "waiting_for_children"
    When Grok reports the subagent's background work ended
    Then "parent" receives a system message carrying the delegated task result "Hello from acp"

  # hal-c2/hal-c2#40: the end of the subagent's turn never reached its caller.
  @mc
  Scenario: A task whose end report was lost settles without a restart
    Given the agent in "parent" delegated a task
    And the subagent completed with "Done", and the report of its end was lost
    When the subagent's session is released and the MC's periodic check runs
    Then "parent" receives a system message carrying the delegated task result "Done"
    And the lost report, arriving after all, does not deliver it again

  @mc
  Scenario: Cancelling a task that waits on background work stops that work
    Given the agent in "parent" delegated a task whose subagent left a command running in the background
    When the agent cancels the task
    Then the task is cancelled and its delivery disposed
    And the subagent's command is stopped

  @mc
  Scenario: A subagent the provider started is titled from its prompt, cut to 72 characters
    When the provider of "parent" starts a subagent with no title and a prompt of 100 characters
    Then the subagent's thread is titled with the prompt's first 69 characters followed by "..."

  # Upstream #30390: an untitled subagent's title cut from its prompt could keep half of an
  # emoji, shown where its workflow group has no name of its own.
  # Upstream #29906: a subagent's title cut from a long task title or prompt kept half of an emoji.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A subagent titled from its prompt does not end in a broken character
    When the provider of "parent" starts a subagent with no title and a prompt with an emoji where the cut falls
    Then the subagent's title is cut before the emoji, not through it, and followed by "..."
    And the agents list shows that title without a replacement character

  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A subagent titled from its prompt does not end in a joiner
    When the provider of "parent" starts a subagent with no title and a prompt with a joined emoji where the cut falls
    Then the subagent's title is cut before the joined emoji, and is followed by "..."

  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario Outline: A subagent titled from its prompt is cut on a character boundary
    When the provider of "parent" starts a subagent with no title and a prompt of <letters> letters and the emoji "<emoji>"
    Then the subagent's title is <kept> letters and the emoji "<kept_emoji>" followed by "..."

    Examples:
      | letters | emoji    | kept | kept_emoji |
      | 67      | 🇮🇸      | 67   | none       |
      | 67      | ❤️       | 67   | ❤️         |
      | 64      | 👨‍❤️‍👨 | 64   | none       |

  @mc
  Scenario: A subagent starts awake whatever state its parent is in
    Given thread "parent" is snoozed
    When the provider of "parent" starts a subagent
    Then the subagent's thread is not snoozed, settled or archived
    And it has never been visited

  @mc
  Scenario: A provider-started subagent's prompt is shown as sent by its parent thread
    When the provider of "parent" starts a subagent with the prompt "Check the tests"
    Then the subagent's thread opens with the message "Check the tests" written by the agent
    And the message names "parent" as the thread that sent it

  @mc
  Scenario: Each review round is a new delegated task
    Given a delegated review task has finished
    When the parent wants the child to review again
    Then the instructions tell it to start a new delegated task with the full context and a new request id
    And cancelling the finished task leaves later runs of the child thread alone

  # Upstream #25359: a "one child per named model" line in the instructions made agents turn a
  # request for 20 workers on one model into one worker. The MC's instructions never had it.
  @mc @priority-low
  Scenario: An agent asked for several workers on the same model is not told to start just one
    When the user asks an agent for 20 workers on the same model
    Then nothing in the instructions given to the agent limits it to one delegated task per model

  # Upstream #17696: a message to a finished subagent reused its task, so the follow-up's
  # result overwrote the first one or was never delivered.
  @mc
  Scenario: A follow-up sent to a finished subagent is a task of its own
    Given "parent" delegated "task-1", which finished with the answer "Found 3 bugs"
    When "parent" sends the subagent "Fix them" in the same child thread
    Then a new task tracks the follow-up in that thread
    And "task-1" still finishes with "Found 3 bugs"
    And the follow-up's status, result and completion reach "parent" on their own

  # Upstream #39455: a compaction sent before the follow-up was recorded as a second task, which
  # ended without a result.
  @backlog @mc
  Scenario: Compacting a finished subagent's conversation is not a task of its parent
    Given "parent" delegated "task-1", which finished
    When "/compact" and then "Fix them" are sent to the subagent's thread
    Then "parent" gets one new task, for "Fix them"
    And "parent" is not woken for the compaction

  @mc
  Scenario: Reading a follow-up task gives its own run's result
    Given a finished subagent's thread ran "task-1" and then the follow-up "task-2"
    When "parent" asks for the status and result of "task-1"
    Then it gets "task-1"'s run, not the later one
    And a follow-up continued after a restart stays the task it was

  # Upstream #19019: a message steered into a running subagent run opens no task.
  @mc
  Scenario: A message steered into a running subagent does not leave a task waiting
    Given a subagent is running a turn that no task is waiting on
    When the parent sends it a message that steers the running turn
    Then the parent is told the message was steered
    And no task is opened for it
    And the parent is not shown waiting on the subagent

  # Upstream #19801: delegated children no longer watch pull requests (refusing their watch is
  # source-control/pull-request-threads.feature); they hand the pull request back to the caller.
  @mc
  Scenario: A subagent's result names the pull request for its caller to watch
    Given the subagent of "parent" opened pull request 42 and its checks are still running
    When the subagent finishes its task
    Then the result delivered to "parent" names pull request 42, its head commit and that its checks are pending

  # Upstream #20025: a delegated completion no longer reverts a finished parent run or clears its checkpoint.
  @mc @priority-high
  Scenario: A subagent finishing while its caller checkpoints leaves the caller's run finished
    Given the run of "parent" is finishing and taking its checkpoint
    When the subagent of "parent" finishes at that moment
    Then the run of "parent" stays completed with its checkpoint
    And the subagent's result is delivered to "parent"

  # Upstream #16595: a subagent's options merge with the caller's when the model is inherited;
  # an empty list clears them and a new provider or model starts without them.
  @mc
  Scenario: A subagent keeps fast mode when its task sets only the effort
    Given "parent" runs with fast mode on
    When "parent" delegates a task that sets the reasoning effort to "high"
    Then the subagent runs with effort "high" and fast mode on

  # Upstream #16595
  @mc
  Scenario: A subagent on another model starts without the caller's options
    Given "parent" runs with fast mode on
    When "parent" delegates a task on another model
    Then the subagent runs without fast mode

  # Upstream #28133: capabilities reported a stored option the model lacks as inherited, and
  # delegate_task then refused that same option when the agent passed it back.
  @mc
  Scenario: Options the caller's model does not have are neither reported nor inherited
    Given "parent" was launched on a model without fast mode, with fast mode stored off
    When the agent in "parent" asks for the orchestrator's capabilities
    Then the inherited options do not include fast mode
    When it delegates a task giving those inherited options
    Then the subagent starts with only the options its model has

  # Upstream #27753: an organization limited to Sonnet ran an Opus task on Sonnet, and the parent
  # reported an "Opus review" Sonnet did.
  @mc @plugin-claude
  Scenario: A delegated task says when the provider ran another model than the one asked for
    Given the agent in "parent" delegated a task to "claudeAgent" on "claude-opus-5-5"
    When Claude reports running the task on "claude-sonnet-5-5"
    Then the task's status and the child's runs name "claude-sonnet-5-5" as the model that ran
    And the result the parent receives starts with "Requested model claude-opus-5-5; the provider reported running claude-sonnet-5-5."

  # Upstream #27753: a dated model id counts as the catalog model it belongs to.
  @mc @plugin-claude @priority-low
  Scenario: A dated model the provider reports counts as the model asked for
    Given the agent in "parent" delegated a task to "claudeAgent" on "claude-opus-4-5"
    When Claude reports running the task on "claude-opus-4-5-20251101"
    Then the result the parent receives does not say another model ran
  # Upstream #33469: steering the parent while its completion wake restarted stranded the results
  # of other children that had finished meanwhile.
  @mc
  Scenario: Steering a waking parent does not strand its children's results
    Given two children of a thread have finished and the parent is being woken with their results
    When the user steers the parent while the wake restarts
    Then the parent still receives both children's results

  # Upstream #32815: cancelling one queued completion wake dropped the wakes of its siblings.
  @mc
  Scenario: Cancelling one queued completion keeps its siblings' wakes
    Given the results of two finished children wait in the parent's queue
    When the user cancels the first
    Then the parent is still woken with the second child's result
  # Upstream #33446: a follow-up sent to a finished child from a shell, outside any thread,
  # ran the child but never reached its parent.
  @mc
  Scenario: A follow-up sent to a finished subagent from outside any thread reaches its caller
    Given "parent" delegated the task "one" and it finished
    When a message is sent to the subagent of "one" from a shell that is not a thread
    Then a new task in "parent" tracks the follow-up
    And "parent" is woken with its result when it finishes

  # Upstream #32504: a follow-up task settled on the turn where the subagent queued a
  # continuation on its own thread, so the continuation's reply never reached the caller.
  @mc
  Scenario: A follow-up task waits for a continuation the subagent queued on its own thread
    Given "parent" sent a follow-up to the finished subagent of task "one"
    And the subagent queued a continuation on its own thread and ended its turn with "HANDOFF"
    When the continuation finishes with "FINAL"
    Then the follow-up task's result is "FINAL"

  # Upstream #21676: cancelling a task whose turn had ended but whose background work still ran
  # stopped the work while the task kept reading "completed" and the caller kept waiting.
  # Upstream's "interrupted" is what a cancelled task reads there; here it reads "cancelled".
  @mc
  Scenario: Cancelling a task with only background work left reports it cancelled
    Given the subagent of task "one" ended its turn and left a command running in the background
    When "parent" cancels task "one"
    Then the background command is stopped
    And task "one" reads "cancelled"
    And "parent" is no longer waiting for it
  # Upstream #27387: a steer during a waiting delegate_task ended the wait without a task id, and
  # a result that landed while the caller's turn still ran was never delivered.
  @mc @priority-high
  Scenario: A steer during a wait on a task keeps the task's result
    Given the agent in "parent" delegated a task and is waiting on it
    When the user steers "parent"
    And the subagent completes while the turn of "parent" still runs
    Then "parent" receives the delegated task result as a message
  # Upstream #33426: delegation refused a model the provider had added since the MC last read its
  # models, though a thread could use it.
  @mc
  Scenario: Delegating to a model newer than the MC's list of models reads the list again
    Given the MC's list of Muse models was read before "muse-wonder-1.0" was added
    When the agent delegates a task to "muse-wonder-1.0"
    Then the MC reads Muse's models again
    And the task starts on "muse-wonder-1.0"

  # Upstream #33420: a run an agent stopped read "Stopped by user".
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A run an agent stops says an agent stopped it
    Given the agent of "lead" stops the run of "worker" with the reason "superseded"
    When the user looks at the run of "worker"
    Then it says an agent stopped it, with the reason "superseded"
    And it does not say the user stopped it

  # Upstream #25680: a child's question queued a wake on its parent that still ran after the
  # child finished or the question was answered.
  @mc
  Scenario Outline: A wake about a child's question is dropped once the question is gone
    Given a delegated child asked a question and a wake about it is queued on its busy parent
    When <gone> before the parent's turn ends
    Then the parent is not woken about that question

    Examples:
      | gone                         |
      | the child finishes           |
      | its question is answered     |
      | its question is closed       |

  # hal-c2/hal-c2#3175: a question the child works on past is answered with a message, and
  # stays open for the user once the child finished. Its wake then still ran.
  @mc
  Scenario Outline: A wake about a question the child worked on past is dropped once nobody needs the answer
    Given a delegated child asked a question without stopping and a wake about it is queued on its busy parent
    When <gone> before the parent's turn ends
    Then the parent is not woken about that question

    Examples:
      | gone                     |
      | the child finishes       |
      | its question is answered |
      | its question is closed   |

  # hal-c2/hal-c2#3720: a message sent as the parent's turn ended started the queue without
  # looking at the wake first in it.
  @mc
  Scenario Outline: A wake about an answered question gives way to the user's messages however the queue starts
    Given a wake about a child's answered question is queued on its busy parent, ahead of two messages of the user
    When <start>
    Then the wake leaves the queue without running
    And the user's messages start instead, in the order they were sent

    Examples:
      | start                                                              |
      | the parent's turn ends                                             |
      | the user sends the parent another message just as its turn ends    |
      | the parent's turn ends with its queue held and the user resumes it |

  @mc
  Scenario: A wake about an answered question does not run when the MC starts again
    Given a wake about a child's answered question is queued on its busy parent, ahead of two messages of the user
    When the MC stops as that wake is about to start, and starts again
    Then the wake leaves the queue without running
    And the user's messages wait, held, until the user resumes the queue

  @mc
  Scenario Outline: A wake about a question that is still open runs in its turn
    Given a wake about a child's open question is queued on its busy parent, ahead of two messages of the user
    When <start>
    Then the parent is woken about that question before the user's messages start

    Examples:
      | start                                                           |
      | the parent's turn ends                                          |
      | the user sends the parent another message just as its turn ends |

  # Upstream #26776: following up on a finished remote delegated task with hal_c2_thread_send did not wake the parent when it finished.
  # Waits on remote delegation (#3159): the MC tracks a follow-up only while the child lives on the
  # parent's MC; a send to a child that moved away runs there, where the parent is unknown.
  @backlog @blocked @mc
  Scenario: A follow-up to a finished remote delegated task wakes the parent when it completes
    Given a parent agent delegated a task to a remote machine and that task finished
    When the parent sends a follow-up to that remote thread with "hal_c2_thread_send"
    Then the follow-up is tracked as a new delegated task that wakes the parent thread when it completes
  # Upstream #34568: a delegated task result or still-owed task was lost across a wake turn or
  # retry when the parent ran again before reading every finished worker.
  @mc @priority-high
  Scenario Outline: Delegated task results and still-owed workers survive wake turns and retries
    Given "parent" delegated two tasks and the first finishes while the second still runs
    When "parent" <turn> before the second task finishes
    Then the first task's result and the still-owed second task remain preserved for "parent"

    Examples:
      | turn             |
      | runs a wake turn |
      | retries a turn   |

  # Upstream #34790: delegating to another machine with a driver name (such as "claude") failed to
  # find a matching provider instance on the target machine.
  # Waits on remote delegation (#3159): delegate_task cannot name another MC of the cluster yet.
  @backlog @blocked @mc
  Scenario: Delegating to another machine by driver name resolves a matching provider instance there
    Given another MC in the cluster runs an enabled Claude instance
    When an agent delegates a task to that MC asking for driver "claude" without naming an instance id
    Then the MC queries the target machine's capabilities and starts the child on a matching Claude instance

  # Upstream #37332: task_status named no model for a task another machine had finished.
  # Waits on remote delegation (#3159): delegate_task cannot name another MC of the cluster yet.
  @backlog @blocked @mc
  Scenario: A task finished on another machine names the model that ran it
    Given an agent delegated a task to another MC in the cluster
    And the thread there reports running on "gpt-5.4-mini"
    When the task completes and the agent asks for its status
    Then the status names "gpt-5.4-mini" as the model that ran
    And no model is named when the other machine reported none
  # Upstream #34877: subagent thread ids concatenated the parent thread id and task id, growing
  # past 100 characters across nested delegations and breaking agent citations.
  @mc
  Scenario: Subagent threads receive short ids while pre-existing legacy ids keep working
    When an agent delegates a subagent task, including from an already delegated thread
    Then the subagent thread receives a fixed-length 16-hex short id prefixed with "thread:subagent:"
    And pre-existing subagent tasks with longer legacy thread ids still resume into their existing thread without creating duplicates

  # Upstream #34915: a failed delegated task returned only the final error even when the child had
  # already written a detailed assistant message before failing.
  @mc
  Scenario: A failed delegated task includes the child's last assistant message alongside the error
    Given a delegated child task wrote an assistant message before failing with an error
    When the parent reads or receives the failed task outcome
    Then the failure result includes both the error and the child's last non-empty assistant message
    And if the child wrote no assistant message before failing, only the error is returned

  # Upstream #35032: delegate_task in wait mode defaulted to 10 minutes, which exceeded Claude Code's
  # 300-second MCP tool timeout and left the caller without the taskId or childThreadId.
  # One rule with upstream #15622 below: a wait lasts the timeoutMs asked for, 4 minutes when none
  # is, and never past the caller's maxWaitMs, which keeps it under its MCP client's tool timeout;
  # when it ends the call returns the task's handles, waitTimedOut and what to do next.
  @mc @priority-high
  Scenario: delegate_task in wait mode defaults to a 4-minute timeout so callers get the task ids back
    When an agent calls delegate_task in wait mode without an explicit timeout and the child runs longer than 4 minutes
    Then the call returns after 4 minutes with the task id, child thread id and waitTimedOut set to true
    And an explicit timeoutMs override is still honoured, while thread_wait keeps its 10-minute default

  # Upstream #24475: task_status says starting until the child's provider starts.
  @mc @priority-high
  Scenario: A delegated task distinguishes startup from running
    Given a child has finished preparing but its provider has yet to start the turn
    Then delegate_task and task_status report "starting"
    When the provider starts the turn
    Then task_status reports "running"

  # Upstream #24475: task_status says starting until the child's provider starts.
  @mc @priority-high
  Scenario: Workspace preparation counts as active delegated work
    When a child is preparing its worktree for a delegated task
    Then task_status reports "running" while that work is under way

  # Upstream #34958: a follow-up waits for the subagent's own delegates.
  @mc @priority-high
  Scenario: A follow-up waits for the subagent's own delegates
    Given a finished subagent starts another delegate during a follow-up
    When the subagent ends its turn with an interim answer
    Then the follow-up stays open until the subagent processes the delegate's result
    And the parent receives only the final answer

  # Upstream #32331: a failure tracking a remote delegate settles its task.
  # Waits on remote delegation (#3159): a task's child always lives on its parent's MC, so there is
  # no remote task to track yet.
  @backlog @blocked @mc @priority-high
  Scenario: A failure tracking a remote delegate settles its task
    Given an agent delegated work to another MC in the cluster
    When tracking the remote task repeatedly fails unexpectedly
    Then the parent receives a failure and the task leaves the running list

  # Upstream #32307: Stop clears a finished task held open by stale native activity.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Stop clears a finished task held open by stale native activity
    Given a delegated child finished with no live work but a native subagent still appears active
    When the user stops the task
    Then the task leaves the parent's running list

  # Upstream #36411: a follow-up waits for background work the child is awaiting.
  @mc @priority-high
  Scenario: A follow-up waits for background work the child is awaiting
    Given a delegated child starts a background command during a follow-up
    When its turn ends while it awaits the command
    Then the follow-up stays open through the child's wake and delivers the final answer

  # Upstream #36411: a follow-up awaiting a background command can still be cancelled.
  @mc @priority-high
  Scenario: A follow-up awaiting a background command can still be cancelled
    Given the child's follow-up turn ended while waiting for a background command
    When the parent cancels the follow-up
    Then the command stops and the follow-up reports cancellation

  # Upstream #37793: a follow-up was held until background work from an earlier message ended, and its answer was lost.
  @mc @backlog @priority-high
  Scenario: A follow-up is not held by background work an earlier message started
    Given the child awaits a background command it started for an earlier follow-up "A"
    When the parent sends the follow-up "B" and the child answers it "PONG" without starting any work
    Then "B" finishes at once and the parent receives "PONG"
    And "A" stays open until the command ends, and then reports the answer to "A"

  # Upstream #31905: model refusals suggest accepted slugs from the provider.
  @mc
  Scenario: A refused delegation suggests an advertised model name
    Given a provider offers "model-x"
    When an agent requests "vendor/model-x" which the provider does not offer
    Then the refusal suggests retrying with "model-x"

  # Upstream #39413: Antigravity's own id for a model and its level was refused when delegating.
  @backlog @mc @plugin-antigravity @priority-low
  Scenario Outline: A task may name an Antigravity model together with its thinking level
    Given Antigravity advertises the model "gemini-4-neon" with the thinking levels low and high
    When an agent delegates a task to Antigravity on "<model>" <options>
    Then <outcome>

    Examples:
      | model              | options                             | outcome                                             |
      | gemini-4-neon-high | without naming a level              | the task runs on "gemini-4-neon" at the level high |
      | gemini-4-neon-high | and names the level low             | the task runs on "gemini-4-neon" at the level low  |
      | gemini-4-neon-huge | without naming a level              | the task is refused as an unknown model             |

  # Upstream #31905: model refusals suggest accepted slugs from the provider.
  @mc
  Scenario: An unknown model without a close match lists usable alternatives
    Given the provider advertises ten models
    When an agent requests an unrelated model name
    Then the refusal lists eight models with current ones first and explains how to find the remaining two

  # Upstream #37214: delegating to a model the installed CLI is too old for said only that the model is not advertised.
  @backlog @mc @plugin-claude
  Scenario: Delegating to a model the installed Claude is too old for names both versions
    Given the installed Claude Code is "2.1.302" and "claude-fable-5-2" needs "2.1.321"
    When an agent delegates a task to "claude-fable-5-2"
    Then the refusal says the model needs "2.1.321" and that "2.1.302" is installed
    And it advises updating Claude Code or pointing HAL-C2 at a newer one

  # Upstream #29773: hal_c2_background_wait returned a normal success with zero matches when none of the requested IDs existed, causing agents to stop and wait forever.
  @mc
  Scenario: Background wait fails when none of the requested task IDs exist on the thread
    Given an agent calls "hal_c2_background_wait" with task IDs that do not match any background task on the thread
    Then the tool returns an error instead of succeeding with zero matched tasks

  # Upstream #38638: a wait the agent marked in a turn it had started by itself was lost, so the thread
  # read as done while the agent still waited.
  @backlog @mc
  Scenario Outline: A wait marked between the thread's runs keeps the thread working
    Given a background command of a <provider> thread ended and <provider> went on by itself before the MC started a run
    When <provider> starts another background command there and calls "hal_c2_background_wait" for it
    Then the thread stays Working until that command ends
    But a command that had already ended keeps its own exit code and output and is not waited for

    @plugin-claude
    Examples:
      | provider |
      | Claude   |

    @plugin-opencode
    Examples:
      | provider |
      | OpenCode |

  # Upstream #36473: parent runs could duplicate items belonging to delegated child task threads.
  @mc
  Scenario: Parent runs do not duplicate items from delegated child task threads
    Given a parent thread delegates work to a child task thread
    When the child task thread emits tool calls and messages
    Then those child thread items stay on the child thread and are not duplicated onto the parent run

  # Upstream #36529: when startup recovery held a queued follow-up on a delegated child thread,
  # its parent delegated task stayed marked working instead of becoming idle.
  @mc
  Scenario: Holding a delegated task's follow-up during recovery marks the parent task idle
    Given a delegated task thread has a queued follow-up that startup recovery places on hold
    When runtime reconciliation runs on startup
    Then the parent delegated task transitions to idle while the child follow-up remains queued and held

  # Upstream #36525: child sessions launched by delegate_task started as top-level Codex threads
  # instead of marking threadSource as "subagent".
  @mc @plugin-codex
  Scenario: Delegated task children start as Codex subagents
    Given a thread delegates a task to a Codex provider
    When the MC launches the child session
    Then the Codex session is started with its thread source marked as a subagent

  # Upstream #15622: blocking delegate_task calls could outlive an MCP client's request timeout
  # before returning the child task handle needed to track or recover the child.
  @mc @priority-high
  Scenario: Blocking delegated task calls return task handles before client MCP timeouts
    Given a parent agent calls "delegate_task" in blocking mode and the child runs longer than the bounded observation window
    When the observation window elapses
    Then the tool returns the child task handles and recovery guidance before the MCP client times out

  # Upstream #30334: subagents spawned by a remotely delegated thread inherited delegatedFrom and
  # falsely displayed the remote parent as their own parent.
  # Dropped: HAL-C2 has no linked environments (connections/links.feature), so no thread carries
  # a "delegatedFrom" reference to inherit.
  @dropped @mc
  Scenario: Subagent threads do not inherit the remote parent their parent thread was delegated from
    Given a linked environment delegated a thread to this environment with a "delegatedFrom" reference
    When that delegated thread spawns a local subagent child thread
    Then the subagent thread does not inherit "delegatedFrom" and shows its immediate parent rather than the remote parent
